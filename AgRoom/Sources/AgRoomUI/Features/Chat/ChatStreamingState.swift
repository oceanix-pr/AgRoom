import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

@MainActor @Observable
final class StreamingMessageBuffer {
    var content: String?
    var thoughts: String?
    var reasoningUsage: ReasoningTokenUsage?

    func append(text: String, base: ChatMessage) {
        if content == nil { content = base.content }
        content?.append(text)
    }

    func append(thought: String, base: ChatMessage) {
        if thoughts == nil { thoughts = base.thoughts ?? "" }
        thoughts?.append(thought)
    }

    func snapshot(_ base: ChatMessage) -> ChatMessage {
        var value = base
        if let content { value.content = content }
        if let thoughts { value.thoughts = thoughts }
        if let reasoningUsage { value.reasoningTokenUsage = reasoningUsage }
        return value
    }

    func clear() { content = nil; thoughts = nil; reasoningUsage = nil }
}

@MainActor @Observable
final class ChatGenerationMeasurement {
    let runID: ChatRunID
    let messageID: UUID
    var snapshot: GenerationMetricsSnapshot

    init(runID: ChatRunID, messageID: UUID, snapshot: GenerationMetricsSnapshot) {
        self.runID = runID
        self.messageID = messageID
        self.snapshot = snapshot
    }
}

extension ChatViewModel {

    // MARK: - Streaming Delta（节流写回）

    /// 工具轨迹回传：仅当前运行接受；旧运行的迟到轨迹被丢弃并只写入自己的上下文。
    /// 这里只更新轨迹内容与入口数量提示，**不**改变面板显示形态——
    /// 后台工具活动不再自动插入固定分栏，聊天正文宽度保持不变
    func handleTrace(_ entry: DispatcherTraceEntry, runID: ChatRunID) {
        guard let run = runState.accept(runID) else { return }
        run.trace.append(entry)
        refreshContextReport(run: run)
        // The user may be inspecting an earlier answer in the same session. Its receipts are immutable.
        if tracePanelBySession[run.sessionID] == nil {
            tracePanelBySession[run.sessionID] = TracePanelContent(messageID: run.messageID, trace: run.trace)
        } else if tracePanelBySession[run.sessionID]?.messageID == run.messageID {
            tracePanelBySession[run.sessionID]?.trace.append(entry)
        }
        // 每轮工具调用后刷新用量快照：输入栏累计 Token 随工具循环持续累加
        refreshLiveTokenUsage(run: run)
    }

    /// 多智体任务启动：立即记录可观察任务 ID，让流式气泡与右侧协作面板无需等 `team_run` 终态即可展示实时 Worker 进展。
    func handleTeamTaskStarted(_ taskID: UUID, runID: ChatRunID) {
        guard let run = runState.accept(runID) else { return }
        liveTeamTaskIDByMessage[run.messageID] = taskID
        if let loc = locate(run.messageID) {
            var report = sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport ?? RequestContextReport()
            report.teamTaskID = taskID
            sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport = report
        }
        if tracePanelBySession[run.sessionID] == nil {
            tracePanelBySession[run.sessionID] = TracePanelContent(messageID: run.messageID, trace: run.trace)
        }
    }

    private static let streamFlushInterval: Duration = .milliseconds(150)

    /// 手动冲刷、切换运行和移交均可取消等待。唤醒后重新检查所有权，避免旧任务消费新缓冲。
    private func delayedFlush(for run: ChatRunContext,
                              apply: @escaping @MainActor (ChatViewModel, ChatRunContext) -> Void) -> Task<Void, Never> {
        Task { [weak self, weak run] in
            do { try await Task.sleep(for: Self.streamFlushInterval) }
            catch { return }
            guard !Task.isCancelled, let self, let run, self.runState.isCurrent(run),
                  !run.isHandingOff, !run.hasFinalResponse else { return }
            apply(self, run)
        }
    }

    func handleStreamDelta(_ delta: String, runID: ChatRunID) {
        guard !delta.isEmpty, let run = runState.accept(runID), !run.hasFinalResponse else { return }
        run.streamBuffer += delta
        if let last = run.lastDeltaFlush, ContinuousClock.now - last < Self.streamFlushInterval {
            if run.deltaFlushTask == nil {
                run.deltaFlushTask = delayedFlush(for: run) { model, current in
                    current.deltaFlushTask = nil
                    model.flushStreamDelta(run: current)
                }
            }
        } else {
            flushStreamDelta(run: run)
        }
    }

