import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

// MARK: - Pending Confirmation

/// 等待用户确认的危险工具调用（UI 状态）
struct PendingConfirmation {
    let approvalID: UUID?
    let messageId: UUID
    let toolName: String
    /// 完整参数文本：用户批准的就是将要执行的全量内容
    let argumentsDisplay: String
    /// 写类文件工具的变更预览（dry-run diff；非写类为 nil）
    let changePreview: FileChangePreview?
    /// 确认需求（类型/授权范围/硬确认原因/本轮授权键；旧快照回退为 nil → UI 按普通确认渲染）
    let requirement: ConfirmationRequirement?

    init(
        messageId: UUID,
        toolName: String,
        argumentsDisplay: String,
        changePreview: FileChangePreview? = nil,
        requirement: ConfirmationRequirement? = nil,
        approvalID: UUID? = nil
    ) {
        self.messageId = messageId
        self.toolName = toolName
        self.argumentsDisplay = argumentsDisplay
        self.changePreview = changePreview
        self.requirement = requirement
        self.approvalID = approvalID
    }
}

// MARK: - Pending Question

/// 等待用户作答的结构化提问（UI 状态：表单 + 结果写回目标消息）
struct PendingQuestion {
    let messageId: UUID
    let form: QuestionForm
}

extension ChatViewModel {

    /// 挂起后原地续跑：沿用同一运行身份恢复引擎，回调仍绑定该 runID。
    /// 旧运行（已被新发送替换）不会因为这次续跑而重登运行身份
    private enum ResumeAction {
        case confirmation(approvalID: UUID, approved: Bool, alwaysAllow: Bool, persistRule: Bool)
        /// 自动审核放行：携带队首调用 ID，引擎在 resume 内复核后按确认流执行
        case autoApproved(callId: String, revision: UInt, generation: UInt64, digest: String)
        case autoRejected(callId: String, reason: String)
        case answer(json: String)
        case cancelQuestion
    }

