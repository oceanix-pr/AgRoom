import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    /// 跨会话定位消息（流式增量与结果写回均按 messageId，不依赖活跃会话）
    func locate(_ messageId: UUID) -> (sessionIndex: Int, messageIndex: Int)? {
        if let cached = messageLocations[messageId], sessions.indices.contains(cached.si),
           sessions[cached.si].id == cached.session, sessions[cached.si].messages.indices.contains(cached.mi),
           sessions[cached.si].messages[cached.mi].id == messageId { return (cached.si, cached.mi) }
        // A reload, reorder or page prepend invalidates indices. Rebuild lazily, once per change.
        messageLocations.removeAll(keepingCapacity: true)
        for (si, session) in sessions.enumerated() {
            for (mi, message) in session.messages.enumerated() { messageLocations[message.id] = (session.id, si, mi) }
        }
        return messageLocations[messageId].map { ($0.si, $0.mi) }
    }

    /// 消息是否属于当前活跃会话（确认/提问卡片按会话归属渲染：
    /// 其他会话的挂起卡不在当前会话冒出）
    func activeSessionContains(messageId: UUID) -> Bool {
        guard let id = activeSessionId,
              let loc = locate(messageId) else { return false }
        return sessions[loc.sessionIndex].id == id
    }

    func replaceAssistantWithError(id: UUID, error: Error) {
        replaceAssistantWithError(id: id, message: L.errorDescription(error), kind: ChatErrorKind.classify(error))
    }

    func replaceAssistantWithError(id: UUID, message: String, kind: ChatErrorKind? = nil) {
        guard let loc = locate(id) else { return }
        let old = sessions[loc.sessionIndex].messages[loc.messageIndex]
        // 保持消息身份，并保留已经流出的正文。这样失败状态能用原 assistantId 立即落盘，
        // 用户也可以复制或基于半成品继续，而不是只看到最后一个错误串。
        sessions[loc.sessionIndex].messages[loc.messageIndex] = old.appendingError(message, kind: kind)
    }

    /// 把消息当前显示状态（content/trace/thoughts/tokens）同步回当前激活版本，
    /// 维持「content 镜像 variations[active]」不变量（生成完成/取消/出错时调用）
    func syncActiveVariationSnapshot(messageId: UUID) {
        guard let loc = locate(messageId),
              var variations = sessions[loc.sessionIndex].messages[loc.messageIndex].variations,
              !variations.isEmpty else { return }
        let index = sessions[loc.sessionIndex].messages[loc.messageIndex].activeVariationIndex
        guard index >= 0, index < variations.count else { return }
        let message = sessions[loc.sessionIndex].messages[loc.messageIndex]
        variations[index].content = message.content
        variations[index].providerTurn = message.providerTurn
        variations[index].modelSnapshot = message.modelSnapshot
        variations[index].attachments = message.attachments
        variations[index].trace = message.trace
        variations[index].thoughts = message.thoughts
        variations[index].reasoningTokenUsage = message.reasoningTokenUsage
        variations[index].tokenCount = message.tokenCount
        variations[index].inputTokens = message.inputTokens
        variations[index].runStatus = sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus
        variations[index].contextReport = sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport
        variations[index].completion = message.completion
        variations[index].taskRun = message.taskRun
        variations[index].sourceTaskRunID = message.sourceTaskRunID
        variations[index].outputTokens = message.outputTokens
        sessions[loc.sessionIndex].messages[loc.messageIndex].variations = variations
    }

    /// Delay a save with the ownership generation captured before the task is queued.
    func schedulePersistSession(containing messageId: UUID) {
        guard let sessionID = locate(messageId).map({ sessions[$0.sessionIndex].id }) else { return }
        let generation = sessionWriteGenerations[sessionID, default: 0]
        Task { await persistSession(containing: messageId, expectedGeneration: generation) }
    }

    /// 持久化包含指定消息的会话；移交前排队的保存不得越过新的所有权世代。
    @discardableResult
    func persistSession(containing messageId: UUID, unlessHandedOff run: ChatRunContext? = nil,
                                expectedGeneration: UInt64? = nil) async -> Bool {
        guard run?.isHandingOff != true else { return false }
        guard let sessionId = locate(messageId).map({ sessions[$0.sessionIndex].id }) else { return false }
        guard !endingInterruptedSessionIds.contains(sessionId) else { return false }
        guard !metadataMutationSessionIds.contains(sessionId) else { return false }
        let generation = expectedGeneration ?? sessionWriteGenerations[sessionId, default: 0]
        guard generation == sessionWriteGenerations[sessionId, default: 0] else { return false }
        guard !handedOffSessionIds.contains(sessionId) else { return false }
        await permissionWriteTasks[sessionId]?.value
        guard run?.isHandingOff != true, !handedOffSessionIds.contains(sessionId),
              !endingInterruptedSessionIds.contains(sessionId),
              !metadataMutationSessionIds.contains(sessionId),
              generation == sessionWriteGenerations[sessionId, default: 0] else { return false }
        guard let loc = locate(messageId),
              sessions[loc.sessionIndex].isMessagesLoaded, let sessionService else { return false }
        if let run, !isCurrentRun(run) || run.hasFinalResponse { return true }
        savingCounts[sessionId, default: 0] += 1
        defer { finishSessionSave(for: sessionId) }
        if run == nil { sessions[loc.sessionIndex].updatedAt = Date() }
        do {
            if let run {
                let snapshot = run.streaming.snapshot(sessions[loc.sessionIndex].messages[loc.messageIndex])
                let version = SessionRestoreVersion(id: sessionId, token: sessions[loc.sessionIndex].restorationToken)
                let sequence = sessions[loc.sessionIndex].messageOffset + loc.messageIndex
                // A delayed progress write may enter SQLite after finalization.
                // The existing atomic update gate protects terminal state and
                // run/restore identity inside the same database transaction.
                try await sessionService.updateMessage(sessionId: sessionId, messageId: messageId,
                    expectedTaskRunID: run.id.value, isProgressUpdate: true, expectedRestorationVersion: version,
                    messageSequence: sequence) {
                    $0 = snapshot
                }
            } else {
                try await sessionService.save(
                    sessions[loc.sessionIndex],
                    changedMessageIndexFrom: pendingBranchSources[sessionId] == nil ? max(0, loc.messageIndex - 1) : nil,
                    branchSource: pendingBranchSources[sessionId]
                )
                pendingBranchSources[sessionId] = nil
            }
            // 写成功：清除该会话的「尚未保存」标记
            persistFailuresBySession[sessionId] = nil
            return true
        } catch SessionServiceError.saveBlockedByCorruption {
            // 损坏会话不得普通覆盖保存：转为引导修复，不按普通写失败处理
            persistFailuresBySession[sessionId] = nil
            errorMessage = L.string("chat.corruption.blocked")
            return false
        } catch {
            if let run, !isCurrentRun(run) || run.hasFinalResponse { return true }
            // 写失败：保留内存版本（不回滚界面），标记该会话「尚未保存」，可重试
            persistFailuresBySession[sessionId] = persistenceFailureReason(error)
            HubLogger.shared.error("Conversation save failed (\(persistenceFailureCode(error)))")
            return false
        }
    }

    /// Capture the menu's session before scheduling the write. No key or transcript is copied to global defaults.
    @discardableResult
    func chooseProvider(_ providerID: UUID, for expectedID: UUID?) -> Task<Void, Never>? {
        guard spaceScope.isCurrent, isLoaded, activeSessionId == expectedID, !isExecutionBlocked(expectedID),
              !startingFirstTask, chatModels.contains(where: { $0.id == providerID }), let sessionService else { return nil }
        if expectedID == nil {
            guard loadingAttachmentBatches[nil] == nil else { return nil }
            let draft = inputText
            newSession()
            claimUnassignedMemoryChoice()
            inputText = draft
            saveDraftForActive()
        }
        guard let id = activeSessionId, let session = session(id: id), session.isMessagesLoaded,
              pendingProviderIDs[id] == nil, runState.current(for: id)?.isHandingOff != true else { return nil }
        pendingProviderIDs[id] = providerID
        savingCounts[id, default: 0] += 1
        return Task {
            defer { pendingProviderIDs[id] = nil; finishSessionSave(for: id) }
            do {
                try await sessionService.setProviderID(providerID, for: session)
                guard let index = sessions.firstIndex(where: { $0.id == id }),
                      sessions[index].restorationToken == session.restorationToken else { return }
                sessions[index].providerID = providerID
            } catch { errorMessage = L.string("model.parameters.save_failed") }
        }
    }

    private func finishSessionSave(for id: UUID) {
        guard let count = savingCounts[id] else { return }
        if count > 1 {
            savingCounts[id] = count - 1
            return
        }
        savingCounts[id] = nil
        // sendQueue 的 didSet 会调度附件清理，普通保存无需触发。
        guard sendQueue.waitingForSave.contains(id) else { return }
        sendQueue.waitingForSave.remove(id)
        drainQueue(for: id)
    }

    /// 重试持久化活跃会话（上次写库失败后由界面触发）。
    /// 内存版本始终保留，重试成功即清除「尚未保存」标记
    func retryPersistActiveSession() async {
        guard let id = activeSessionId else { return }
        let generation = sessionWriteGenerations[id, default: 0]
        guard !handedOffSessionIds.contains(id), !isBackgroundRun(id),
              !endingInterruptedSessionIds.contains(id),
              !metadataMutationSessionIds.contains(id) else { return }
        await permissionWriteTasks[id]?.value
        guard generation == sessionWriteGenerations[id, default: 0],
              !handedOffSessionIds.contains(id), !isBackgroundRun(id),
              !endingInterruptedSessionIds.contains(id),
              !metadataMutationSessionIds.contains(id) else { return }
        guard let sessionService, let idx = sessions.firstIndex(where: { $0.id == id }),
              sessions[idx].isMessagesLoaded else { return }
        let terminalRun = runState.current(for: id).flatMap { $0.hasFinalResponse ? $0 : nil }
        savingCounts[id, default: 0] += 1
        defer {
            finishSessionSave(for: id)
            if persistFailuresBySession[id] == nil, sendQueue.immediate(for: id)?.waitingForRunID == nil {
                if sendQueue.immediate(for: id) != nil { drainQueue(for: id) }
            }
        }
        do {
            try await sessionService.save(sessions[idx], branchSource: pendingBranchSources[id])
            pendingBranchSources[id] = nil
            terminalRun?.terminalSaveSucceeded = true
            persistFailuresBySession[id] = nil
            if runState.current(for: id) == nil, let waiting = sendQueue.immediate(for: id)?.waitingForRunID {
                sendQueue.releaseImmediate(for: id, after: waiting)
            }
        } catch SessionServiceError.saveBlockedByCorruption {
            errorMessage = L.string("chat.corruption.blocked")
        } catch {
            persistFailuresBySession[id] = persistenceFailureReason(error)
            HubLogger.shared.error("Conversation save retry failed (\(persistenceFailureCode(error)))")
        }
    }

    /// Do not expose GRDB's SQL, arguments, or message payload in UI or logs.
    private func persistenceFailureCode(_ error: Error) -> String {
        let value = error as NSError
        return "\(value.domain):\(value.code)"
    }

    private func persistenceFailureReason(_ error: Error) -> String {
        if let session = error as? SessionServiceError {
            switch session {
            case .recordDecodingFailed: return L.string("chat.persist.reason.decode")
            case .messageEncodingFailed: return L.string("chat.persist.reason.encode")
            case .staleAfterRestore: return L.string("chat.restored.reload_required")
            case .saveBlockedByCorruption: return L.string("chat.corruption.blocked")
            }
        }
        if let history = error as? ProductTaskHistoryError {
            switch history {
            case .invalidRecord: return L.string("chat.persist.reason.task_invalid")
            case .identityConflict: return L.string("chat.persist.reason.task_conflict")
            }
        }
        return L.format("chat.persist.reason.code", persistenceFailureCode(error))
    }
}