    /// 冲刷本运行的正文缓冲：只写自己 messageID 对应的消息，旧运行不会写错新消息
    func flushStreamDelta(run: ChatRunContext) {
        run.deltaFlushTask?.cancel()
        run.deltaFlushTask = nil
        guard !run.isHandingOff else { run.streamBuffer = ""; return }
        guard !run.streamBuffer.isEmpty else { return }
        let chunk = run.streamBuffer
        run.streamBuffer = ""
        run.lastDeltaFlush = .now
        guard let loc = locate(run.messageID) else { return }
        run.streaming.append(text: chunk, base: sessions[loc.sessionIndex].messages[loc.messageIndex])
        // 流式节奏同步刷新用量快照（本轮模型请求的输入/输出已在引擎侧累计）
        refreshLiveTokenUsage(run: run)

        scheduleStreamingSave(run)
    }

    private func scheduleStreamingSave(_ run: ChatRunContext) {
        let now = ContinuousClock.now
        if let last = run.lastStreamPersist, now - last < .seconds(8) { return }
        run.lastStreamPersist = now
        Task { [weak self, weak run] in
            guard let self, let run, self.runState.isCurrent(run), !run.isHandingOff, !run.hasFinalResponse else { return }
            await self.persistSession(containing: run.messageID, unlessHandedOff: run)
        }
    }

    // MARK: - Reasoning Delta（推理增量 → 思考过程区块）

    func handleReasoningDelta(_ delta: String, runID: ChatRunID) {
        guard !delta.isEmpty, let run = runState.accept(runID), !run.hasFinalResponse else { return }
        run.reasoningBuffer += delta
        guard run.reasoningFlushTask == nil else { return }
        run.reasoningFlushTask = delayedFlush(for: run) { model, current in
            current.reasoningFlushTask = nil
            model.flushReasoningDelta(run: current)
        }
    }

    func flushReasoningDelta(run: ChatRunContext) {
        run.reasoningFlushTask?.cancel()
        run.reasoningFlushTask = nil
        guard !run.isHandingOff else { run.reasoningBuffer = ""; return }
        guard !run.reasoningBuffer.isEmpty else { return }
        let chunk = run.reasoningBuffer
        run.reasoningBuffer = ""
        guard let loc = locate(run.messageID) else { return }
        // 直接续写（不加空行）：推理是连续文本；后续叙述经 handleThought 以空行分隔追加
        run.streaming.append(thought: chunk, base: sessions[loc.sessionIndex].messages[loc.messageIndex])
        scheduleStreamingSave(run)
    }

    /// 思维链写回：该轮叙述已按普通文本流式写入气泡，现被判定为思维链——
    /// 先冲净缓冲，把气泡内容整体移入 thoughts（多轮以空行分隔），清空气泡留给最终回答
    func handleThought(_ text: String, runID: ChatRunID) {
        guard let run = runState.accept(runID), !run.hasFinalResponse else { return }
        flushStreamDelta(run: run)
        flushReasoningDelta(run: run)
        guard let loc = locate(run.messageID), !text.isEmpty else { return }
        let existing = run.streaming.thoughts ?? sessions[loc.sessionIndex].messages[loc.messageIndex].thoughts ?? ""
        run.streaming.thoughts =
            existing.isEmpty ? text : existing + "\n\n" + text
        run.streaming.content = ""
    }

    func streamingBuffer(for messageID: UUID) -> StreamingMessageBuffer? {
        guard let run = activeRun, run.messageID == messageID, run.isStreaming else { return nil }
        return run.streaming
    }

    func commitStreaming(_ run: ChatRunContext) {
        guard !run.isHandingOff, let loc = locate(run.messageID) else { return }
        flushStreamDelta(run: run)
        flushReasoningDelta(run: run)
        guard run.streaming.content != nil || run.streaming.thoughts != nil || run.streaming.reasoningUsage != nil else { return }
        sessions[loc.sessionIndex].messages[loc.messageIndex] = run.streaming.snapshot(sessions[loc.sessionIndex].messages[loc.messageIndex])
        run.streaming.clear()
    }

    /// 本轮对话累计 Token：会话内助手消息的输入（提示）与输出（补全）合计，
    /// 运行中把引擎本段已累计、尚未落库的用量并入（逐轮累加，非上下文规模估算）
    func conversationTokenTotals(for session: ChatSession) -> (input: Int, output: Int) {
        let committed = Self.tokenTotals(in: session.messages)
        guard let live = liveTokenUsageBySession[session.id] else { return committed }
        return (committed.input + live.input, committed.output + live.output)
    }