    private func resumeRun(_ run: ChatRunContext, action: ResumeAction) {
        guard isCurrentRun(run), !stoppingSessionIds.contains(run.sessionID), !run.isFinishing,
              let engine = run.engine else { return }
        if let loc = locate(run.messageID) { sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = .running }
        beginRun(run)
        run.task = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome: DispatcherOutcome
                switch action {
                case .confirmation(let approvalID, let approved, let alwaysAllow, let persistRule):
                    if !approved, run.goalExecution != nil { run.goalRequestedStop = .approvalRejected }
                    self.recordApprovalAudit(
                        sessionID: run.sessionID,
                        decision: approved ? "manual_approved" : "manual_rejected",
                        reason: alwaysAllow ? "manual_allow_scope" : (persistRule ? "manual_allow_persistent" : "manual_once")
                    )
                    outcome = try await engine.resume(.confirmed(
                        approvalID: approvalID,
                        approved: approved,
                        alwaysAllow: alwaysAllow,
                        persistRule: persistRule
                    ))
                case .autoApproved(let callId, let revision, let generation, let digest):
                    guard run.acceptsAutoReview(revision: revision) else {
                        if let pending = engine.pendingConfirmationOutcome() {
                            try await self.handleOutcome(pending, run: run)
                        }
                        return
                    }
                    outcome = try await engine.resume(.autoApproved(callId: callId, generation: generation, digest: digest))
                case .autoRejected(let callId, let reason):
                    if run.goalExecution != nil { run.goalRequestedStop = .approvalRejected }
                    outcome = try await engine.resume(.autoRejected(callId: callId, reason: reason))
                case .answer(let json):
                    outcome = try await engine.resume(.answered(json))
                case .cancelQuestion:
                    if run.goalExecution != nil { run.goalRequestedStop = .inputCancelled }
                    outcome = try await engine.resume(.cancelled)
                }
                try await self.handleOutcome(outcome, run: run)
                // 队列续发已在 handleOutcome 落库收尾后立即触发（绑定本轮归属会话）
            } catch {
                await self.settleRunError(error, run: run)
            }
        }
    }

    /// 用户对待确认操作的选择（alwaysAllow：本轮内同范围不再询问；
    /// persistRule：「始终允许 …」，写入跨轮持久规则）。
    /// 无活跃引擎时旧展示快照不能授权工具；结束等待由单独的人工核对动作处理。
    private func metricTaskID(for messageID: UUID) -> UUID {
        locate(messageID).flatMap { sessions[$0.sessionIndex].messages[$0.messageIndex].taskRun?.id ?? sessions[$0.sessionIndex].messages[$0.messageIndex].sourceTaskRunID } ?? messageID
    }

    func recordProductEvent(_ kind: ProductEventKind, id: String = UUID().uuidString, taskID: UUID? = nil) async {
        do { try await spaceScope.makeProductPreferencesService()?.record(kind, id: id, taskID: taskID) }
        catch { HubLogger.shared.warning("Product metric could not be saved") }
    }

    func confirmPending(approved: Bool, alwaysAllow: Bool = false, persistRule: Bool = false) {
        // 定位确认卡所属会话及其运行：卡片只在该会话显示，操作也回到该会话
        guard let sessionId = activeSessionId,
              !isSessionRunning(sessionId),
              let pending = pendingConfirmations[sessionId] else { return }
        // 用户手动介入：清掉可能残留的审核态（评审在途时卡片本不可见，属防御性清理）
        if let run = runState.current(for: sessionId), let engine = run.engine {
            guard let approvalID = pending.approvalID, engine.pendingApprovalID == approvalID else { return }
            let taskID = metricTaskID(for: pending.messageId)
            autoReviewingSessionIds.remove(sessionId)
            Task { await recordProductEvent(.manualIntervention, id: "approval:\(approvalID)", taskID: taskID) }
            pendingConfirmations[sessionId] = nil
            clearPersistedConfirmation(containing: pending.messageId)
            resumeRun(run, action: .confirmation(
                approvalID: approvalID,
                approved: approved,
                alwaysAllow: alwaysAllow,
                persistRule: persistRule
            ))
        }
    }

    /// 清除会话上的持久化确认快照（确认后/拒绝后/停止后调用）
    private func clearPersistedConfirmation(containing messageId: UUID) {
        guard let loc = locate(messageId) else { return }
        guard sessions[loc.sessionIndex].pendingConfirmation != nil else { return }
        sessions[loc.sessionIndex].pendingConfirmation = nil
        schedulePersistSession(containing: messageId)
    }

    // MARK: - Structured Question（ask_user 表单作答）

    /// 用户提交表单作答：答案 JSON 经 resume(.answered) 回灌引擎，工具循环继续。
    /// 重启后没有原引擎的旧表单只供核对，不把作答变成新模型请求。
    func answerQuestion(_ answer: QuestionFormAnswer) {
        guard let sessionId = activeSessionId,
              let pending = pendingQuestions[sessionId] else { return }
        if let run = runState.current(for: sessionId), run.engine != nil {
            let taskID = metricTaskID(for: pending.messageId)
            Task { await recordProductEvent(.manualIntervention, taskID: taskID) }
            pendingQuestions[sessionId] = nil
            clearPersistedQuestion(containing: pending.messageId)
            resumeRun(run, action: .answer(json: answer.encodedJSON()))
        }
    }

    /// 用户取消作答：resume(.cancelled) 回灌，模型改用默认方案或说明缺失信息
    func cancelQuestion() {
        guard let sessionId = activeSessionId,
              let pending = pendingQuestions[sessionId] else { return }
        if let run = runState.current(for: sessionId), run.engine != nil {
            pendingQuestions[sessionId] = nil
            clearPersistedQuestion(containing: pending.messageId)
            resumeRun(run, action: .cancelQuestion)
        }
    }

    /// 清除会话上的持久化提问快照（作答/取消/停止后调用）
    private func clearPersistedQuestion(containing messageId: UUID) {
        guard let loc = locate(messageId) else { return }
        guard sessions[loc.sessionIndex].pendingQuestion != nil else { return }
        sessions[loc.sessionIndex].pendingQuestion = nil
        schedulePersistSession(containing: messageId)
    }

    private enum InterruptedInteraction { case confirmation, question }

    func endInterruptedConfirmation(prepareContinueDraft: Bool = false) async {
        await endInterruptedInteraction(.confirmation, prepareContinueDraft: prepareContinueDraft)
    }

    func endInterruptedQuestion(prepareContinueDraft: Bool = false) async {
        await endInterruptedInteraction(.question, prepareContinueDraft: prepareContinueDraft)
    }

    /// Only a database commit may dismiss a restored card. The display snapshot
    /// has no executable approval or answer identity, so this records manual
    /// recovery without sending a new model request or granting permission.
    private func endInterruptedInteraction(_ kind: InterruptedInteraction, prepareContinueDraft: Bool) async {
        guard let sessionID = activeSessionId,
              !endingInterruptedSessionIds.contains(sessionID),
              !isSessionRunning(sessionID), runState.current(for: sessionID) == nil,
              let service = sessionService else { return }
        guard !isExecutionBlocked(sessionID) else {
            errorMessage = L.string("chat.interrupted.review_in_task_center")
            return
        }
        let messageID: UUID
        switch kind {
        case .confirmation:
            guard let pending = pendingConfirmations[sessionID], pending.approvalID == nil else { return }
            messageID = pending.messageId
        case .question:
            guard let pending = pendingQuestions[sessionID] else { return }
            messageID = pending.messageId
        }
        let originalSpace = space
        endingInterruptedSessionIds.insert(sessionID)
        sessionWriteGenerations[sessionID, default: 0] &+= 1
        defer { endingInterruptedSessionIds.remove(sessionID) }

        // Let older App writes finish first. New queued saves see the generation
        // change or the ending flag, so they cannot restore the old pending card.
        while savingCounts[sessionID, default: 0] > 0 {
            try? await Task.sleep(for: .milliseconds(10))
            guard space == originalSpace, !Task.isCancelled else { return }
        }
        guard space == originalSpace else { return }
        guard !isExecutionBlocked(sessionID) else {
            errorMessage = L.string("chat.interrupted.review_in_task_center")
            return
        }
        guard let loc = locate(messageID), sessions[loc.sessionIndex].id == sessionID else { return }
        var updated = sessions[loc.sessionIndex]
        switch kind {
        case .confirmation:
            guard updated.pendingConfirmation?.messageId == messageID,
                  pendingConfirmations[sessionID]?.messageId == messageID,
                  pendingConfirmations[sessionID]?.approvalID == nil else { return }
            updated.pendingConfirmation = nil
        case .question:
            guard updated.pendingQuestion?.messageId == messageID,
                  pendingQuestions[sessionID]?.messageId == messageID else { return }
            updated.pendingQuestion = nil
        }
        updated.messages[loc.messageIndex].runStatus = .recoveryRequired
        if var variations = updated.messages[loc.messageIndex].variations {
            let active = updated.messages[loc.messageIndex].activeVariationIndex
            if variations.indices.contains(active) {
                variations[active].runStatus = .recoveryRequired
                updated.messages[loc.messageIndex].variations = variations
            }
        }
        updated.updatedAt = Date()
        do {
            try await service.save(updated, changedMessageIndexFrom: max(0, loc.messageIndex - 1))
        } catch {
            if space == originalSpace { errorMessage = L.string("chat.interrupted.end_failed") }
            HubLogger.shared.warning("Interrupted conversation state could not be saved (\(HubLogger.safeErrorSummary(error)))")
            return
        }
        guard space == originalSpace, let current = locate(messageID),
              sessions[current.sessionIndex].id == sessionID else { return }
        switch kind {
        case .confirmation:
            guard sessions[current.sessionIndex].pendingConfirmation?.messageId == messageID else { return }
            sessions[current.sessionIndex].pendingConfirmation = nil
            pendingConfirmations[sessionID] = nil
        case .question:
            guard sessions[current.sessionIndex].pendingQuestion?.messageId == messageID else { return }
            sessions[current.sessionIndex].pendingQuestion = nil
            pendingQuestions[sessionID] = nil
        }
        sessions[current.sessionIndex].messages[current.messageIndex].runStatus = .recoveryRequired
        syncActiveVariationSnapshot(messageId: messageID)
        sessions[current.sessionIndex].updatedAt = updated.updatedAt
        if prepareContinueDraft, activeSessionId == sessionID {
            let trace = savedTrace(messageID: messageID)
            let steps = trace.filter(\.succeeded).map { entry in
                let preview = entry.resultPreview.trimmingCharacters(in: .whitespacesAndNewlines)
                return preview.isEmpty ? entry.toolName : "\(entry.toolName): \(preview)"
            }.joined(separator: "\n")
            if !steps.isEmpty {
                let draft = L.format("product.task.retry.prompt", steps)
                if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    inputText = draft
                } else {
                    inputText += "\n\n" + draft
                }
                saveDraftForActive()
            }
        }
    }

    func stop() {
        guard let sessionId = activeSessionId else { return }
        guard let run = runState.current(for: sessionId) else { return }
        requestStop(run: run)
    }

    func requestStop(run: ChatRunContext) {
        run.endInteractions()
        let sessionId = run.sessionID
        guard isCurrentRun(run), !run.hasFinalResponse, !run.isFinishing else { return }
        if run.goalID != nil, run.goalRequestedStop == nil {
            run.goalRequestedStop = .userPaused
            requestedGoalStops[sessionId] = .userPaused
        }
        // 停止请求是异步的：保留运行身份直到任务真正收尾。
        // 这样发送入口不会在子进程/网络请求尚未退出时重新打开，界面也能显示“正在停止”。
        guard !stoppingSessionIds.contains(sessionId) else { return }
        stoppingSessionIds.insert(sessionId)
        if pendingConfirmations[sessionId] != nil {
            recordApprovalAudit(
                sessionID: sessionId,
                decision: "revoked",
                reason: "cancelled_by_user"
            )
        }
        pendingConfirmations[sessionId] = nil
        pendingQuestions[sessionId] = nil
        if let loc = locate(run.messageID) {
            sessions[loc.sessionIndex].pendingConfirmation = nil
            sessions[loc.sessionIndex].pendingQuestion = nil
        }
        // 审核在途的被取消运行：其迟到结果按身份失效被丢弃，这里同步清掉审核态
        autoReviewingSessionIds.remove(sessionId)
        run.updateAutoReview(false)
        run.engine?.revokeTaskAuthorization()
        if run.isStreaming {
            run.task?.cancel()
        } else {
            // 挂起轮已退出执行任务，直接沿同一取消收尾路径保存，不能通过 resume 批准旧工具。
            run.isFinishing = true
            ChatRunRegistry.shared.add(self, runID: run.id)
            run.task = Task { await self.settleCancelledRun(run) }
        }
    }

    private func settleCancelledRun(_ run: ChatRunContext) async {
        guard isCurrentRun(run) else { return }
        run.isFinishing = true
        run.isStreaming = false
        commitStreaming(run)
        if run.isHandingOff { finishRun(run: run); return }
        run.engine?.revokeTaskAuthorization()
        if pendingConfirmations[run.sessionID]?.messageId == run.messageID {
            pendingConfirmations[run.sessionID] = nil
        }
        if pendingQuestions[run.sessionID]?.messageId == run.messageID {
            pendingQuestions[run.sessionID] = nil
        }
        if let loc = locate(run.messageID) {
            sessions[loc.sessionIndex].pendingConfirmation = nil
            sessions[loc.sessionIndex].pendingQuestion = nil
        }
        autoReviewingSessionIds.remove(run.sessionID)
        run.hasFinalResponse = true
        // 保存不继承执行任务的取消状态，当前轮落盘成功后才释放立即发送请求。
        await Task { @MainActor in
            guard self.isCurrentRun(run) else { return }
            self.finalizeCancelledRun(run: run)
            self.syncActiveVariationSnapshot(messageId: run.messageID)
            let saved = await self.persistSession(containing: run.messageID)
            await self.finishGoalRun(run, reason: run.goalRequestedStop ?? .userPaused, sessionSaved: saved)
            self.completeRun(run, saved: saved, resumeQueue: false)
        }.value
    }

    func settleRunError(_ error: Error, run: ChatRunContext) async {
        if Task.isCancelled || error is CancellationError {
            await settleCancelledRun(run)
            return
        }
        guard isCurrentRun(run) else { return }
        if run.isHandingOff { finishRun(run: run); return }
        run.isFinishing = true
        run.isStreaming = false
        commitStreaming(run)
        run.hasFinalResponse = true
        refreshContextReport(run: run)
        refreshReasoningUsage(run: run)
        let errorMessage: String
        if let arrangement = error as? TurnArrangementError, arrangement == .missingReceipt,
           let detail = Self.arrangementFailureDetail(
               spec: run.engine?.requestReport.executionSpec,
               trace: run.engine?.traceEntries ?? []
           ) {
            errorMessage = L.errorDescription(error) + "\n" + detail
        } else {
            errorMessage = L.errorDescription(error)
        }
        replaceAssistantWithError(id: run.messageID, message: errorMessage)
        syncActiveVariationSnapshot(messageId: run.messageID)
        let saved = await persistSession(containing: run.messageID)
        await finishGoalRun(run, reason: Self.goalFailureReason(error), sessionSaved: saved)
        completeRun(run, saved: saved, resumeQueue: false)
    }

    static func arrangementFailureDetail(spec: TurnExecutionSpec?, trace: [DispatcherTraceEntry]) -> String? {
        let required = spec?.requiredTool
        guard let failed = trace.last(where: { !$0.succeeded && (required == nil || $0.toolName == required) }) else {
            return nil
        }
        if let reasons = failed.evidence?.teamRun?.failure?.reasons, !reasons.isEmpty {
            return reasons.prefix(4).joined(separator: "\n")
        }
        // Legacy traces have no structured reason; keep the older bounded display fallback.
        let raw = (failed.resultFull ?? failed.resultPreview).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }

        func firstBullet(under header: String) -> String? {
            guard let index = lines.firstIndex(of: header) else { return nil }
            for line in lines[(index + 1)...] {
                if line.isEmpty { continue }
                if line.hasPrefix("- ") {
                    return String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                }
                break
            }
            return nil
        }

        var picked = firstBullet(under: "Errors:")
            ?? firstBullet(under: "Verification issues:")
        if picked == nil, let failedVerification = lines.first(where: { $0.hasPrefix("Verification: failed") }) {
            picked = failedVerification
        }
        if picked == nil {
            for prefix in ["- [failed] ", "- [blocked] ", "- [needsInput] "] {
                if let match = lines.first(where: { $0.hasPrefix(prefix) }) {
                    picked = String(match.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }
        if picked == nil {
            picked = firstBullet(under: "Open questions:")
        }
        if picked == nil {
            let ignoredPrefixes = ["Team task:", "Task ID:", "Estimated:"]
            picked = lines.first { line in
                !line.isEmpty && !ignoredPrefixes.contains(where: { line.hasPrefix($0) })
            } ?? lines.first { !$0.isEmpty }
        }
        let candidate = (picked ?? "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        if candidate.count <= 240 { return candidate }
        return String(candidate.prefix(239)) + "…"
    }

    /// 普通停止/失败冻结原队列；只有显式立即发送或正常完成才触发后续派发。
    func completeRun(_ run: ChatRunContext, saved: Bool, resumeQueue: Bool) {
        guard isCurrentRun(run) else { return }
        finishRun(run: run)
        guard saved || run.terminalSaveSucceeded, pendingGoalReceipts[run.sessionID] == nil else { return }
        sendQueue.releaseImmediate(for: run.sessionID, after: run.id)
        if resumeQueue || sendQueue.immediate(for: run.sessionID) != nil {
            drainQueue(for: run.sessionID)
        }
    }

    // MARK: - Auto Review（自动审核待确认调用）

    /// 审核所有待确认调用，规则无法放行时给出原因；不修改已有授权范围。
    func startAutoReview(run: ChatRunContext) {
        guard run.autoReviewEnabled, !run.isStreaming, let engine = run.engine,
              !autoReviewingSessionIds.contains(run.sessionID),
              engine.pendingAutoReviewRequest() != nil else { return }
        let sessionId = run.sessionID
        let revision = run.autoReviewRevision
        autoReviewingSessionIds.insert(sessionId)
        let environment = AutoReviewEnvironment(space: run.space, workspacePath: run.workspacePath)
        Task { [weak self] in
            guard let self else { return }
            guard let evaluation = await engine.reviewPending(environment: environment) else {
                if self.isCurrentRun(run), run.autoReviewRevision == revision {
                    self.autoReviewingSessionIds.remove(sessionId)
                }
                return
            }
            self.finishAutoReview(evaluation, run: run, revision: revision)
        }
    }

    /// 关闭/重新开启、停止或换轮后的旧审核结果不能放行，也不能清除新审核的进度。
    private func finishAutoReview(_ evaluation: AutoReviewEvaluation, run: ChatRunContext, revision: UInt) {
        let sessionId = run.sessionID
        guard isCurrentRun(run), run.engine != nil, run.space == space,
              run.acceptsAutoReview(revision: revision),
              pendingConfirmations[sessionId]?.messageId == run.messageID else { return }
        autoReviewingSessionIds.remove(sessionId)
        let request = evaluation.request
        recordAutoReview(request: request, decision: evaluation.decision)
        switch evaluation.decision {
        case .approve:
            pendingConfirmations[sessionId] = nil
            clearPersistedConfirmation(containing: run.messageID)
            resumeRun(run, action: .autoApproved(callId: request.callId, revision: revision,
                generation: request.authorizationGeneration, digest: request.callDigest))
        case .manual(let reason):
            setPendingReviewReason(reason, sessionId: sessionId)
        case .reject(let reason):
            pendingConfirmations[sessionId] = nil
            clearPersistedConfirmation(containing: run.messageID)
            resumeRun(run, action: .autoRejected(callId: request.callId, reason: reason))
        }
    }

    func setPendingReviewReason(_ reason: String, sessionId: UUID) {
        guard let pending = pendingConfirmations[sessionId] else { return }
        let requirement = (pending.requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool))
            .withAutoReviewReason(reason)
        pendingConfirmations[sessionId] = PendingConfirmation(
            messageId: pending.messageId, toolName: pending.toolName,
            argumentsDisplay: pending.argumentsDisplay, changePreview: pending.changePreview,
            requirement: requirement, approvalID: pending.approvalID
        )
        if let loc = locate(pending.messageId) {
            sessions[loc.sessionIndex].pendingConfirmation = PendingConfirmationSnapshot(
                messageId: pending.messageId, toolName: pending.toolName,
                argumentsDisplay: pending.argumentsDisplay, changePreview: pending.changePreview,
                requirement: requirement
            )
            schedulePersistSession(containing: pending.messageId)
        }
    }

    /// 写入审核记录（按空间存 JSON；只记调用 ID/工具/规则版本/决策/短原因，不记敏感参数）
    func recordAutoReview(request: AutoReviewRequest, decision: AutoReviewDecision) {
        // 固定到本模型归属空间：审核在途时用户可能已切到另一空间
        guard let store = spaceScope.makeSkillStore() else { return }
        let log = AutoReviewAuditLog(skillsDirectoryURL: store.skillsDirectoryURL)
        let entry = AutoReviewAuditEntry(request: request, decision: decision)
        Task.detached { log.record(entry) }
    }

    /// 人工批准/拒绝/撤销也进入同一份审核记录；只记稳定标识与短原因。
    private func recordApprovalAudit(sessionID: UUID, decision: String, reason: String) {
        guard let pending = pendingConfirmations[sessionID],
              let store = spaceScope.makeSkillStore() else { return }
        let log = AutoReviewAuditLog(skillsDirectoryURL: store.skillsDirectoryURL)
        let entry = AutoReviewAuditEntry(
            callId: "manual:" + pending.messageId.uuidString,
            toolName: pending.toolName,
            decision: decision,
            reason: reason
        )
        Task.detached { log.record(entry) }
    }

    /// 恢复快照没有原调用 ID，使用明确的 restored 身份记录人工恢复原因。
    func recordRestoredConfirmation(sessionId: UUID) {
        guard let pending = pendingConfirmations[sessionId] else { return }
        let requirement = pending.requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool)
        let request = AutoReviewRequest(
            callId: "restored:" + pending.messageId.uuidString, toolName: pending.toolName,
            argumentsJSON: "{}", requirement: requirement,
            route: .manualOnly, sideEffectClass: .nonIdempotentWrite
        )
        recordAutoReview(request: request, decision: .manual(reason: requirement.autoReviewReason ?? "recovery_requires_confirmation"))
    }
}
