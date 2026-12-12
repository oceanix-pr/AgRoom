import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    /// 未完成的展示文本：本地化阻塞原因拼在模型正文之后（正文为空时只显示原因）。
    /// 直接展示原因，避免用户对着「已结束」的界面继续空等。
    static func incompleteText(text: String, completion: TaskCompletionAssessment) -> String {
        let reason = localizedCompletionReason(completion)
        if text.isEmpty || text == "(empty response)" || completion.code == .requestedSourceMissing { return reason }
        return text + "\n\n⚠️ " + reason
    }

    /// 完成评估 → 三语本地化文案（Key 定义在 Localizable.strings）
    static func localizedCompletionReason(_ completion: TaskCompletionAssessment) -> String {
        let skill = completion.skill ?? "-"
        let path = completion.path ?? "-"
        switch completion.code {
        case .skillScriptFailed:
            return L.format("product.completion.skillScriptFailed", skill, path)
        case .skillArtifactMissing:
            return L.format("product.completion.skillArtifactMissing", skill, path)
        case .skillArtifactInvalid:
            return L.format("product.completion.skillArtifactInvalid", skill, path, completion.detail ?? "-")
        case .codeUnverified:
            return L.string("coding.completion.unverified")
        case .codeRevisionChanged:
            return L.string("coding.completion.changed")
        case .codeVerificationFailed:
            return L.string("coding.completion.failed")
        case .codeChecksPassed:
            return L.string("coding.completion.passed")
        case .arrangedTeamFailed:
            return L.string("product.completion.team_failed")
        case .operationNeedsReview:
            return L.string("product.completion.review")
        case .requestedSourceMissing:
            return L.string("product.completion.source_missing")
        case .sourceActionIncomplete:
            return L.string("product.completion.source_action")
        case .mailDeliveryUncertain:
            return L.string("product.completion.mail_uncertain")
        case .mailDeliveredCheckCopy:
            return L.string("product.completion.mail_check_sent")
        case .mailDraftNotSaved:
            return L.string("product.completion.mail_no_draft")
        case .mailSelectionAmbiguous:
            return L.string("product.completion.mail_selection")
        case .none:
            return L.string("product.completion.unknown")
        }
    }

    /// 引擎执行结果写回消息（文本/轨迹/token 用量），或挂起等待用户确认。
    /// 按运行上下文定位目标消息（而非活跃会话下标），运行中切换会话也不会写错位置。
    /// 挂起态只按运行归属会话设置，旧运行的挂起不闯入新运行，也不干扰其他会话
    func handleOutcome(_ outcome: DispatcherOutcome, run: ChatRunContext) async throws {
        // A daemon record now owns this run. A late local model reply must not
        // write the same answer or suspension state back into the session.
        guard !run.isHandingOff else {
            finishRun(run: run)
            return
        }
        guard isCurrentRun(run) else { return }
        try Task.checkCancellation()
        let messageId = run.messageID
        // 本轮末次用量快照：写成消息前先取，避免引擎释放后累计显示短暂回落到落库值
        refreshLiveTokenUsage(run: run)
        refreshReasoningUsage(run: run)
        refreshContextReport(run: run)
        commitStreaming(run)
        switch outcome {
        case .finished(let text, let thoughts, let trace, let tokens, let inputTokens, let outputTokens, let completion):
            let images = run.engine?.generatedImages ?? []
            var generatedAttachments: [ChatAttachment] = []
            if !images.isEmpty {
                guard isCurrentRun(run) else { finishRun(run: run); return }
                let save = saveGeneratedImages
                let owner = run.space
                generatedAttachments = try await Task.detached(priority: .userInitiated) {
                    try save(images, owner)
                }.value
                guard isCurrentRun(run) else { return }
                try Task.checkCancellation()
            }
            run.hasFinalResponse = true
            run.isStreaming = false
            flushStreamDelta(run: run)
            flushReasoningDelta(run: run)
            if let loc = locate(messageId) {
                // 引擎正常结束 ≠ 任务完成：未完成时按未完成收尾，并直接把阻塞原因写进正文，
                // 避免用户看到「只说准备做、界面却已结束」
                let incomplete = completion.isIncomplete
                let replyText = generatedAttachments.isEmpty ? text : L.string("chat.image.generated")
                let displayText = incomplete
                    ? Self.incompleteText(text: text, completion: completion)
                    : replyText
                sessions[loc.sessionIndex].messages[loc.messageIndex].content = displayText
                sessions[loc.sessionIndex].messages[loc.messageIndex].providerTurn = incomplete ? nil : run.engine?.completedProviderTurn?.bound(to: displayText)
                if !generatedAttachments.isEmpty {
                    sessions[loc.sessionIndex].messages[loc.messageIndex].attachments = generatedAttachments
                }
                sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = incomplete ? .incomplete : .succeeded
                sessions[loc.sessionIndex].messages[loc.messageIndex].completion =
                    completion.status == .unassessed ? nil : completion
                // 引擎保留完整推理与叙述；终态覆盖流式预览，避免再次追加同一段。
                let transcript = thoughts.joined(separator: "\n\n")
                sessions[loc.sessionIndex].messages[loc.messageIndex].thoughts = transcript.isEmpty ? nil : transcript
                sessions[loc.sessionIndex].messages[loc.messageIndex].trace = trace.isEmpty ? nil : trace
                sessions[loc.sessionIndex].messages[loc.messageIndex].tokenCount = tokens
                sessions[loc.sessionIndex].messages[loc.messageIndex].inputTokens = inputTokens
                sessions[loc.sessionIndex].messages[loc.messageIndex].outputTokens = outputTokens
                syncActiveVariationSnapshot(messageId: messageId)
            }
            if run.goalExecution != nil {
                let saved = await persistSession(containing: messageId)
                let updated = await finishGoalRun(run, completion: completion, sessionSaved: saved)
                completeRun(run, saved: saved, resumeQueue: updated?.status != .running)
                if saved, runState.current(for: run.sessionID) == nil,
                   let updated, updated.status == .running {
                    await startGoalSegment(updated)
                }
                return
            }
            run.engine = nil
            let saved = await persistSession(containing: messageId)
            completeRun(run, saved: saved, resumeQueue: true)
            // 同一会话完成 10 轮问答 → 询问是否总结成技能（每会话只问一次）
            maybePromptSkillDistill(messageId: messageId)
            // 先续发本会话队头（绑定本轮归属会话，界面切到别处也照常发送）；
            // 后处理（标题 / 记忆提炼）的网络请求不得拖延下一条发送
            // 首轮完成 → 后台生成会话标题（失败静默回退截断标题）
            Task { [weak self] in await self?.autoTitleIfNeeded(containing: messageId) }
            // 每跨过若干轮 → 后台自动提炼长期记忆（失败记录脱敏日志）
            if saved && !completion.isIncomplete {
                Task { [weak self] in await self?.autoDistillMemoriesIfNeeded(containing: messageId) }
            }

        case .needsConfirmation(let toolName, let argumentsDisplay, let changePreview, let requirement):
            // 旧运行（已被停止/被新发送替换）的挂起不进入界面，避免拦下新运行
            guard isCurrentRun(run) else {
                run.engine = nil
                return
            }
            // 停在此处等待用户确认（UI 展示完整参数 + 写操作变更预览的确认卡片）；
            // 展示快照随会话持久化；重启后仅供核对，原审批句柄不再有效。
            // 卡片按会话归属：只在挂起会话内显示与操作
            if let loc = locate(messageId) {
                sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = .waitingForConfirmation
                let savedTrace = run.engine?.traceEntries ?? run.trace
                if !savedTrace.isEmpty { sessions[loc.sessionIndex].messages[loc.messageIndex].trace = savedTrace }
                syncActiveVariationSnapshot(messageId: messageId)
            }
            pendingConfirmations[run.sessionID] = PendingConfirmation(
                messageId: messageId,
                toolName: toolName,
                argumentsDisplay: argumentsDisplay,
                changePreview: changePreview,
                requirement: requirement,
                approvalID: run.engine?.pendingApprovalID
            )
            if let loc = locate(messageId) {
                sessions[loc.sessionIndex].pendingConfirmation = PendingConfirmationSnapshot(
                    messageId: messageId,
                    toolName: toolName,
                    argumentsDisplay: argumentsDisplay,
                    changePreview: changePreview,
                    requirement: requirement
                )
                run.suspensionPersisted = await persistSession(containing: messageId)
            }
            await updateGoalWaiting(run, forInput: false)
            try Task.checkCancellation()
            guard isCurrentRun(run) else { return }
            suspendRun(run: run)
            if run.autoReviewEnabled {
                startAutoReview(run: run)
            } else {
                if let request = run.engine?.pendingAutoReviewRequest() {
                    let reason = AutoReviewService.manualReason(for: request)
                    setPendingReviewReason(reason, sessionId: run.sessionID)
                    recordAutoReview(request: request, decision: .manual(reason: reason))
                } else {
                    setPendingReviewReason(requirement.autoReviewReason ?? "internal_confirmation", sessionId: run.sessionID)
                }
            }

        case .waitingForInput(let form):
            guard isCurrentRun(run) else {
                run.engine = nil
                return
            }
            // 停在此处等待用户作答（UI 渲染结构化表单卡片）；
            // 展示快照随会话持久化；重启后仅供核对，不能将旧答案变成新运行。
            if let loc = locate(messageId) {
                sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = .waitingForInput
                let savedTrace = run.engine?.traceEntries ?? run.trace
                if !savedTrace.isEmpty { sessions[loc.sessionIndex].messages[loc.messageIndex].trace = savedTrace }
                syncActiveVariationSnapshot(messageId: messageId)
            }
            pendingQuestions[run.sessionID] = PendingQuestion(messageId: messageId, form: form)
            if let loc = locate(messageId) {
                sessions[loc.sessionIndex].pendingQuestion = PendingQuestionSnapshot(
                    messageId: messageId,
                    form: form
                )
                run.suspensionPersisted = await persistSession(containing: messageId)
            }
            await updateGoalWaiting(run, forInput: true)
            try Task.checkCancellation()
            guard isCurrentRun(run) else { return }
            suspendRun(run: run)
        }
    }
}
