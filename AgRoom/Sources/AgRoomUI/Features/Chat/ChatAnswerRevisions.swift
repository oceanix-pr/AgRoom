import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Retry

    /// 重试指定回答：归档当前尝试为版本，原消息重新生成（错误消息同样可重试）。
    /// 版本记录（variations）跨重试保留，气泡上以 ‹ 1/2 › 切换查看历史尝试
    func retryAnswer(messageId: UUID) {
        withEditableHistory(messageID: messageId) { [self] idx, answerIdx, model in
            retryLoadedAnswer(sessionIndex: idx, answerIndex: answerIdx, model: model)
        }
    }

    private func retryLoadedAnswer(sessionIndex: Int, answerIndex: Int, model: ChatModelChoice?) {
        var idx = sessionIndex, answerIdx = answerIndex
        guard sessions[idx].messages[answerIdx].role == .assistant || sessions[idx].messages[answerIdx].role == .error,
              answerIdx > 0,
              sessions[idx].messages[answerIdx - 1].role == .user else { return }

        if answerIdx + 1 < sessions[idx].messages.count {
            guard let branch = createBranch(from: idx, pivotMessageIndex: answerIdx, providerID: model?.id) else { return }
            idx = branch.sessionIndex
            answerIdx = branch.messageIndex
        }

        if sessions[idx].messages[answerIdx].excludesRoundFromMemory {
            sessions[idx].messages[answerIdx - 1].memoryExcluded = true
        }
        let userMessage = sessions[idx].messages[answerIdx - 1]
        var answer = sessions[idx].messages[answerIdx]

        // 首次重试归档完整尝试；无正文的思考/取消轮次也有独立模型身份。
        if answer.variations == nil {
            answer.variations = [AnswerVariation(question: userMessage.content, message: answer)]
        }

        // 重试问句 = 当前显示版本的问句（编辑重发后旧版本问句可能与最新问句不同）
        let question: String
        if let variations = answer.variations,
           answer.activeVariationIndex >= 0, answer.activeVariationIndex < variations.count {
            question = variations[answer.activeVariationIndex].question
        } else {
            question = userMessage.content
        }

        // 追加新尝试占位（清空显示数据，流式写回），并清掉该回答之后的旧消息
        answer.content = ""
        answer.providerTurn = nil
        answer.attachments = nil
        answer.trace = nil
        answer.thoughts = nil
        answer.reasoningTokenUsage = nil
        answer.tokenCount = nil
        answer.inputTokens = nil
        answer.outputTokens = nil

        let assistantId = answer.id
        if answer.role == .error {
            // role 不可变，重建时仍沿用消息身份；历史任务继续归属于这条回答。
            var replacement = ChatMessage(id: assistantId, role: .assistant, content: "", timestamp: answer.timestamp)
            replacement.variations = answer.variations
            answer = replacement
        }
        // The new attempt must not briefly inherit the previous answer's model.
        answer.modelSnapshot = model.map { TurnModelSnapshot(provider: $0.provider) }
        if answer.variations != nil {
            var attempt = AnswerVariation(question: question, content: "")
            attempt.modelSnapshot = answer.modelSnapshot
            answer.variations?.append(attempt)
            answer.activeVariationIndex = (answer.variations?.count ?? 1) - 1
        }
        sessions[idx].messages[answerIdx] = answer
        sessions[idx].messages.removeSubrange((answerIdx + 1)...)

        let history = engineMessages(from: Array(sessions[idx].messages.prefix(answerIdx - 1)), mode: sessions[idx].mode)
        runEngineTurn(
            userEngineText: Self.engineText(for: userMessage, questionOverride: question),
            imagePrompt: question,
            history: history,
            assistantId: assistantId,
            attachmentSource: userMessage,
            consumesMemoryChoice: true, submittedModel: model
        )
    }

    /// 编辑问句后重发：更新问句文本，旧问答归档为版本，重新生成。
    /// 各版本保存各自的问句原文，切换版本时间句气泡同步显示对应原文
    func resendEdited(messageId: UUID, newText: String) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        withEditableHistory(messageID: messageId) { [self] index, userIndex, model in
            resendLoadedQuestion(sessionIndex: index, userIndex: userIndex, text: trimmed, model: model)
        }
    }

    private func resendLoadedQuestion(sessionIndex: Int, userIndex: Int, text trimmed: String, model: ChatModelChoice?) {
        var idx = sessionIndex, userIdx = userIndex
        guard sessions[idx].messages[userIdx].role == .user else { return }
        let hasOnlyOnePreservableAnswer = userIdx + 1 == sessions[idx].messages.count - 1
            && sessions[idx].messages[userIdx + 1].role != .user
        if userIdx + 1 < sessions[idx].messages.count, !hasOnlyOnePreservableAnswer {
            guard let branch = createBranch(from: idx, pivotMessageIndex: userIdx, includeAnswer: true, providerID: model?.id) else { return }
            idx = branch.sessionIndex
            userIdx = branch.messageIndex
        }

        if sessions[idx].messages.dropFirst(userIdx + 1).prefix(while: { $0.role != .user }).contains(where: \.excludesRoundFromMemory) {
            sessions[idx].messages[userIdx].memoryExcluded = true
        }
        let oldQuestion = sessions[idx].messages[userIdx].content
        turnIndex.invalidate()
        sessions[idx].messages[userIdx].content = trimmed
        let userMessage = sessions[idx].messages[userIdx]

        // 继承旧回答的版本记录；无正文的旧尝试也要保留模型及思考信息。
        var assistant = ChatMessage(role: .assistant, content: "")
        var variations: [AnswerVariation]?
        if userIdx + 1 < sessions[idx].messages.count,
           sessions[idx].messages[userIdx + 1].role != .user {
            let oldAnswer = sessions[idx].messages[userIdx + 1]
            // 保留当前会话/分支内的回答身份，新执行的 taskRun 由 runEngineTurn 分配。
            assistant = ChatMessage(id: oldAnswer.id, role: .assistant, content: "", timestamp: oldAnswer.timestamp)
            if let existing = oldAnswer.variations {
                variations = existing
            } else {
                variations = [AnswerVariation(question: oldQuestion, message: oldAnswer)]
            }
        }

        sessions[idx].messages.removeSubrange((userIdx + 1)...)
        assistant.modelSnapshot = model.map { TurnModelSnapshot(provider: $0.provider) }
        if variations != nil {
            // 新尝试占位（问句 = 编辑后的新文本），模型与本次提交一起归档。
            assistant.variations = variations
            var attempt = AnswerVariation(question: trimmed, content: "")
            attempt.modelSnapshot = assistant.modelSnapshot
            assistant.variations?.append(attempt)
            assistant.activeVariationIndex = (assistant.variations?.count ?? 1) - 1
        }
        sessions[idx].messages.append(assistant)

        let history = engineMessages(from: Array(sessions[idx].messages.prefix(userIdx)), mode: sessions[idx].mode)
        runEngineTurn(
            userEngineText: Self.engineText(for: userMessage),
            history: history,
            assistantId: assistant.id,
            attachmentSource: userMessage,
            consumesMemoryChoice: true, submittedModel: model
        )
    }

    // MARK: - Variation Switch

    /// 切换显示的回答版本：把目标版本数据镜像到消息显示字段（问句气泡随之切换原文）
    func switchVariation(messageId: UUID, to index: Int) {
        guard let sessionId = activeSessionId, canEditAnswers(in: sessionId) else { return }
        guard let loc = locate(messageId),
              let variations = sessions[loc.sessionIndex].messages[loc.messageIndex].variations,
              !variations.isEmpty,
              index >= 0, index < variations.count,
              index != sessions[loc.sessionIndex].messages[loc.messageIndex].activeVariationIndex else { return }

        let variation = variations[index]
        sessions[loc.sessionIndex].messages[loc.messageIndex].activeVariationIndex = index
        sessions[loc.sessionIndex].messages[loc.messageIndex].content = variation.content
        sessions[loc.sessionIndex].messages[loc.messageIndex].providerTurn = variation.providerTurn
        sessions[loc.sessionIndex].messages[loc.messageIndex].modelSnapshot = variation.modelSnapshot
        sessions[loc.sessionIndex].messages[loc.messageIndex].attachments = variation.attachments
        sessions[loc.sessionIndex].messages[loc.messageIndex].trace = variation.trace
        sessions[loc.sessionIndex].messages[loc.messageIndex].thoughts = variation.thoughts
        sessions[loc.sessionIndex].messages[loc.messageIndex].reasoningTokenUsage = variation.reasoningTokenUsage
        sessions[loc.sessionIndex].messages[loc.messageIndex].tokenCount = variation.tokenCount
        sessions[loc.sessionIndex].messages[loc.messageIndex].inputTokens = variation.inputTokens
        sessions[loc.sessionIndex].messages[loc.messageIndex].outputTokens = variation.outputTokens
        sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = variation.runStatus
        sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport = variation.contextReport
        sessions[loc.sessionIndex].messages[loc.messageIndex].completion = variation.completion
        sessions[loc.sessionIndex].messages[loc.messageIndex].taskRun = variation.taskRun
        sessions[loc.sessionIndex].messages[loc.messageIndex].sourceTaskRunID = variation.sourceTaskRunID
        for later in sessions[loc.sessionIndex].messages.indices where later > loc.messageIndex {
            sessions[loc.sessionIndex].messages[later].clearProviderHistory()
        }
        schedulePersistSession(containing: messageId)
    }

    // MARK: - Turn Runner

    private func withEditableHistory(messageID: UUID, edit: @escaping @MainActor (Int, Int, ChatModelChoice?) -> Void) {
        guard let id = activeSessionId, let original = session(id: id), canEditAnswers(in: id) else { return }
        let model = selectedChatModel(for: id)
        guard acceptsSubmittedModel(model) else { return }
        let generation = folderDraftSessionGeneration, spaceGeneration = spaceScope.selectionGeneration
        func apply() {
            guard activeSessionId == id, generation == folderDraftSessionGeneration, spaceScope.isCurrent && spaceScope.space == space,
                  spaceGeneration == spaceScope.selectionGeneration, let idx = activeIndex, sessions[idx].restorationToken == original.restorationToken,
                  sessions[idx].messageOffset == 0, canEditAnswers(in: id),
                  let position = sessions[idx].messages.firstIndex(where: { $0.id == messageID }) else { return }
            guard !isExecutionBlocked(id) else { errorMessage = L.string("chat.background.running"); return }
            edit(idx, position, model)
        }
        if original.messageOffset == 0 { apply(); return }
        loadingEditHistory.insert(id)
        Task {
            let loaded = await loadFullSession(id: id, expecting: .init(id: id, token: original.restorationToken))
            loadingEditHistory.remove(id)
            guard activeSessionId == id, generation == folderDraftSessionGeneration, spaceGeneration == spaceScope.selectionGeneration else { return }
            guard let loaded, loaded.restorationToken == original.restorationToken else {
                errorMessage = L.string("chat.load.failed.blocked"); return
            }
            guard loaded.messageLoadHealth == .healthy else { errorMessage = L.string("chat.corruption.blocked"); return }
            apply()
        }
    }

    private func createBranch(from sessionIndex: Int, pivotMessageIndex: Int, includeAnswer: Bool = false, providerID: UUID?) -> (sessionIndex: Int, messageIndex: Int)? {
        let source = sessions[sessionIndex]
        let next = pivotMessageIndex + 1
        let end = includeAnswer && next < source.messages.count && source.messages[next].role != .user ? next : pivotMessageIndex
        guard var branch = source.branch(through: end, titleSuffix: L.string("chat.session.branch_suffix")) else {
            errorMessage = L.string("chat.corruption.blocked"); return nil
        }
        if let providerID { branch.providerID = providerID }
        pendingBranchSources[branch.id] = SessionRestoreVersion(id: source.id, token: source.restorationToken)
        if nextMemoryExclusions.remove(source.id) != nil { nextMemoryExclusions.insert(branch.id) }
        sessions.insert(branch, at: 0)
        activeSessionId = branch.id
        return (0, pivotMessageIndex)
    }
}
