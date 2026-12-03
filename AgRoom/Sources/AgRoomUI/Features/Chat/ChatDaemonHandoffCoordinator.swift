import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Daemon Handoff（退出移交守护进程）

    /// 可移交的运行：流式运行中、未挂在确认/提问卡上（挂起态已随会话持久化，走既有重启恢复路径），
    /// 且引擎处在工具批边界上。
    ///
    /// 批中间不移交：那时的快照会留下「有 toolCalls 无 toolResult」的状态，接管方无法
    /// 判定这些副作用是否已经执行（见 `DispatcherEngine.isAtRecoverableBoundary`）。
    private func handoffableRuns() -> [ChatRunContext] {
        runState.allRuns.filter { run in
            run.isStreaming
                && run.goalID == nil
                && !run.isHandingOff
                && !stoppingSessionIds.contains(run.sessionID)
                && sendQueue.immediate(for: run.sessionID) == nil
                && run.engine?.isAtRecoverableBoundary == true
                && run.engine?.hasRemoteMCPTools != true
                && pendingConfirmations[run.sessionID] == nil
                && pendingQuestions[run.sessionID] == nil
                && savingCounts[run.sessionID, default: 0] == 0
                && !metadataMutationSessionIds.contains(run.sessionID)
        }
    }

    /// 是否存在可移交的运行
    var canHandoffToDaemon: Bool { !handoffableRuns().isEmpty }
    var activeHandoffableRunCount: Int { handoffableRuns().count }
    var hasUncertainHandoffClaims: Bool { !uncertainHandoffs.isEmpty }
    /// A still executing or unsaved local run cannot disappear with App exit.
    /// A confirmation/question already durably suspended has a review-only
    /// restart path and need not keep the process alive.
    var hasUnhandoffableRunningRuns: Bool {
        if hasUncertainHandoffClaims || !attachmentPreparations.isEmpty { return true }
        let eligible = Set(handoffableRuns().map(\.id))
        return runState.allRuns.contains { run in
            guard !run.isHandingOff else { return false }
            if run.isFinishing { return true }
            if savingCounts[run.sessionID, default: 0] > 0 ||
                persistFailuresBySession[run.sessionID] != nil ||
                permissionWriteTasks[run.sessionID] != nil { return true }
            if !run.isStreaming && !run.suspensionPersisted { return true }
            return run.isStreaming && !eligible.contains(run.id)
        }
    }

    /// 写移交文件并取消本地任务（App 退出路径由 ChatRunRegistry 调用）。
    /// A、B 同时运行时逐个按运行登记处移交，已执行的工具不会重跑；返回成功移交的轮数
    func handoffToDaemon() -> Int {
        var count = 0
        // A previous create may have returned after an uncertain rename. The
        // same frozen record can be retried only after proving absence, or
        // accepted only after exact durable identity/snapshot comparison.
        for (sessionID, pending) in uncertainHandoffs {
            let origin = DaemonRecordOrigin.space(pending.record.space)
            var presence = handoffStore.recordPresence(matching: pending.record, origin: origin)
            if case .absent = presence {
                if handoffStore.createHandoffRecord(pending.record) {
                    presence = handoffStore.recordPresence(matching: pending.record, origin: origin)
                } else {
                    presence = handoffStore.recordPresence(matching: pending.record, origin: origin)
                }
            }
            guard case .valid = presence else { continue }
            uncertainHandoffs[sessionID] = nil
            finishRun(run: pending.run)
            count += 1
        }
        for run in handoffableRuns() {
            guard let engine = run.engine,
                  let claim = engine.claimHandoffSnapshot() else { continue }
            var handoffSettings = Self.currentRunSettings(
                mode: mode(forSession: run.sessionID), workspacePath: run.workspacePath,
                autoReviewEnabled: run.autoReviewEnabled, permissionMode: run.permissionMode)
            if let session = sessions.first(where: { $0.id == run.sessionID }) {
                handoffSettings.dataPolicy = session.dataPolicy
                handoffSettings.allowsHostExecution = session.allowsHostExecution
            }
            handoffSettings.taskAuthorization = claim.taskAuthorization
            handoffSettings.taskBudget = claim.taskBudget
            handoffSettings.resourceContext = claim.resourceContext
            handoffSettings.modelParameters = engine.modelParameterSnapshot
            if let parameters = engine.modelParameterSnapshot {
                handoffSettings.chatMode = parameters.workflowMode ?? handoffSettings.chatMode
                handoffSettings.maxTokens = parameters.config.maxTokens
                handoffSettings.temperature = parameters.config.temperature
                handoffSettings.reasoningEffortRaw = parameters.config.reasoningEffort?.rawValue
                handoffSettings.maxSteps = parameters.maxSteps
            }
            // 交付给守护进程的是持久化状态机记录（pending → running → committing → completed）
            var record = DaemonRunRecord(
                space: run.space,
                sessionId: run.sessionID,
                assistantMessageId: run.messageID,
                state: .pending,
                snapshot: claim.snapshot,
                settings: handoffSettings
            )
            record.restorationToken = sessions.first(where: { $0.id == run.sessionID })?.restorationToken
            if !handoffStore.createHandoffRecord(record) {
                switch handoffStore.recordPresence(matching: record, origin: .space(run.space)) {
                case .absent:
                    engine.releaseHandoffClaim(claim)
                    continue
                case .valid:
                    // The atomic rename completed despite the reported error.
                    break
                case .uncertain:
                    // Do not let a possibly written record race the local run.
                    // Preserve the original file for inspection; do not replace
                    // possibly corrupted evidence with a new record.
                    HubLogger.shared.error("Daemon handoff record state is uncertain; local execution will stop")
                    engine.commitHandoffClaim(claim)
                    run.isHandingOff = true
                    handedOffSessionIds.insert(run.sessionID)
                    handedOffRecordIDs[run.sessionID] = record.id
                    uncertainHandoffs[run.sessionID] = (run, record)
                    sessionWriteGenerations[run.sessionID, default: 0] &+= 1
                    run.streamBuffer = ""
                    run.reasoningBuffer = ""
                    run.task?.cancel()
                    continue
                }
            } else if case .valid = handoffStore.recordPresence(matching: record, origin: .space(run.space)) {
                // The returned success must still refer to this exact frozen
                // generation; a concurrent replacement is not a handoff.
            } else {
                engine.commitHandoffClaim(claim)
                run.isHandingOff = true
                handedOffSessionIds.insert(run.sessionID)
                handedOffRecordIDs[run.sessionID] = record.id
                uncertainHandoffs[run.sessionID] = (run, record)
                sessionWriteGenerations[run.sessionID, default: 0] &+= 1
                run.streamBuffer = ""
                run.reasoningBuffer = ""
                run.task?.cancel()
                continue
            }
            engine.commitHandoffClaim(claim)
            // 移交成功后立即释放本地运行槽。Daemon 的完成通知可能先于
            // 取消回调到达；若仍保留 current，刷新会把权威写回误判为本地运行而跳过。
            // 迟到的流事件和 catch 路径仍由 isHandingOff 拒绝写回。
            run.isHandingOff = true
            handedOffSessionIds.insert(run.sessionID)
            handedOffRecordIDs[run.sessionID] = record.id
            sessionWriteGenerations[run.sessionID, default: 0] &+= 1
            run.streamBuffer = ""
            run.reasoningBuffer = ""
            run.task?.cancel()
            finishRun(run: run)
            count += 1
        }
        return count
    }

    /// 守护进程后台任务全部完成后从库刷新：
    /// 摘要元数据更新 + 已加载会话重载消息（后台完成的正文/思维链/轨迹 + 挂起快照）
    func refreshFromDatabase() async {
        guard let sessionService, isLoaded else { return }
        let initialIDs = Set(sessions.map(\.id))
        guard let summaries = try? await sessionService.getSummaries() else { return }
        // The completion notification reaches this path after daemon records
        // are removed. Until then, stale App saves remain disabled.
        let ownership = handoffStore.ownershipSnapshot()
        let completedHandoffs = handedOffSessionIds.filter {
            guard uncertainHandoffs[$0] == nil else { return false }
            guard !ownership.hasUnattributedQuarantine,
                  !ownership.unattributedSpaces.contains(space),
                  ownership.blockedSessionIdsBySpace[space]?.contains($0) != true,
                  !(observesHostServices && DaemonSupervisor.shared.isBackgroundRun(space: space, sessionID: $0)),
                  let recordID = handedOffRecordIDs[$0] else { return false }
            switch handoffStore.recordStatus(id: recordID, origin: .space(space)) {
            case .absent, .completed: return true
            case .active, .recoveryRequired, .uncertain: return false
            }
        }
        let completedGenerations = Dictionary(uniqueKeysWithValues: completedHandoffs.map {
            ($0, sessionWriteGenerations[$0, default: 0])
        })
        // 以库内摘要为准；已加载会话保留内存态（消息随后按需重载）
        var byId = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        for summary in summaries {
            if var existing = byId[summary.id] {
                if protectsLocalState(summary.id) { continue }
                existing.title = summary.title
                existing.updatedAt = summary.updatedAt
                existing.isHidden = summary.isHidden
                // 同步归档归属：后台可能改过归档状态，缺同步会让选择继续按过期归档判断
                existing.isArchived = summary.isArchived
                // 守护进程可能在本轮改过模式：以库内为准，避免界面保留过期值
                existing.mode = summary.mode
                existing.allowsHostExecution = summary.allowsHostExecution
                existing.dataPolicy = summary.dataPolicy
                existing.permissionMode = summary.permissionMode
                existing.autoReviewEnabled = summary.autoReviewEnabled
                existing.restorationToken = summary.restorationToken
                byId[summary.id] = existing
            } else {
                byId[summary.id] = summary
            }
        }
        let retained = sessions.filter { (!initialIDs.contains($0.id) || protectsLocalState($0.id)) }
        let databaseIDs = Set(summaries.map(\.id))
        sessions = summaries.map { byId[$0.id] ?? $0 } + retained.filter { !databaseIDs.contains($0.id) }
        // 元数据可能改变归档/隐藏归属：重新校验选择，避免停留在不符合当前规则的历史会话
        reconcileSelection()

        // 跨 await 只持有稳定 id，不持有下标：`sessions` 在每次 await 期间都可能被
        // 删除/重排（用户删会话、新建会话），旧下标轻则写到别的会话上，重则越界崩溃。
        let loadedIds = sessions.filter { $0.isMessagesLoaded && !protectsLocalState($0.id) }.map(\.id)
        var authoritativeReloads = Set(sessions.filter { !$0.isMessagesLoaded }.map(\.id))
        for id in loadedIds {
            guard let initial = sessions.first(where: { $0.id == id }) else { continue }
            if id != activeSessionId {
                if let index = sessions.firstIndex(where: { $0.id == id }), !protectsLocalState(id) {
                    sessions[index].messages = []; sessions[index].isMessagesLoaded = false; sessions[index].messageOffset = 0
                    authoritativeReloads.insert(id)
                }
                continue
            }
            if let page = try? await sessionService.getMessagePage(id: id) {
                // 重新定位：上面的 await 期间数组可能已经变化
                guard let current = sessions.firstIndex(where: { $0.id == id }), !protectsLocalState(id), sessions[current].messages == initial.messages else { continue }
                sessions[current].messages = page.messages
                sessions[current].messageOffset = page.offset
                sessions[current].restorationToken = page.restorationToken
                sessions[current].messageLoadHealth = page.health
                authoritativeReloads.insert(id)
            }
            // 后台写回后库内用量已是权威：清掉本会话本地实时快照，避免重复计入。
            // 本会话仍在本地运行则保留（快照尚未落库，清掉会丢本轮累计）
            if !isSessionRunning(id) { liveTokenUsageBySession[id] = nil }
            // 后台停在确认/提问挂起上：恢复挂起卡（与 loadMessagesIfNeeded 同守卫——
            // 本会话无运行/无内存挂起态时，库内快照才是权威来源）
            let pending = try? await sessionService.getPendingSnapshots(id: id)
            guard let current = sessions.firstIndex(where: { $0.id == id }) else { continue }
            if let snapshot = pending?.confirmation,
               pendingConfirmations[id] == nil, pendingQuestions[id] == nil,
               !isSessionRunning(id), runState.current(for: id) == nil,
               locate(snapshot.messageId) != nil {
                sessions[current].pendingConfirmation = snapshot
                pendingConfirmations[id] = PendingConfirmation(
                    messageId: snapshot.messageId,
                    toolName: snapshot.toolName,
                    argumentsDisplay: snapshot.argumentsDisplay,
                    changePreview: snapshot.changePreview,
                    requirement: (snapshot.requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool))
                        .withAutoReviewReason("recovery_requires_confirmation")
                )
                recordRestoredConfirmation(sessionId: id)
            }
            if let snapshot = pending?.question,
                pendingQuestions[id] == nil,
                !isSessionRunning(id), runState.current(for: id) == nil,
                locate(snapshot.messageId) != nil {
                sessions[current].pendingQuestion = snapshot
                pendingQuestions[id] = PendingQuestion(messageId: snapshot.messageId, form: snapshot.form)
            }
        }
        // Keep ownership until local message bytes are replaced by daemon data
        // or unloaded. Old save tasks retain the generation captured at enqueue.
        let releasable = completedHandoffs.intersection(authoritativeReloads).filter {
            sessionWriteGenerations[$0, default: 0] == completedGenerations[$0]
        }
        handedOffSessionIds.subtract(releasable)
        for id in releasable { handedOffRecordIDs[id] = nil }
        loadActiveTrace()
    }

    func refreshAfterRestore() async {
        guard let service = sessionService, let summaries = try? await service.getSummaries() else { return }
        for summary in summaries {
            guard let index = sessions.firstIndex(where: { $0.id == summary.id }),
                  sessions[index].restorationToken != summary.restorationToken else { continue }
            if let run = runState.current(for: summary.id) {
                run.engine?.revokeTaskAuthorization()
                run.task?.cancel()
                runState.clear(for: summary.id)
                ChatRunRegistry.shared.remove(runID: run.id)
            }
            pendingConfirmations[summary.id] = nil
            pendingQuestions[summary.id] = nil
            persistFailuresBySession[summary.id] = nil
            autoReviewingSessionIds.remove(summary.id)
            stoppingSessionIds.remove(summary.id)
            sendQueue.removeAll(for: summary.id)
            messageLoadGenerations[summary.id, default: 0] += 1
            sessions[index] = summary
            tracePanelBySession[summary.id] = nil
        }
        await refreshFromDatabase()
        await loadMessagesIfNeeded()
    }

    /// 中止轮收尾：把引擎已累计的 Token 用量与已执行轨迹写回消息——
    /// 中止的回答同样显示用量、轨迹与操作栏（重试/复制/版本切换）。
    /// 用量/轨迹取自本运行上下文，旧运行不会读到新运行的引擎
    func finalizeCancelledRun(run: ChatRunContext) {
        guard let loc = locate(run.messageID) else { return }
        refreshContextReport(run: run)
        refreshReasoningUsage(run: run)
        sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = .cancelled
        sessions[loc.sessionIndex].messages[loc.messageIndex].providerTurn = nil
        // 已有内容（流式写回过或思维链）时保留为部分回答；完全为空则标注已中止
        if sessions[loc.sessionIndex].messages[loc.messageIndex].content.isEmpty
            && (sessions[loc.sessionIndex].messages[loc.messageIndex].thoughts ?? "").isEmpty {
            sessions[loc.sessionIndex].messages[loc.messageIndex].content = L.string("chat.stopped")
        }
        if let engine = run.engine {
            let usage = engine.usageSnapshot
            if usage.tokens > 0 {
                sessions[loc.sessionIndex].messages[loc.messageIndex].tokenCount = usage.tokens
                sessions[loc.sessionIndex].messages[loc.messageIndex].inputTokens = usage.inputTokens
                sessions[loc.sessionIndex].messages[loc.messageIndex].outputTokens = usage.outputTokens
            }
            // 轨迹面板数据源：本运行上下文累计的轨迹，写回消息持久化
            if !run.trace.isEmpty {
                sessions[loc.sessionIndex].messages[loc.messageIndex].trace = run.trace
            }
        }
        if run.goalExecution == nil { run.engine = nil }
    }

    var activeIndex: Int? {
        guard let id = activeSessionId else { return nil }
        return sessions.firstIndex(where: { $0.id == id })
    }
}
