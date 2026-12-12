import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    func send(mode: SendMode = .afterCurrent) {
        if isComposingGoal { sendGoalFromComposer(); return }
        guard !isSendingGoalFromComposer else { return }
        if activeSkillGenerationOffer == nil, ArrangementDraft.requestsPreview(inputText),
           !Self.isExplicitSkillGenerationRequest(inputText) {
            // A pinned choice must not silently take precedence over a new explicit request.
            arrangementEditor = ArrangementPresentation(owner: activeSessionId, shortcutText: nil,
                review: .init(text: inputText, attachments: pendingAttachments, mode: mode))
            return
        }
        send(requireCompleteSources: false, mode: mode)
    }

    func send(requireCompleteSources: Bool, mode: SendMode = .afterCurrent, useComposerArrangement: Bool = true) {
        guard loadingAttachmentBatches[activeSessionId] == nil else { return }
        guard !goalIsCommittingReceipt else { return }
        guard !goalSavePending else { errorMessage = L.string("goal.save_pending"); return }
        guard !isSavingPermission(forSession: activeSessionId) else { return }
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAttachments = pendingAttachments
        let rawReferences = pendingReferences
        guard !text.isEmpty || !rawAttachments.isEmpty || !rawReferences.isEmpty else { return }

        // 会话正由守护进程后台执行：禁发（避免与后台写回互相踩踏），任务完成后自动解除
        if isExecutionBlocked(activeSessionId) {
            errorMessage = L.string("chat.background.running")
            return
        }

        // 已有本会话的技能生成询问时，等待用户在卡片上选择，避免重复覆盖待确认需求。
        guard activeSkillGenerationOffer == nil else { return }

        // 会话存在损坏消息：禁止发送，避免用缺内容的数组覆盖库内原行。
        // 引导用户先走修复流程（隔离坏行、压实可读行）再继续
        guard !isActiveSessionCorrupted else {
            errorMessage = L.string("chat.corruption.blocked")
            return
        }

        // 消息加载失败：历史未就绪，发送会让新消息落到不完整的内存态、且写库被跳过
        guard !isActiveSessionLoadFailed else {
            errorMessage = L.string("chat.load.failed.blocked")
            return
        }

        guard canAcceptSend(for: activeSessionId) else { return }

        let arrangement = composerArrangement
        let owner = activeSessionId
        // “我需要一个…技能”等明确意图先在对话区询问，不直接启动生成。
        // 原输入与附件保留在待确认状态中，避免运行中的输入框与停止按钮语义冲突。
        if Self.isExplicitSkillGenerationRequest(text) {
            if activeSessionId == nil { newSession(); claimUnassignedMemoryChoice() }
            if let sessionId = activeSessionId {
                skillGenerationOffers[sessionId] = PendingSkillGenerationOffer(
                    sessionId: sessionId,
                    request: text,
                    attachments: rawAttachments,
                    sendMode: mode, arrangement: arrangement
                )
                inputText = ""
                pendingAttachments = []
                drafts[sessionId] = nil
                persistDrafts()
            }
            return
        }

        if submitMessage(text: text, attachments: rawAttachments, references: rawReferences, sessionId: activeSessionId,
                         mode: mode, requireCompleteSources: requireCompleteSources,
                         executionSpec: useComposerArrangement ? arrangement?.spec : nil) {
            if let id = activeSessionId, let preparation = attachmentPreparations[id] {
                let originalText = inputText
                Task { [weak self] in
                    guard await preparation.value, let self else { return }
                    consumeArrangement(arrangement, for: owner)
                    if activeSessionId == id, inputText == originalText, pendingAttachments == rawAttachments, pendingReferences == rawReferences {
                        inputText = ""; pendingAttachments = []; pendingReferences = []; saveDraftForActive()
                    } else if activeSessionId != id, drafts[id] == originalText, draftAttachments[id] == rawAttachments, draftReferences[id] == rawReferences {
                        drafts[id] = nil; draftAttachments[id] = nil; draftReferences[id] = nil; persistDrafts()
                    }
                }
            } else {
                consumeArrangement(arrangement, for: owner)
                inputText = ""; pendingAttachments = []; pendingReferences = []; saveDraftForActive()
            }
        }
    }

    /// 确认/提问挂起及终态保存仍占用当前轮；不能只按是否流式输出判断空闲。
    var hasUnfinishedTurnHere: Bool {
        guard let id = activeSessionId else { return false }
        return runState.current(for: id) != nil || preparingGoalSessions.contains(id)
            || pendingConfirmations[id] != nil || pendingQuestions[id] != nil
    }

    func canAcceptSend(for id: UUID?, checkOwnership: Bool = true) -> Bool {
        // 界面只读缓存；真正的发送入口仍同步复核磁盘上的执行所有权。
        guard !(checkOwnership ? isExecutionBlocked(id) : isBackgroundRun(id)),
              id.map({ metadataMutationSessionIds.contains($0) }) != true,
              !isSavingPermission(forSession: id) else { return false }
        guard let id else { return true }
        guard attachmentPreparations[id] == nil, !stoppingSessionIds.contains(id), !endingInterruptedSessionIds.contains(id),
              pendingGoalReceipts[id] == nil, !committingGoalReceiptSessions.contains(id),
              persistFailuresBySession[id] == nil, !loadingMessageSessionIds.contains(id), !loadingEditHistory.contains(id),
              sourceLoadingSessionID != id, !failedMessageLoadSessionIds.contains(id),
              let session = sessions.first(where: { $0.id == id }), session.isMessagesLoaded,
              session.messageLoadHealth == .healthy else { return false }
        // 重启恢复的卡片没有可撤销的执行宿主，须先沿原入口核对并结束等待。
        return runState.current(for: id) != nil
            || (session.pendingConfirmation == nil && session.pendingQuestion == nil
                && pendingConfirmations[id] == nil && pendingQuestions[id] == nil)
    }

    var canSendImmediately: Bool {
        loadingAttachmentBatches[activeSessionId] == nil && !isComposingGoal && !isSendingGoalFromComposer && activeSkillGenerationOffer == nil
            && canAcceptSend(for: activeSessionId, checkOwnership: false)
            && activeSessionId.map { sendQueue.immediate(for: $0) == nil } != false
    }

    var canStopCurrentTurn: Bool {
        guard let id = activeSessionId, let run = runState.current(for: id) else { return false }
        return !run.hasFinalResponse && !run.isFinishing && !stoppingSessionIds.contains(id)
    }

    var canSendAfterCurrent: Bool {
        loadingAttachmentBatches[activeSessionId] == nil && !isSendingGoalFromComposer && activeSkillGenerationOffer == nil
            && canAcceptSend(for: activeSessionId, checkOwnership: false) && !isQueueFull
    }

    var canResumeSendQueue: Bool {
        guard let id = activeSessionId else { return false }
        return canAcceptSend(for: id, checkOwnership: false) && runState.current(for: id) == nil && !preparingGoalSessions.contains(id)
    }

    func canEditAnswers(in id: UUID) -> Bool {
        canAcceptSend(for: id, checkOwnership: false) && runState.current(for: id) == nil
            && !preparingGoalSessions.contains(id) && sendQueue.immediate(for: id) == nil
    }

    func pauseGoalForUserTurn(in id: UUID) {
        if preparingGoalSessions.contains(id) || runState.current(for: id)?.goalID != nil
            || goalsBySession[id]?.status.isTerminal == false {
            requestedGoalStops[id] = .userPaused
            runState.current(for: id)?.goalRequestedStop = .userPaused
        }
    }

    /// A custom engine factory supplies its own provider; the standard engine always requires an explicit choice.
    func acceptsSubmittedModel(_ model: ChatModelChoice?) -> Bool {
        guard model != nil || makeEngine != nil else {
            errorMessage = L.string(chatModels.isEmpty ? "error.actionable.provider_missing" : "model.parameters.provider_changed")
            return false
        }
        return true
    }

    /// 所有用户发送方式复用附件、记忆选择与工具权限入口；只有派发时机不同。
    @discardableResult
    func submitMessage(text: String, attachments: [URL], references: [ChatMessageReference] = [], engineInstruction: String? = nil,
                       sessionId: UUID?, mode: SendMode, requireCompleteSources: Bool = false,
                       executionSpec: TurnExecutionSpec? = nil) -> Bool {
        guard !isSendingGoalFromComposer, canAcceptSend(for: sessionId) else { return false }
        let model = selectedChatModel(for: sessionId ?? activeSessionId)
        guard acceptsSubmittedModel(model) else { return false }
        if let id = sessionId {
            let run = runState.current(for: id)
            if mode == .immediate {
                let message = QueuedMessage(text: text, attachments: attachments, references: references, engineInstruction: engineInstruction,
                    memoryExcluded: memoryExclusion(for: id), requireCompleteSources: requireCompleteSources, submittedModel: model, executionSpec: executionSpec)
                guard sendQueue.requestImmediate(message, for: id, after: run?.id) else { return false }
                consumeMemoryExclusion(for: id)
                pauseGoalForUserTurn(in: id)
                if let run { requestStop(run: run) } else { drainQueue(for: id) }
                return true
            }
            if run != nil || preparingGoalSessions.contains(id) || sendQueue.hasPending(for: id) {
                guard enqueue(text: text, attachments: attachments, references: references, engineInstruction: engineInstruction,
                              for: id, requireCompleteSources: requireCompleteSources, submittedModel: model, executionSpec: executionSpec) else { return false }
                pauseGoalForUserTurn(in: id)
                drainQueue(for: id)
                return true
            }
        }
        return performSend(text: text, rawAttachments: attachments, references: references, engineInstruction: engineInstruction,
                           sessionId: sessionId, submittedModel: model, executionSpec: executionSpec, requireCompleteSources: requireCompleteSources)
    }

    /// 窄意图检测：必须同时出现“技能/skill”与明确的需求或创建措辞。
    /// 对“不需要/不要技能”等否定语句先行排除，避免普通讨论误触发。
    static func isExplicitSkillGenerationRequest(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let compact = lowered.components(separatedBy: .whitespacesAndNewlines).joined(separator: " ")
        let containsSkill = compact.contains("技能") || compact.contains("skill")
        guard containsSkill else { return false }

        let negativeMarkers = [
            "不需要一个", "不需要一個", "不需要技能", "不要技能", "不想要技能",
            "don't need a skill", "do not need a skill", "don't want a skill", "do not want a skill"
        ]
        guard !negativeMarkers.contains(where: compact.contains) else { return false }

        let explicitMarkers = [
            "我需要一个", "我需要一個", "需要一个", "需要一個",
            "我想要一个", "我想要一個", "想要一个", "想要一個",
            "给我一个", "給我一個", "来一个", "來一個",
            "创建技能", "建立技能", "新建技能", "新增技能", "生成技能", "產生技能",
            "创建一个", "建立一個", "新建一个", "新增一個", "生成一个", "產生一個",
            "帮我创建", "幫我建立", "帮我生成", "幫我產生", "帮我做个", "幫我做個",
            "做一个", "做一個", "做个", "做個", "写一个", "寫一個",
            "保存成技能", "儲存成技能", "总结成技能", "總結成技能", "沉淀成技能", "沉澱成技能",
            "i need a", "i need an", "i want a", "i want an",
            "create a", "create an", "generate a", "generate an", "build a", "build an", "make a", "make an",
            "create skill", "generate skill", "build skill", "make skill",
            "turn this into a skill", "save this as a skill", "distill this into a skill"
        ]
        return explicitMarkers.contains(where: compact.contains)
    }

    /// 用户在对话卡片中确认生成：显示仍保留原请求，只给模型追加已确认标记。
    func confirmSkillGeneration() {
        guard let offer = activeSkillGenerationOffer else { return }
        skillGenerationOffers[offer.sessionId] = nil
        guard submitMessage(text: offer.request, attachments: offer.attachments,
                            engineInstruction: Self.confirmedSkillGenerationInstruction,
                            sessionId: offer.sessionId, mode: offer.sendMode, executionSpec: offer.arrangement?.spec) else {
            skillGenerationOffers[offer.sessionId] = offer
            return
        }
        if let preparation = attachmentPreparations[offer.sessionId] {
            Task { [weak self] in
                let accepted = await preparation.value
                guard let self, spaceScope.isCurrent, session(id: offer.sessionId) != nil else { return }
                if accepted { consumeArrangement(offer.arrangement, for: offer.sessionId) }
                else if skillGenerationOffers[offer.sessionId] == nil { skillGenerationOffers[offer.sessionId] = offer }
            }
        } else { consumeArrangement(offer.arrangement, for: offer.sessionId) }
        inputText = ""
        pendingAttachments = []
        drafts[offer.sessionId] = nil
        persistDrafts()

    }

    /// 用户拒绝本次生成：关闭卡片并清掉已处理的请求。
    func dismissSkillGeneration() {
        guard let offer = activeSkillGenerationOffer else { return }
        consumeArrangement(offer.arrangement, for: offer.sessionId)
        skillGenerationOffers[offer.sessionId] = nil
        inputText = ""
        pendingAttachments = []
        drafts[offer.sessionId] = nil
        persistDrafts()
    }

    /// 发送执行体（新发送 / 队列出队共用）：附件落地、构造消息、发起引擎轮。
    /// 显式接收目标会话 id：续发不得在异步收尾时重新读「当前活跃会话」。
    /// 返回是否真的发起了一轮——调用方据此决定队列预留是提交还是回退
    @discardableResult
    func performSend(
        text: String,
        rawAttachments: [URL],
        references: [ChatMessageReference] = [],
        engineInstruction: String? = nil,
        sessionId: UUID?,
        submittedModel: ChatModelChoice?, executionSpec: TurnExecutionSpec? = nil,
        requireCompleteSources: Bool = false,
        memoryExcluded overrideMemoryExclusion: Bool? = nil
    ) -> Bool {
        guard !isExecutionBlocked(sessionId ?? activeSessionId) else {
            errorMessage = L.string("chat.background.running")
            return false
        }
        guard canAcceptSend(for: sessionId ?? activeSessionId),
              (sessionId ?? activeSessionId).flatMap({ runState.current(for: $0) }) == nil else { return false }
        let exclusionOwner = sessionId ?? activeSessionId
        let memoryExcluded = overrideMemoryExclusion ?? memoryExclusion(for: exclusionOwner)
        // 目标会话：显式指定优先；用户直接发送未指定时取活跃会话，仍无则新建
        let targetId: UUID
        if let sessionId {
            targetId = sessionId
        } else if let active = activeSessionId {
            targetId = active
        } else {
            newSession(providerID: submittedModel?.id)
            guard let created = activeSessionId else { return false }
            targetId = created
        }
        if rawAttachments.isEmpty {
            return commitPreparedSend(text: text, imported: [], references: references, engineInstruction: engineInstruction, targetId: targetId, submittedModel: submittedModel, executionSpec: executionSpec,
                exclusionOwner: exclusionOwner, memoryExcluded: memoryExcluded, consumeExclusion: overrideMemoryExclusion == nil)
        }
        let generation = sessionWriteGenerations[targetId, default: 0]
        let restoration = session(id: targetId)?.restorationToken
        let firstTaskTicket = preparingFirstTaskSessionID == targetId || requireCompleteSources ? firstTaskPreparationID : nil
        importingURLs[targetId] = rawAttachments
        attachmentPreparations[targetId] = Task {
            let result = await importAttachments(rawAttachments)
            importingURLs[targetId] = nil
            attachmentPreparations[targetId] = nil
            guard !Task.isCancelled, spaceScope.isCurrent,
                  sessionWriteGenerations[targetId, default: 0] == generation, session(id: targetId)?.restorationToken == restoration,
                  canAcceptSend(for: targetId), runState.current(for: targetId) == nil else { return false }
            if !result.failures.isEmpty {
                errorMessage = Self.attachmentImportError(result.failures)
                return false
            }
            let imported = result.attachments
            guard imported.count == rawAttachments.count else { return false }
            if requireCompleteSources {
                if startingFirstTask {
                    guard firstTaskTicket == firstTaskPreparationID, activeSessionId == targetId,
                          inputText.trimmingCharacters(in: .whitespacesAndNewlines) == text,
                          pendingAttachments == rawAttachments else { return false }
                }
            }
            return commitPreparedSend(text: text, imported: imported, references: references, engineInstruction: engineInstruction, targetId: targetId, submittedModel: submittedModel, executionSpec: executionSpec,
                exclusionOwner: exclusionOwner, memoryExcluded: memoryExcluded, consumeExclusion: overrideMemoryExclusion == nil)
        }
        return true
    }

    private func commitPreparedSend(text: String, imported: [ChatAttachment], references: [ChatMessageReference], engineInstruction: String?, targetId: UUID,
                                    submittedModel: ChatModelChoice?, executionSpec: TurnExecutionSpec?,
                                    exclusionOwner: UUID?, memoryExcluded: Bool, consumeExclusion: Bool) -> Bool {
        for attachment in imported where attachment.importWarning == true {
            managedPastes.remove(URL(fileURLWithPath: attachment.path))
        }
        guard let idx = sessions.firstIndex(where: { $0.id == targetId }),
              sessions[idx].isMessagesLoaded else { return false }
        // A blank draft can predate the first available configuration. Bind its first send,
        // without changing an established session or a selection made during attachment import.
        if sessions[idx].messages.isEmpty, sessions[idx].messageOffset == 0,
           sessions[idx].providerID == nil, pendingProviderIDs[targetId] == nil {
            sessions[idx].providerID = submittedModel?.id
        }
        if imported.isEmpty { drafts[targetId] = nil }
        if consumeExclusion { consumeMemoryExclusion(for: exclusionOwner) }

        let userMessage = ChatMessage(
            role: .user,
            content: text,
            attachments: imported.isEmpty ? nil : imported,
            memoryExcluded: memoryExcluded ? true : nil,
            executionSpec: executionSpec,
            references: references.isEmpty ? nil : references
        )
        sessions[idx].dataPolicy = sessions[idx].dataPolicy.restricted(by: TaskConstraintExtractor.detect(in: text))
        sessions[idx].messages.append(userMessage)
        var assistant = ChatMessage(role: .assistant, content: "")
        assistant.modelSnapshot = submittedModel.map { TurnModelSnapshot(provider: $0.provider) }
        sessions[idx].messages.append(assistant)

        let history = engineMessages(from: Array(sessions[idx].messages.dropLast(2)), mode: sessions[idx].mode)
        let baseEngineText = Self.engineText(for: userMessage)
        let userEngineText = engineInstruction.map { baseEngineText + "\n\n" + $0 } ?? baseEngineText
        runEngineTurn(
            userEngineText: userEngineText,
            history: history,
            assistantId: assistant.id,
            attachmentSource: userMessage, submittedModel: submittedModel
        )
        return true
    }
}
