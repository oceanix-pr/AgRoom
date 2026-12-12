import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

private struct MissingVisualInput: LocalizedError {
    let errorDescription: String?
    @MainActor init(name: String) {
        errorDescription = L.format("product.context.image.omitted", name)
    }
}

extension ChatViewModel {

    /// 一轮引擎执行的公共流程（新发送 / 重试 / 编辑重发共用）。
    /// 本轮建立独立运行上下文并分配 runID：所有回调携带该身份，
    /// 旧运行的迟到回调被丢弃，收尾只清自己的上下文
    func runEngineTurn(userEngineText: String, imagePrompt: String? = nil, history: [EngineMessage], assistantId: UUID, attachmentSource: ChatMessage? = nil,
                               consumesMemoryChoice: Bool = false, goal: ExecutionGoal? = nil, submittedModel: ChatModelChoice?) {
        // 运行归属会话（按消息定位，切会话后仍准确）：停止按钮只在该会话出现
        let sessionID = locate(assistantId).flatMap { sessions[$0.sessionIndex].id }
            ?? activeSessionId
            ?? UUID()
        guard goal == nil ? !isExecutionBlocked(sessionID) : !isBackgroundRun(sessionID) else {
            errorMessage = L.string("chat.background.running")
            return
        }
        guard pendingGoalReceipts[sessionID] == nil else { errorMessage = L.string("goal.save_pending"); return }
        let memoryExcluded = goal?.scope?.resourceContext.excludesMemory == true || attachmentSource?.memoryExcluded == true || (consumesMemoryChoice && memoryExclusion(for: sessionID))
        if consumesMemoryChoice { consumeMemoryExclusion(for: sessionID) }
        if memoryExcluded, let sourceID = attachmentSource?.id, let source = locate(sourceID) {
            sessions[source.sessionIndex].messages[source.messageIndex].memoryExcluded = true
        }
        let run = ChatRunContext(
            space: space,
            sessionID: sessionID,
            messageID: assistantId,
            autoReviewEnabled: goal?.scope?.autoReviewEnabled ?? autoReviewEnabled(forSession: sessionID),
            permissionMode: goal?.scope?.permissionMode ?? permissionMode(forMessageId: assistantId),
            workspacePath: workspacePath(forMessageId: assistantId),
            memoryExcluded: memoryExcluded
        )
        if let goal {
            run.goalID = goal.id; run.goalStartingRevision = goal.revision
            run.goalProgress = GoalProgressState()
        }
        if let loc = locate(assistantId) {
            var report = RequestContextReport()
            report.executionSpec = attachmentSource?.executionSpec
            let candidates = sessions[loc.sessionIndex].messages.prefix(loc.messageIndex).dropLast().filter { $0.role == .user || $0.role == .assistant }
            let included = Array(candidates.suffix(history.count))
            report.includedHistory = included.map(\.id)
            report.omittedHistory = candidates.filter { !report.includedHistory.contains($0.id) }.map(\.id)
            report.truncatedHistory = zip(included, history).compactMap { message, candidate in
                (message.role == .user ? Self.engineText(for: message, historical: true) : message.content).count > candidate.text.count ? message.id : nil
            }
            report.attachments = (attachmentSource?.attachments ?? []).map(\.name)
            report.attachmentWarnings = (attachmentSource?.attachments ?? []).filter { $0.importWarning == true }.map(\.name)
            // All sends, queued sends, retries and edited resubmissions share this entry point.
            sessions[loc.sessionIndex].messages[loc.messageIndex].modelSnapshot = submittedModel.map {
                TurnModelSnapshot(provider: $0.provider)
            }
            sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport = report
            sessions[loc.sessionIndex].messages[loc.messageIndex].memoryExcluded = memoryExcluded ? true : nil
            sessions[loc.sessionIndex].messages[loc.messageIndex].runStatus = .running
            sessions[loc.sessionIndex].messages[loc.messageIndex].taskRun = ProductTaskIdentity(id: run.id.value)
            sessions[loc.sessionIndex].messages[loc.messageIndex].sourceTaskRunID = nil
            syncActiveVariationSnapshot(messageId: assistantId)
        }
        if !foregroundChatVisible || activeSessionId != sessionID || !spaceScope.isCurrent { run.endInteractions() }
        beginRun(run)
        // 右侧轨迹：本轮从空开始，逐步追加工具执行步骤。
        // 只清内容并切到轨迹页签，不动显示形态：新一轮开始不改变聊天区宽度。
        // 按会话归属：后台会话开始新轮不清空当前正在查看会话的面板内容
        tracePanelBySession[sessionID] = TracePanelContent(messageID: assistantId, trace: [])
        if sessionID == activeSessionId, rightPanelMode == .closed { rightTab = .trace }
        let runID = run.id
        run.task = Task { [weak self] in
            guard let self else { return }
            do {
                // 先保存用户输入与占位消息。应用在请求尚未返回时退出，也能恢复本轮及自动创建的历史分支。
                guard await self.persistSession(containing: assistantId) else {
                    self.replaceAssistantWithError(id: assistantId, message: L.string("chat.persist.failed.before_run"))
                    self.syncActiveVariationSnapshot(messageId: assistantId)
                    await self.finishGoalRun(run, reason: run.goalRequestedStop ?? .persistenceFailed, sessionSaved: false)
                    self.completeRun(run, saved: false, resumeQueue: false)
                    return
                }
                var executionText = userEngineText
                if goal == nil, let coordinator = self.goalCoordinator,
                   let existing = try await coordinator.store.latest(sessionID: run.sessionID), !existing.status.isTerminal {
                    self.goalsBySession[run.sessionID] = try await coordinator.invalidateForUserTurn(existing)
                }
                if let goal, let coordinator = self.goalCoordinator {
                    let snapshot = try await coordinator.prepare(goal, runID: run.id.value)
                    run.goalExecution = snapshot
                    self.goalsBySession[run.sessionID] = snapshot.goal
                    executionText = snapshot.prompt
                    if let stop = self.requestedGoalStops[run.sessionID] {
                        run.goalRequestedStop = stop
                        throw CancellationError()
                    }
                }
                try Task.checkCancellation()
                // 附件为用户显式提供的单个文件；只复制这些文件，不扩大本轮文件夹授权。
                let attachments = attachmentSource?.attachments ?? []
                if let failed = attachments.first(where: { $0.importWarning == true && [.image, .video].contains($0.mediaKind) }) {
                    // Old messages can point to a failed import. Never reopen their original host path on retry.
                    throw MissingVisualInput(name: failed.name)
                }
                let historyIDs = Set(history.compactMap(\.chatMessageID))
                let previous = self.sessions.first(where: { $0.id == run.sessionID })?.messages
                    .filter { $0.role == .user && historyIDs.contains($0.id) }.map { $0.attachments ?? [] } ?? []
                // Regeneration uses the displayed revision's question. Generated attachment
                // lists, goal checkpoints and earlier prompts are never selection signals.
                let request = imagePrompt ?? attachmentSource?.content ?? userEngineText
                let workspacePath = run.workspacePath
                let store = self.attachmentStore, id = run.id.value
                let preparation = Task.detached(priority: .userInitiated) {
                    let scope = FileAreaService.standard.scoped(to: [URL(fileURLWithPath: workspacePath)])
                    let selection = ConversationTurnAttachments(request: request, current: attachments, previous: previous)
                    let files = selection.files.map { URL(fileURLWithPath: $0.path) }
                    let paths = try store.stage(files, runID: id, workspace: scope)
                    do {
                        let media = try await store.prepareMedia(selection.current, paths: paths, runID: id, workspace: scope)
                        return (selection, paths.sorted { $0.key.count > $1.key.count }, media)
                    } catch {
                        store.discard(runID: id)
                        throw error
                    }
                }
                let (selection, replacements, media) = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: { preparation.cancel() }
                if Task.isCancelled || !self.isCurrentRun(run) {
                    if !run.isHandingOff { await Task.detached(priority: .utility) { store.discard(runID: id) }.value }
                    throw CancellationError()
                }
                if let loc = self.locate(assistantId) {
                    self.sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport?.omittedImages = media.omitted
                }
                if media.images.isEmpty, let missing = selection.current.first(where: { $0.mediaKind == .image }) {
                    throw MissingVisualInput(name: missing.name)
                }
                let engine = try await self.buildEngine(
                    mode: self.mode(forMessageId: assistantId), submittedModel: submittedModel,
                    workspacePath: self.workspacePath(forMessageId: assistantId),
                    permissionMode: run.permissionMode,
                    sessionID: run.sessionID,
                    runID: run.id.value,
                    autoReviewEnabled: run.autoReviewEnabled,
                    taskRequest: run.goalExecution?.approvedRequest ?? executionText,
                    routingInput: TurnRoutingInput(history: history, attachments: selection.files),
                    inputArtifactVersionIDs: (attachmentSource?.attachments ?? []).filter {
                        $0.importWarning != true && $0.sourceArtifactSpace == run.space
                    }.compactMap(\.sourceArtifactVersionID),
                    excludesMemory: run.memoryExcluded,
                    goalExecution: run.goalExecution,
                    goalProgress: run.goalProgress
                )
                try Task.checkCancellation()
                guard self.isCurrentRun(run) else { self.finishRun(run: run); return }
                run.engine = engine
                if let workflow = engine.modelParameterSnapshot?.workflowMode {
                    self.recordWorkflow(workflow, forSession: run.sessionID)
                }
                if engine.isImageGenerationRequest,
                   !media.omitted.isEmpty || (attachmentSource?.attachments ?? []).contains(where: { $0.mediaKind != .image || $0.importWarning == true }) {
                    throw ImageGenerationError.invalidImage
                }
                engine.onTrace = { [weak self] entry in
                    self?.handleTrace(entry, runID: runID)
                }
                // 流式输出：模型文本增量节流写回气泡（按 messageId 定位，切会话也不写错）
                engine.onDelta = { [weak self] delta in
                    self?.handleStreamDelta(delta, runID: runID)
                }
                // 思维链：该轮以工具调用结束时，把已流式写入气泡的叙述移入“思考过程”区块并清空气泡
                engine.onThought = { [weak self] text in
                    self?.handleThought(text, runID: runID)
                }
                // 推理增量（思考型模型）：写入"思考过程"区块，不进正文气泡
                engine.onReasoningDelta = { [weak self] delta in
                    self?.handleReasoningDelta(delta, runID: runID)
                }
                engine.onReasoningUsage = { [weak self] usage in
                    self?.handleReasoningUsage(usage, runID: runID)
                }
                engine.onGenerationMetrics = { [weak self] snapshot in
                    self?.handleGenerationMetrics(snapshot, runID: runID)
                }
                engine.onTeamTaskStarted = { [weak self] taskID in
                    self?.handleTeamTaskStarted(taskID, runID: runID)
                }
                func remap(_ text: String) -> String {
                    replacements.reduce(text) {
                        $0.replacingOccurrences(of: $1.key, with: $1.value)
                    }
                }
                if let loc = self.locate(assistantId), let model = engine.turnModelSnapshot {
                    self.sessions[loc.sessionIndex].messages[loc.messageIndex].modelSnapshot = model
                    self.syncActiveVariationSnapshot(messageId: assistantId)
                }
                // Persist the resolved request identity before streaming or a daemon handoff.
                guard await self.persistSession(containing: assistantId) else {
                    self.replaceAssistantWithError(id: assistantId, message: L.string("chat.persist.failed.before_run"))
                    self.syncActiveVariationSnapshot(messageId: assistantId)
                    await self.finishGoalRun(run, reason: run.goalRequestedStop ?? .persistenceFailed, sessionSaved: false)
                    self.completeRun(run, saved: false, resumeQueue: false)
                    return
                }
                try Task.checkCancellation()
                guard self.isCurrentRun(run) else { self.finishRun(run: run); return }
                let input = Self.appendingAttachments(selection.referenced, to: executionText)
                let outcome = try await engine.run(userMessage: remap(input) + media.prompt, history: history, images: media.images,
                    imagePrompt: request, executionSpec: attachmentSource?.executionSpec)
                try await self.handleOutcome(outcome, run: run)
                // 队列续发已在 handleOutcome 落库收尾后立即触发（不被标题/记忆提炼拖后）
            } catch {
                await self.settleRunError(error, run: run)
            }
        }
    }

