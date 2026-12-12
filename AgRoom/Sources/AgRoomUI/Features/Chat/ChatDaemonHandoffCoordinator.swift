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
                && !run.isFinishing && !run.hasFinalResponse
                && persistFailuresBySession[run.sessionID] == nil
                && permissionWriteTasks[run.sessionID] == nil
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

    /// 当前运行是否支持退出移交守护进程（供运行条前置提示，避免退出时突然被拦）。
    enum BackgroundRunCapability: Equatable {
        case handoffSupported
        case foregroundOnly(reasonKey: String)
    }

    func backgroundRunCapability(forSession sessionID: UUID) -> BackgroundRunCapability? {
        guard let run = runState.allRuns.first(where: { $0.sessionID == sessionID }), run.isStreaming else { return nil }
        if run.goalID != nil {
            return .foregroundOnly(reasonKey: "daemon.blocker.goal")
        }
        if run.engine?.hasRemoteMCPTools == true {
            return .foregroundOnly(reasonKey: "daemon.blocker.remote_mcp")
        }
        if run.engine?.isAtRecoverableBoundary != true {
            return .foregroundOnly(reasonKey: "daemon.blocker.tool_batch")
        }
        if pendingConfirmations[sessionID] != nil || pendingQuestions[sessionID] != nil {
            return .foregroundOnly(reasonKey: "daemon.blocker.waiting_user")
        }
        return .handoffSupported
    }

    // A durably suspended card can be reviewed after restart. Never cancel
    // a frozen claim as a local run, even when its record is uncertain.
    var localQuitRuns: [ChatRunContext] {
        runState.allRuns.filter { run in
            !run.isHandingOff && (run.isStreaming || run.isFinishing || run.hasFinalResponse
                || !run.suspensionPersisted || savingCounts[run.sessionID, default: 0] > 0
                || persistFailuresBySession[run.sessionID] != nil || permissionWriteTasks[run.sessionID] != nil)
        }
    }

    var hasLocalQuitWork: Bool {
        !attachmentPreparations.isEmpty || !preparingGoalSessions.isEmpty || !localQuitRuns.isEmpty
    }

    var hasUnhandoffableRunningRuns: Bool {
        if hasUncertainHandoffClaims || !attachmentPreparations.isEmpty || !preparingGoalSessions.isEmpty { return true }
        let eligible = Set(handoffableRuns().map(\.id))
        return localQuitRuns.contains { !eligible.contains($0.id) }
    }

    func stopLocalWorkForQuit() {
        for preparation in attachmentPreparations.values { preparation.cancel() }
        for run in localQuitRuns where !run.hasFinalResponse && !run.isFinishing {
            requestStop(run: run)
        }
    }

    /// 交接尝试后，未能写入交接记录的运行也需要列入停止确认。
    func quitBlockerLines(includingRemainingRuns: Bool = false) -> [String] {
        var lines: [String] = []
        let spaceLabel = L.string(space.nameKey)
        let eligible = Set(handoffableRuns().map(\.id))
        if !attachmentPreparations.isEmpty {
            lines.append("• [\(spaceLabel)] \(L.string("daemon.blocker.attachments"))")
        }
        if !preparingGoalSessions.isEmpty {
            lines.append("• [\(spaceLabel)] \(L.string("daemon.blocker.goal"))")
        }
        for run in localQuitRuns where includingRemainingRuns || !eligible.contains(run.id) {
            let title = sessions.first(where: { $0.id == run.sessionID })?.displayTitle ?? L.string("chat.new")
            let reasonKey: String
            if run.goalID != nil {
                reasonKey = "daemon.blocker.goal"
            } else if run.engine?.hasRemoteMCPTools == true {
                reasonKey = "daemon.blocker.remote_mcp"
            } else if run.isFinishing || savingCounts[run.sessionID, default: 0] > 0 {
                reasonKey = "daemon.blocker.saving"
            } else if run.engine?.isAtRecoverableBoundary != true {
                reasonKey = "daemon.blocker.tool_batch"
            } else {
                reasonKey = "daemon.blocker.active"
            }
            lines.append("• [\(spaceLabel)] \(title) — \(L.string(reasonKey))")
        }
        return lines
    }

    /// 写移交文件并取消本地任务（App 退出路径由 ChatRunRegistry 调用）。
    /// A、B 同时运行时逐个按运行登记处移交，已执行的工具不会重跑；返回成功移交的轮数
    func handoffToDaemon() -> Int {
        revokeForegroundInteractions()
        var count = 0
        // A previous create may have returned after an uncertain rename. The
        // same frozen record can be retried only after proving absence, or
        // accepted only after exact durable identity/snapshot comparison.
        for (sessionID, pending) in uncertainHandoffs {
            let origin = DaemonRecordOrigin.space(pending.record.space)
            var presence = handoffStore.recordPresence(matching: pending.record, origin: origin)
            if case .absent = presence {
                _ = handoffStore.createHandoffRecord(pending.record)
                presence = handoffStore.recordPresence(matching: pending.record, origin: origin)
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
            let created = handoffStore.createHandoffRecord(record)
            let presence = handoffStore.recordPresence(matching: record, origin: .space(run.space))
            // Only a failed write with proven absence permits the local engine to continue.
            if !created, case .absent = presence {
                engine.releaseHandoffClaim(claim)
                continue
            }
            engine.commitHandoffClaim(claim)
            run.isHandingOff = true
            handedOffSessionIds.insert(run.sessionID)
            handedOffRecordIDs[run.sessionID] = record.id
            sessionWriteGenerations[run.sessionID, default: 0] &+= 1
            run.discardPendingDeltas()
            // Register an uncertain claim before cancellation can trigger local cleanup.
            guard case .valid = presence else {
                HubLogger.shared.error("Daemon handoff record state is uncertain; local execution will stop")
                uncertainHandoffs[run.sessionID] = (run, record)
                run.task?.cancel()
                continue
            }
            run.task?.cancel()
            // Release the slot before a fast daemon completion can be mistaken for a local run.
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
            if id != activeSessionId {
                if let index = sessions.firstIndex(where: { $0.id == id }), !protectsLocalState(id) {
                    unloadHistory(at: index)
                    authoritativeReloads.insert(id)
                }
                continue
            }
            guard let initial = session(id: id),
                  let page = try? await sessionService.getMessagePage(id: id),
                  let current = sessions.firstIndex(where: { $0.id == id }),
                  sessions[current].isMessagesLoaded, !protectsLocalState(id),
                  sessions[current].restorationToken == page.restorationToken,
                  sessions[current].messages == initial.messages else { continue }
            invalidateMessageLoad(id)
            applyMessagePage(page, at: current)
            authoritativeReloads.insert(id)
            liveTokenUsageBySession[id] = nil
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
            invalidateMessageLoad(summary.id)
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
