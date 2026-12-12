import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Send (via Dispatcher)

    var activeGoal: ExecutionGoal? { activeSessionId.flatMap { goalsBySession[$0] } }
    var goalIsCommittingReceipt: Bool { activeSessionId.map { committingGoalReceiptSessions.contains($0) } ?? false }
    var goalSavePending: Bool { (activeSessionId.map { pendingGoalReceipts[$0] != nil } ?? false) && !goalIsCommittingReceipt }
    var goalIsPreparing: Bool { (activeSessionId.map { preparingGoalSessions.contains($0) } ?? false) || goalIsCommittingReceipt }
    var isSendingGoalFromComposer: Bool {
        activeSessionId.map { submittingGoalComposerSessions.contains($0) } ?? false
    }
    var canComposeGoal: Bool {
        loadingAttachmentBatches[activeSessionId] == nil && spaceScope.isCurrent && spaceScope.space == space
            && !hasUnfinishedTurnHere && !goalIsPreparing && !goalSavePending
            && !isSendingGoalFromComposer && !isSavingPermission(forSession: activeSessionId)
            && pendingConfirmation == nil && pendingQuestion == nil && activeSkillGenerationOffer == nil
            && !isActiveSessionLoading && !isActiveSessionLoadFailed && !isActiveSessionCorrupted
            && !isBackgroundRun(activeSessionId) && activeSessionId.map(metadataMutationSessionIds.contains) != true
            && activeSessionId.map(loadingEditHistory.contains) != true && !activeQueueHasBacklog
            && activeGoal?.status.isTerminal != false
    }
    var canSubmitComposerGoal: Bool {
        isComposingGoal && canComposeGoal && pendingAttachments.isEmpty && pendingReferences.isEmpty
            && GoalSetupInput.makeDefinition(objective: inputText).isValid
    }
    func setGoalComposerEnabled(_ enabled: Bool) {
        guard !enabled || canComposeGoal else { return }
        isComposingGoal = enabled
    }

    /// Capture a single, explicit goal submission. Never fall back to ordinary send.
    func sendGoalFromComposer() {
        guard isComposingGoal, canComposeGoal else { return }
        guard pendingAttachments.isEmpty else {
            errorMessage = L.string("goal.composer.attachments"); return
        }
        guard pendingReferences.isEmpty else {
            errorMessage = L.string("goal.composer.references"); return
        }
        let originalText = inputText
        let definition = GoalSetupInput.makeDefinition(objective: originalText)
        guard definition.isValid else { errorMessage = L.string("goal.error.invalid"); return }
        if activeSessionId == nil {
            newSession(); claimUnassignedMemoryChoice()
            inputText = originalText; saveDraftForActive(); isComposingGoal = true
        }
        guard let sessionID = activeSessionId else { return }
        let model = selectedChatModel(for: sessionID)
        guard acceptsSubmittedModel(model) else { return }
        let generation = folderDraftSessionGeneration
        submittingGoalComposerSessions.insert(sessionID)
        Task {
            defer { submittingGoalComposerSessions.remove(sessionID) }
            guard spaceScope.isCurrent && spaceScope.space == space, activeSessionId == sessionID,
                  folderDraftSessionGeneration == generation, isComposingGoal else { return }
            let started = await startGoal(definition, expectedSessionID: sessionID, submittedModel: model)
            guard started else { return }
            if activeSessionId == sessionID, folderDraftSessionGeneration == generation {
                if inputText == originalText { inputText = ""; saveDraftForActive() }
                isComposingGoal = false
            } else if activeSessionId != sessionID, drafts[sessionID] == originalText {
                drafts[sessionID] = nil; persistDrafts()
            }
        }
    }

    func loadActiveGoal() async {
        guard let id = activeSessionId, let coordinator = goalCoordinator else { return }
        do {
            guard var goal = try await coordinator.store.latest(sessionID: id) else { goalsBySession[id] = nil; return }
            if (goal.activeRunID != nil || goal.status == .running), runState.current(for: id) == nil,
               !preparingGoalSessions.contains(id), pendingGoalReceipts[id] == nil {
                goal = try await coordinator.recover(goal)
            }
            goalsBySession[id] = goal
        } catch { errorMessage = L.errorDescription(error) }
    }

    func goalScope(sessionID: UUID) async throws -> GoalScope {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              let workspace = taskWorkspace(id: session.workspaceId), !brokenWorkspaceIds.contains(workspace.id),
              let projects = spaceScope.makeWorkspaceProjectStore() else { throw GoalError.scopeChanged }
        let context = try await projects.context(workspaceID: workspace.id, excludesMemory: memoryExclusion(for: sessionID))
        return try GoalScope(resourceContext: context, permissionMode: permissionMode(forSession: sessionID),
            autoReviewEnabled: autoReviewEnabled(forSession: sessionID), directories: workspace.folderURLs.map(TaskDirectoryIdentity.capture))
    }

    @discardableResult
    func startGoal(_ definition: GoalDefinition, expectedSessionID: UUID?, draftID: UUID? = nil, submittedModel: ChatModelChoice? = nil) async -> Bool {
        guard activeSessionId == expectedSessionID, spaceScope.isCurrent && spaceScope.space == space,
              !hasUnfinishedTurnHere, pendingConfirmation == nil, pendingQuestion == nil,
              !goalIsPreparing, !goalSavePending, definition.isValid, let coordinator = goalCoordinator else { return false }
        if activeSessionId == nil { newSession() }
        guard let id = activeSessionId, !isActiveSessionCorrupted,
              !isActiveSessionLoadFailed, !activeQueueHasBacklog,
              let index = sessions.firstIndex(where: { $0.id == id }), sessions[index].isMessagesLoaded else { return false }
        let model = submittedModel ?? selectedChatModel(for: id)
        guard acceptsSubmittedModel(model) else { return false }
        let navigationGeneration = folderDraftSessionGeneration, spaceGeneration = spaceScope.selectionGeneration
        preparingGoalSessions.insert(id)
        defer {
            preparingGoalSessions.remove(id)
            if runState.current(for: id) == nil { drainQueue(for: id) }
        }
        do {
            if let existing = try await coordinator.store.latest(sessionID: id), !existing.status.isTerminal { throw GoalError.busy }
            let scope = try await goalScope(sessionID: id)
            guard await goalOwnershipAllowsExecution(id), activeSessionId == id, spaceScope.isCurrent && spaceScope.space == space,
                  folderDraftSessionGeneration == navigationGeneration, spaceGeneration == spaceScope.selectionGeneration,
                  let index = sessions.firstIndex(where: { $0.id == id }), sessions[index].isMessagesLoaded else { throw GoalError.changed }
            var approved = definition
            for index in approved.criteria.indices { approved.criteria[index].verdict = .unknown; approved.criteria[index].evidenceRunID = nil }
            let user = ChatMessage(role: .user, content: approved.objective,
                memoryExcluded: scope.resourceContext.excludesMemory ? true : nil)
            let dataConstraints = TaskConstraintExtractor.detect(in: approved.objective)
                .union(TaskConstraintExtractor.detect(in: approved.constraints))
            sessions[index].dataPolicy = sessions[index].dataPolicy.restricted(by: dataConstraints)
            if sessions[index].messages.isEmpty { sessions[index].title = approved.title }
            sessions[index].messages.append(user)
            guard await persistSession(containing: user.id) else { throw GoalError.unavailable }
            let goal = try await coordinator.store.create(ExecutionGoal(space: space, sessionID: id,
                workspaceID: scope.resourceContext.workspaceID, definition: approved, scope: scope, draftID: draftID))
            goalsBySession[id] = goal
            if activeSessionId == id, folderDraftSessionGeneration == navigationGeneration { isComposingGoal = false }
            preparingGoalSessions.remove(id)
            await startGoalSegment(goal, submittedModel: model)
            return true
        } catch { errorMessage = L.errorDescription(error); return false }
    }

    func startGoalSegment(_ goal: ExecutionGoal, submittedModel: ChatModelChoice? = nil) async {
        let id = goal.sessionID
        let model = submittedModel ?? selectedChatModel(for: id)
        guard !preparingGoalSessions.contains(id), pendingGoalReceipts[id] == nil,
              runState.current(for: id) == nil, let coordinator = goalCoordinator else { return }
        preparingGoalSessions.insert(id)
        defer {
            preparingGoalSessions.remove(id)
            if runState.current(for: id) == nil { drainQueue(for: id) }
        }
        do {
            let current = try await coordinator.store.goal(id: goal.id)
            guard current.revision == goal.revision, [.ready, .running].contains(current.status),
                  let scope = current.scope else { throw GoalError.changed }
            if isPreparingToQuit || requestedGoalStops[id] != nil || sendQueue.hasPending(for: id) {
                goalsBySession[id] = try await coordinator.stop(current)
                requestedGoalStops[id] = nil; dequeueNext(sessionId: id); return
            }
            let actualScope = try await goalScope(sessionID: id)
            if isPreparingToQuit || requestedGoalStops[id] != nil || sendQueue.hasPending(for: id) {
                goalsBySession[id] = try await coordinator.stop(current)
                requestedGoalStops[id] = nil
                return
            }
            guard await goalOwnershipAllowsExecution(id), !isPreparingToQuit, scope == actualScope, requestedGoalStops[id] == nil, !sendQueue.hasPending(for: id), pendingConfirmations[id] == nil, pendingQuestions[id] == nil,
                  let index = sessions.firstIndex(where: { $0.id == id }), sessions[index].isMessagesLoaded,
                  let workspace = taskWorkspace(id: sessions[index].workspaceId), workspace.id == current.workspaceID,
                  scope.directories.count == workspace.folderURLs.count,
                  zip(scope.directories, workspace.folderURLs).allSatisfy({ $0.0.matches($0.1) }),
                  scope.permissionMode == permissionMode(forSession: id),
                  scope.autoReviewEnabled == autoReviewEnabled(forSession: id) else { throw GoalError.scopeChanged }
            let history = engineMessages(from: sessions[index].messages, mode: sessions[index].mode)
            let assistant = ChatMessage(role: .assistant, content: "")
            sessions[index].messages.append(assistant)
            runEngineTurn(userEngineText: current.definition.objective, history: history, assistantId: assistant.id, goal: current, submittedModel: model)
        } catch {
            errorMessage = L.errorDescription(error)
            do {
                let current = try await coordinator.store.goal(id: goal.id)
                if current.activeRunID == nil, !current.status.isTerminal {
                    goalsBySession[id] = try await coordinator.stop(current, reason: (error as? GoalError) == .scopeChanged ? .scopeChanged : .executionFailed)
                }
            } catch { HubLogger.shared.warning("Goal stop persistence failed: \(HubLogger.safeErrorSummary(error))") }
        }
    }

    func stopGoal(_ goal: ExecutionGoal, cancel: Bool) async {
        guard let coordinator = goalCoordinator, spaceScope.isCurrent && spaceScope.space == space else { return }
        let id = goal.sessionID, reason: GoalStopReason = cancel ? .userCancelled : .userPaused
        requestedGoalStops[id] = reason
        let run = runState.current(for: id)
        run?.goalRequestedStop = reason
        run?.engine?.revokeTaskAuthorization()
        if let run {
            let suspended = !run.isStreaming
            requestStop(run: run)
            if suspended { await run.task?.value }
        } else if !preparingGoalSessions.contains(id) {
            do {
                let current = try await coordinator.store.goal(id: goal.id)
                goalsBySession[id] = try await coordinator.stop(current, cancel: cancel)
                requestedGoalStops[id] = nil
            } catch { errorMessage = L.errorDescription(error) }
        }
    }

    @discardableResult
    func resumeGoal(_ goal: ExecutionGoal) async -> Bool {
        guard spaceScope.isCurrent && spaceScope.space == space, activeSessionId == goal.sessionID, !hasUnfinishedTurnHere,
              !goalIsPreparing, !goalSavePending, pendingConfirmation == nil, pendingQuestion == nil,
              let coordinator = goalCoordinator else { return false }
        do {
            let scope = try await goalScope(sessionID: goal.sessionID)
            guard spaceScope.isCurrent && spaceScope.space == space, activeSessionId == goal.sessionID else { throw GoalError.changed }
            let updated = try await coordinator.resume(goal, scope: scope)
            goalsBySession[goal.sessionID] = updated; requestedGoalStops[goal.sessionID] = nil
            await startGoalSegment(updated)
            return true
        } catch { errorMessage = L.errorDescription(error); return false }
    }

    func reviewGoal(_ goal: ExecutionGoal, passedIDs: Set<UUID>) async {
        guard spaceScope.isCurrent && spaceScope.space == space, activeSessionId == goal.sessionID,
              pendingGoalReceipts[goal.sessionID] == nil, let coordinator = goalCoordinator else { return }
        do { goalsBySession[goal.sessionID] = try await coordinator.review(goal, passedIDs: passedIDs) }
        catch { errorMessage = L.errorDescription(error) }
    }

    @discardableResult
    func openGoalResult(_ goal: ExecutionGoal) async -> Bool {
        guard goal.space == space, spaceScope.isCurrent && spaceScope.space == space, activeSessionId == goal.sessionID,
              let runID = goal.latestRunID else { return false }
        do {
            let messageID: UUID?
            if let message = session(id: goal.sessionID)?.messages.last(where: {
                $0.taskRun?.id == runID || $0.variations?.contains(where: { $0.taskRun?.id == runID }) == true
            }) {
                messageID = message.id
            } else {
                let saved = try await spaceScope.makeTaskRunStore()?.run(id: runID)
                messageID = saved?.sessionID == goal.sessionID ? saved?.messageID : nil
            }
            guard spaceScope.isCurrent && spaceScope.space == space, activeSessionId == goal.sessionID else { return false }
            guard let messageID else { errorMessage = L.string("product.tasks.source_unavailable"); return false }
            return await openTaskSource(sessionID: goal.sessionID, messageID: messageID)
        } catch {
            errorMessage = L.actionableError(error, fallbackKey: "product.tasks.source_unavailable")
            return false
        }
    }

    func retryGoalSave() async {
        guard let id = activeSessionId, let (goalID, receipt) = pendingGoalReceipts[id], let coordinator = goalCoordinator,
              !committingGoalReceiptSessions.contains(id),
              let message = sessions.first(where: { $0.id == id })?.messages.last else { return }
        committingGoalReceiptSessions.insert(id)
        defer {
            committingGoalReceiptSessions.remove(id)
            if pendingGoalReceipts[id] == nil, persistFailuresBySession[id] == nil,
               runState.current(for: id) == nil, let waiting = sendQueue.immediate(for: id)?.waitingForRunID {
                sendQueue.releaseImmediate(for: id, after: waiting)
                drainQueue(for: id)
            }
        }
        guard await persistSession(containing: message.id) else { return }
        do {
            goalsBySession[id] = try await coordinator.finish(goalID: goalID, receipt: receipt)
            pendingGoalReceipts[id] = nil
        } catch { errorMessage = L.errorDescription(error) }
    }

    func updateGoalWaiting(_ run: ChatRunContext, forInput: Bool) async {
        guard let snapshot = run.goalExecution, let coordinator = goalCoordinator else { return }
        do { goalsBySession[run.sessionID] = try await coordinator.waiting(goalID: snapshot.goal.id, runID: run.id.value, forInput: forInput) }
        catch { errorMessage = L.errorDescription(error) }
    }

    static func goalFailureReason(_ error: Error) -> GoalStopReason {
        if (error as? GoalError) == .scopeChanged { return .scopeChanged }
        return switch error as? BudgetError {
        case .tokensExhausted: .tokenBudget
        case .toolCallsExhausted: .toolBudget
        case .deadlineExceeded: .deadline
        default: .executionFailed
        }
    }

    @discardableResult
    func finishGoalRun(_ run: ChatRunContext, completion: TaskCompletionAssessment = .unassessed,
                               reason: GoalStopReason? = nil, sessionSaved: Bool) async -> ExecutionGoal? {
        // Cancellation must stop execution, not cancel its durable accounting.
        await Task { @MainActor in
            await commitGoalRun(run, completion: completion, reason: reason, sessionSaved: sessionSaved)
        }.value
    }

    private func commitGoalRun(_ run: ChatRunContext, completion: TaskCompletionAssessment,
                               reason: GoalStopReason?, sessionSaved: Bool) async -> ExecutionGoal? {
        guard let goalID = run.goalID, let coordinator = goalCoordinator else { return nil }
        let sessionSaved = sessionSaved || run.terminalSaveSucceeded
        if run.goalExecution == nil {
            do {
                let current = try await coordinator.store.goal(id: goalID)
                if current.status.isTerminal { return current }
                if current.activeRunID == nil {
                    guard current.revision == run.goalStartingRevision else { throw GoalError.changed }
                    let stop = run.goalRequestedStop ?? requestedGoalStops[run.sessionID] ?? reason ?? .persistenceFailed
                    let updated = try await coordinator.stop(current, cancel: stop == .userCancelled, reason: stop)
                    goalsBySession[run.sessionID] = updated; requestedGoalStops[run.sessionID] = nil
                    return updated
                }
                guard current.activeRunID == run.id.value else { throw GoalError.changed }
            } catch { errorMessage = L.errorDescription(error); return nil }
        }
        let trace = run.engine?.traceEntries ?? run.trace
        let ended = run.engine?.stopReason ?? .modelFinished
        let cause = sessionSaved ? (run.goalRequestedStop ?? requestedGoalStops[run.sessionID] ?? reason
            ?? GoalStopReason(rawValue: ended.rawValue) ?? .interrupted) : .persistenceFailed
        let checkpoint = run.engine?.budgetCheckpoint
        let receipt = GoalRunReceipt(runID: run.id.value,
            usage: .init(tokens: checkpoint?.spentTokens ?? 0, toolCalls: checkpoint?.toolCalls ?? 0),
            reason: cause, completion: completion, progress: await run.goalProgress?.snapshot(),
            evidenceDigests: GoalCoordinator.evidence(from: trace),
            artifactVersionIDs: Array(Set(trace.flatMap(\.allArtifacts).compactMap(\.versionID))).prefix(256).map { $0 },
            usageMayBeUnreported: run.engine.map { $0.requestReport.requestCount > 0 && !$0.tokenUsageKnown } ?? false)
        committingGoalReceiptSessions.insert(run.sessionID)
        defer { committingGoalReceiptSessions.remove(run.sessionID) }
        pendingGoalReceipts[run.sessionID] = (goalID, receipt)
        guard sessionSaved else { errorMessage = L.string("goal.save_pending"); return nil }
        do {
            let updated = try await coordinator.finish(goalID: goalID, receipt: receipt)
            goalsBySession[run.sessionID] = updated; pendingGoalReceipts[run.sessionID] = nil
            requestedGoalStops[run.sessionID] = nil
            return updated
        } catch {
            HubLogger.shared.warning("Goal receipt persistence failed: \(HubLogger.safeErrorSummary(error))")
            errorMessage = L.string("goal.save_pending"); return nil
        }
    }
}