    /// 刷新指定运行引擎的用量快照（引擎计数随每次请求累计）。
    /// 按运行归属会话保存：A、B 同时运行各自的实时计数互不干扰
    func refreshLiveTokenUsage(run: ChatRunContext) {
        guard let engine = run.engine else { return }
        let usage = engine.usageSnapshot
        if usage.inputTokens > 0 || usage.outputTokens > 0 {
            let previous = liveTokenUsageBySession[run.sessionID]
            if previous?.input != usage.inputTokens || previous?.output != usage.outputTokens {
                liveTokenUsageBySession[run.sessionID] = (usage.inputTokens, usage.outputTokens)
            }
        } else if liveTokenUsageBySession[run.sessionID] != nil {
            liveTokenUsageBySession[run.sessionID] = nil
        }
    }

    func handleGenerationMetrics(_ snapshot: GenerationMetricsSnapshot, runID: ChatRunID) {
        guard let run = runState.accept(runID) else { return }
        if let current = generationMetricsBySession[run.sessionID], current.runID == runID {
            if snapshot.revision > current.snapshot.revision { current.snapshot = snapshot }
        } else {
            generationMetricsBySession[run.sessionID] = .init(runID: runID, messageID: run.messageID, snapshot: snapshot)
        }
    }

    func handleReasoningUsage(_ usage: ReasoningTokenUsage, runID: ChatRunID) {
        guard let run = runState.accept(runID), let loc = locate(run.messageID) else { return }
        let previous = run.streaming.reasoningUsage ?? sessions[loc.sessionIndex].messages[loc.messageIndex].reasoningTokenUsage
        if let previous, previous.requestCount >= usage.requestCount { return }
        run.streaming.reasoningUsage = usage
    }

    func refreshReasoningUsage(run: ChatRunContext) {
        guard let engine = run.engine else { return }
        handleReasoningUsage(engine.reasoningUsageSnapshot, runID: run.id)
    }

    /// 会话级速率查询：会话最近一轮的实时或平均速率。
    func generationRate(for sessionID: UUID) -> (rate: TokenGenerationRate, isAverage: Bool)? {
        guard let metrics = generationMetricsBySession[sessionID] else { return nil }
        return generationRate(for: metrics, sessionID: sessionID)
    }

    /// 指定回答消息的速率：流式输出期间为实时速率（工具执行、等待人工时隐藏），
    /// 本轮结束后为该轮已观测流式区间的加权平均；下一轮开始时旧数值被替换清空。
    func generationRate(forMessage messageID: UUID) -> (rate: TokenGenerationRate, isAverage: Bool)? {
        guard let entry = generationMetricsBySession.first(where: { $0.value.messageID == messageID })
        else { return nil }
        return generationRate(for: entry.value, sessionID: entry.key)
    }

    func generationRate(
        for metrics: ChatGenerationMeasurement,
        sessionID: UUID
    ) -> (rate: TokenGenerationRate, isAverage: Bool)? {
        if let run = runState.current(for: sessionID) {
            guard run.id == metrics.runID, run.isStreaming, !stoppingSessionIds.contains(sessionID),
                  let rate = metrics.snapshot.current else { return nil }
            return (rate, false)
        }
        guard let rate = metrics.snapshot.average else { return nil }
        return (rate, true)
    }

    /// 消息累计 Token：助手消息分别计输入/输出；
    /// 仅有总数（旧数据 / 提供方未返回用量拆分）的回退到 tokenCount，避免漏计
    static func tokenTotals(in messages: [ChatMessage]) -> (input: Int, output: Int) {
        var input = 0
        var output = 0
        for message in messages where message.role == .assistant {
            let messageInput = message.inputTokens ?? 0
            let messageOutput = message.outputTokens ?? 0
            if messageInput == 0, messageOutput == 0, let total = message.tokenCount {
                input += total
            } else {
                input += messageInput
                output += messageOutput
            }
        }
        return (input, output)
    }

    /// Preserve the selected question without publishing any old attachment paths.
    /// Long source requests keep their tail constraints in either workflow.
    func engineMessages(from messages: [ChatMessage], mode: ChatMode) -> [EngineMessage] {
        let candidates = messages.enumerated().map { index, message in
            var candidate = message
            if message.role == .user {
                let next = index + 1 < messages.count ? messages[index + 1] : nil
                let selected = next.flatMap { answer in
                    answer.variations.flatMap { $0.indices.contains(answer.activeVariationIndex) ? $0[answer.activeVariationIndex].question : nil }
                }
                candidate.content = Self.engineText(for: message, questionOverride: selected, historical: true)
            }
            return candidate
        }
        return CodingHistory.messages(candidates, limit: 500,
            tokenBudget: ModelParameterPreferences.contextTokenBudgetRange.upperBound)
    }
}