    /// 开始一轮运行：登记运行身份并接入全局运行注册表（新发送 / 挂起后续跑共用）
    func beginRun(_ run: ChatRunContext) {
        // 新运行从零累计：清掉本会话上一轮的实时用量快照（已落库部分由消息统计）
        liveTokenUsageBySession[run.sessionID] = nil
        runState.begin(run)
        ChatRunRegistry.shared.add(self, runID: run.id)
    }

    /// 该上下文是否仍是其所属会话的当前运行身份
    func isCurrentRun(_ run: ChatRunContext) -> Bool {
        runState.isCurrent(run)
    }

    /// 本轮终结（完成/停止/失败/移交）：释放运行上下文与引擎。
    /// 只有仍是所属会话当前运行身份时才清理——旧运行的收尾不得触碰新运行
    func finishRun(run: ChatRunContext) {
        run.endInteractions()
        guard runState.isCurrent(run) else { return }
        // Drain the engine's final snapshot before releasing it; its last
        // MainActor callback may still be queued when cancellation settles.
        if let engine = run.engine { handleGenerationMetrics(engine.generationMetricsSnapshot, runID: run.id) }
        commitStreaming(run)
        guard runState.finish(run) else { return }
        if !run.isHandingOff {
            let store = attachmentStore, id = run.id.value
            Task.detached(priority: .utility) { store.discard(runID: id) }
        }
        stoppingSessionIds.remove(run.sessionID)
        // 引擎已释放：本会话实时用量快照同步清空，此后累计口径只取消息里落库的用量
        // （失败轮不写用量，保留快照会把上一轮的消耗重复计入）
        liveTokenUsageBySession[run.sessionID] = nil
        liveTeamTaskIDByMessage[run.messageID] = nil
        ChatRunRegistry.shared.remove(runID: run.id)
    }

    /// 挂起（等待确认/提问）：保留运行上下文与引擎以支持原地续跑，仅退出流式态。
    /// 挂起态已随会话持久化，不参与退出移交
    func suspendRun(run: ChatRunContext) {
        runState.suspend(run)
        run.task = nil
        ChatRunRegistry.shared.remove(runID: run.id)
    }
}
