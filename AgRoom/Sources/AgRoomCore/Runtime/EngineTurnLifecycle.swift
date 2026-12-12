import Foundation
import CryptoKit

extension DispatcherEngine {
    public func setResourceContext(_ context: RunResourceContext) {
        stateLock.withLock {
            _requestReport.resourceContext = context
            if context.excludesMemory { _requestReport.memoryIDs = []; _requestReport.memoryContents = nil }
        }
    }
    public func setContextMemoryIDs(_ ids: [UUID], contents: [String] = []) {
        stateLock.withLock { _requestReport.memoryIDs = ids; _requestReport.memoryContents = contents }
    }
    public var hasTools: Bool { !toolDefinitions.isEmpty }
    public var generatedImages: [EngineImage] { stateLock.withLock { _generatedImages } }
    public var isImageGenerationRequest: Bool { provider?.isImageGenerationModel(for: config) == true }

    /// 组装层/任务板需要复用同一个 team_run 工具实例（不另建第二套团队装配）。
    public var teamRunTool: TeamRunTool? { toolsByName["team_run"] as? TeamRunTool }

    /// Remote MCP sessions/approvals are foreground-only until a durable handoff contract exists.
    public var hasRemoteMCPTools: Bool { toolsByName.values.contains { $0 is MCPDispatcherTool } }

    /// 是否处在可移交的检查点：工具批执行之外（批边界）。
    ///
    /// 退出移交只允许在批边界发生——批中间的快照会留下「有 toolCalls 无 toolResult」
    /// 的状态，接管方无法判定这些副作用是否已执行。
    public var isAtRecoverableBoundary: Bool {
        guard !isImageGenerationRequest else { return false }
        return stateLock.withLock {
            _runStarted && _handoffClaimID == nil && _inFlightToolCallIds.isEmpty
                && _pendingCalls.isEmpty && !_journalUnavailable
                && !snapshotLocked().requiresManualToolRecovery
        }
    }

    /// 副作用日志是否已确认不可用（恢复路径据此转人工处置）。
    public var isJournalUnavailable: Bool {
        stateLock.withLock { _journalUnavailable }
    }

    /// 当前轮累计用量快照（用户中止时 UI 写回消息：中止也显示 Token 用量）
    public var usageSnapshot: (tokens: Int, inputTokens: Int, outputTokens: Int) {
        stateLock.withLock {
            (_totalTokens, _totalInputTokens, _totalOutputTokens)
        }
    }
    public var tokenUsageKnown: Bool { stateLock.withLock { _usageReplies > 0 && _usageComplete } }
    public var budgetFailure: BudgetError? { stateLock.withLock { _budgetFailure } }
    public var stepLimitReached: Bool { stateLock.withLock { _stepLimitReached } }
    public var stopReason: DispatcherStopReason {
        stateLock.withLock {
            if _journalUnavailable { return .recoveryRequired }
            switch _budgetFailure {
            case .tokensExhausted: return .tokenBudget
            case .toolCallsExhausted: return .toolBudget
            case .deadlineExceeded: return .deadline
            default: break
            }
            if _stepLimitReached { return .stepLimit }
            if _consecutiveFailedRounds >= 4 { return .noProgress }
            return .modelFinished
        }
    }
    public var traceEntries: [DispatcherTraceEntry] { stateLock.withLock { _trace } }
    public var completedProviderTurn: ProviderTurnHistory? { stateLock.withLock { _completedProviderTurn } }
    var runIdentity: UUID { executionContext?.runID ?? artifactRunID }
    public var providerIdentity: (id: UUID, model: String)? {
        guard let cloud = provider else { return nil }
        return (cloud.providerID, cloud.model)
    }

    var conversationOrigin: ProviderTurnHistory.Origin? {
        guard let provider, let context = executionContext, context.parentRunID == nil,
              let sessionID = context.sessionID else { return nil }
        let resources = stateLock.withLock { _requestReport.resourceContext }
        guard let digest = ProviderTurnHistory.digest(ProviderTurnHistory.Access(resources: resources, context: context)) else { return nil }
        return .init(space: context.space, sessionID: sessionID, providerID: provider.providerID,
                     endpointDigest: ResponsesContextWindow.digest(provider.requestEndpoint(for: config)),
                     model: provider.requestModel(config), scopeDigest: digest)
    }

    private var requiresReasoningForReplay: Bool {
        guard !publishedToolDefinitions.isEmpty, let profile = provider?.reasoningProfile(config) else { return false }
        return profile.dialect == .deepSeek && profile.selection(config.reasoningEffort) != .off
    }

    /// Fits initial history around the actual system prompt, tool schema, input and output reserve.
    public func preparedHistory(_ history: [EngineMessage], userMessage: String, images: [EngineImage] = [],
                                executionSpec: TurnExecutionSpec? = nil) -> [EngineMessage] {
        if provider?.isImageGenerationModel(for: config) == true { return [] }
        guard !history.isEmpty else { return [] }
        let parameters = modelParameterSnapshot
        let rules = [EngineMessage(role: .system, text: systemPrompt)] + contextPrompts.map { EngineMessage(role: .system, text: $0) }
        let fixed = rules + [EngineMessage(role: .user, text: TurnReferenceContext.input(userMessage, references: turnReferences), images: images)]
        let face = executionSpec.map { appendingDisclosures([$0.requiredTool], to: publishedToolDefinitions) } ?? publishedToolDefinitions
        let cost = TokenEstimator.estimate(messages: fixed, tools: face)
        let budget = min(parameters?.historyTokenBudget ?? contextTokenBudget, max(0, contextTokenBudget - cost))
        guard history.allSatisfy({ $0.chatMessageID != nil }) else {
            return parameters?.history(history, tokenBudget: budget) ?? history
        }
        var visible = history.suffix(parameters?.historyWindow ?? history.count)
        if visible.startIndex > 0, visible.first?.role == .assistant, history[visible.startIndex - 1].role == .user {
            visible = visible.dropFirst()
        }
        return ConversationHistory.resolve(Array(visible), origin: conversationOrigin, rules: rules, tools: face,
                                           tokenBudget: budget, requiresAssistantReasoning: requiresReasoningForReplay,
                                           registeredNames: Set(effectiveRegisteredToolNames()))
    }

    /// Consult the already scoped tool registry, never a global roster. Recovery uses the same check.
    func checkArrangement(_ spec: TurnExecutionSpec, resolved: Bool = false) throws {
        guard spec.isValid else { throw TurnArrangementError.mismatch }
        guard !resolved else { return }
        guard !isImageGenerationRequest, let tool = toolsByName[spec.requiredTool] else { throw TurnArrangementError.unavailable }
        switch spec {
        case .skill(let slug):
            guard (tool as? SkillLoadTool)?.skillNames.contains(slug) == true else { throw TurnArrangementError.unavailable }
        case .agent(let stage):
            guard let agentTool = tool as? AgentTool, agentTool.agent.id == stage.agentID,
                  stage.skill.map(agentTool.canLoadSkill) ?? true else { throw TurnArrangementError.unavailable }
        case .team: guard tool is TeamRunTool else { throw TurnArrangementError.unavailable }
        }
    }

    /// 执行一轮对话：带上历史消息 + 本次用户输入（可含图片），进入工具循环
    public func run(
        userMessage: String,
        history: [EngineMessage],
        images: [EngineImage] = [],
        imagePrompt: String? = nil,
        executionSpec: TurnExecutionSpec? = nil
    ) async throws -> DispatcherOutcome {
        let imageRequest = provider?.isImageGenerationModel(for: config) == true
        guard !imageRequest || allowsImageGeneration else { throw ImageGenerationError.textModelRequired }
        if let spec = executionSpec { try checkArrangement(spec) }
        let candidates = history.compactMap(\.chatMessageID)
        let arrangedRequest = executionSpec.map { userMessage + "\n\n" + $0.directive } ?? userMessage
        let history = preparedHistory(history, userMessage: arrangedRequest, images: images, executionSpec: executionSpec)
        let kept = Set(history.compactMap(\.chatMessageID))
        let input = TurnReferenceContext.input(arrangedRequest, references: imageRequest ? [] : turnReferences)
        let pinnedUserDigest = ResponsesContextWindow.digest(input)
        let directive = ToolRoutingHints.routingDirective(userMessage)
        let requestedSource = taskExecutionScope?.mailTarget == nil
            ? ToolRoutingHints.readSource(directive) : .mail
        let expectsDraft = ToolRoutingHints.requestsSavedMailDraft(directive, mailContext: requestedSource == .mail)
        toolCatalog?.reset()
        let accepted = stateLock.withLock { () -> Bool in
            guard _handoffClaimID == nil else { return false }
            _runStarted = true
            _isDirectCommand = false
            _imageGenerationPrompt = imageRequest ? (imagePrompt ?? userMessage) : nil
            _generatedImages = []
            _messages = imageRequest ? [] : [EngineMessage(role: .system, text: systemPrompt)]
                + contextPrompts.map { EngineMessage(role: .system, text: $0) }
            _messages.append(contentsOf: history)
            _requestReport.initialHistoryMessageCount = history.count
            _requestReport.recordedHistorySelection = true
            _requestReport.includedHistory = candidates.filter(kept.contains)
            _requestReport.omittedHistory = candidates.filter { !kept.contains($0) }
            _requestReport.executionSpec = executionSpec
            _requestReport.teamTaskID = nil
            _requestReport.repositoryEvidence = nil
            _signedToolFace = nil
            _restoredPublishedToolFace = nil
            _pinnedUserDigest = pinnedUserDigest
            _completedProviderTurn = nil
            _requestReport.nativeCompactions = nil
            _requestReport.contextCompression = nil
            _messages.append(EngineMessage(role: .user, text: input, images: images))
            _trace = []
            _thoughts = []
            _reasoningTokenUsage = ReasoningTokenUsage()
            _stepsUsed = 0
            _totalTokens = 0
            _totalInputTokens = 0
            _totalOutputTokens = 0
            _generationMetrics = GenerationMetricsAccumulator()
            _usageReplies = 0; _usageComplete = true
            _budgetFailure = nil
            _stepLimitReached = false
            _callFingerprintCounts = [:]
            _consecutiveFailedRounds = 0
            _restrictedToolNames = nil
            _activeSkillName = nil
            _activeSkillWorkspace = nil
            _activeSkillWorkspaceError = nil
            _subtaskWriteRoots = fileAreaPolicy?.subtaskWriteRoots
            _pendingCalls = []
            _loopNoticeInjected = false
            _codingRepairAttempts = 0
            _toolDiscoveryRecoveryAttempts = 0
            _requestedReadSource = requestedSource
            _expectsSavedMailDraft = expectsDraft
            mailSelectionLock.withLock { clarifiedMailURL = nil }
            _rejectedOperations = []
            _requestReport.toolDiscoveryRecoveryCount = nil
            _requestReport.sourceMismatchRecovery = nil
            _requestReport.mailAnswerBinding = nil
            _journalUnavailable = false
            _inFlightToolCallIds = []
            // 完成判定按轮隔离：每轮重新收集技能脚本回执
            _skillScriptReceipts = []
            _skillCompletionReceipt = nil
            _legacyCompletion = nil
            _childCheckpoints = [:]
            return true
        }
        guard accepted else { throw CancellationError() }
        // DeepSeek requires historical reasoning when tools are advertised. For an
        // independent text question, omit even navigation on this first request,
        // including fresh chats and histories containing only failed/tool-only turns.
        // Resumed runs and actual tool loops keep their face.
        let answerOnly = executionSpec == nil && independentTextQuestion && images.isEmpty && requiresReasoningForReplay
        return try await loop(answerOnlyFirstStep: answerOnly)
    }

    /// One command per fresh engine; no provider or extra model round is needed.
    /// Resume uses exactly the same approval identity checks as conversation tools.
    public func executeCommand(_ call: ToolCallRaw) async throws -> DispatcherOutcome {
        try Task.checkCancellation()
        guard !authorizationState.snapshot.revoked else { throw CancellationError() }
        let accepted = stateLock.withLock { () -> Bool in
            guard _messages.isEmpty, !_isDirectCommand, _handoffClaimID == nil else { return false }
            _runStarted = true
            _isDirectCommand = true
            _messages = [EngineMessage(role: .assistant, text: "", toolCalls: [call])]
            _inFlightToolCallIds = [call.id]
            return true
        }
        guard accepted else { throw ToolExecutionFailure(message: "A command requires a fresh execution instance.") }
        if let outcome = try await executeToolBatch([call]) { return outcome }
        return try await directCommandOutcome()
    }

    func directCommandOutcome() async throws -> DispatcherOutcome {
        .finished(text: messages.last(where: { $0.role == .toolResult })?.text ?? "",
            thoughts: thoughts, trace: trace, tokens: totalTokens,
            inputTokens: totalInputTokens, outputTokens: totalOutputTokens, completion: try await assessTaskCompletion())
    }

    /// 导出运行快照（App 退出移交守护进程用）：锁内一次性导出轮内全部状态。
    /// 快照停在最近一次完整的消息边界——流式中的模型请求不包含在内
    public func takeSnapshot() -> EngineRunSnapshot {
        stateLock.withLock { snapshotLocked() }
    }

    func loop(answerOnlyFirstStep: Bool = false) async throws -> DispatcherOutcome {
        // 工具调用被截断的连续轮数（参数不完整时不执行，整轮回喂可操作原因）
        var truncatedToolRounds = 0
        var finalStepSubmitNoticeInjected = false
        // Also handles restored snapshots whose step budget is already exhausted.
        if let outcome = try await finishArrangedTeamFailure() { return outcome }
        while stepsUsed < maxSteps {
            try await waitForLocalExecutionRight()
            // A denied or failed explicit action is not an invitation to replay it or use a different actor.
            // Truncated tool JSON was never executed, so allow bounded retries before failing closed.
            if let spec = requestReport.executionSpec {
                if isJournalUnavailable { throw LLMError.configurationError(reason: Self.journalUnavailableError) }
                let name = spec.requiredTool, steps = trace
                let attempted = steps.contains { $0.toolName == name && $0.evidence?.notExecutedBecauseTruncated != true }
                if (attempted || truncatedToolRounds >= 3), !spec.isResolved(by: steps) { throw TurnArrangementError.missingReceipt }
            }
            if !finalStepSubmitNoticeInjected, stepsUsed == maxSteps - 1, maxSteps >= 2,
               toolsByName["team_submit_result"] != nil {
                finalStepSubmitNoticeInjected = true
                messages.append(EngineMessage(
                    role: .user,
                    text: "[System notice] You have 1 tool step remaining. Stop further exploration now and call 'team_submit_result' with your complete findings and artifacts gathered so far (split large deliverables across multiple artifacts if needed). If the subtask cannot be completed, submit outcome 'blocked' or 'failed' with what is missing."
                ))
            }
            // 上下文预算：超预算时压缩旧工具结果文本（结构不变，协议配对完整）
            try await compressContextIfNeeded()
            stepsUsed += 1
            let reply = try await chatStreamWithRetry(tools: answerOnlyFirstStep && stepsUsed == 1 ? [] : nil)
            try await waitForLocalExecutionRight()
            if !reply.generatedImages.isEmpty {
                stateLock.withLock { _generatedImages = reply.generatedImages }
            }

            logRoundDiagnostics(reply, requestIndex: stepsUsed)

            guard reply.wantsToolCall else {
                // 协议不一致：声称要调用工具（finish_reason = tool_calls）却没有解析到任何工具调用，
                // 属异常结束，不能当最终回答
                if reply.hasToolCallFinishMismatch {
                    throw LLMError.toolCallFinishMismatch
                }
                // 提供方没有返回 tool_calls，但正文/推理里残留工具调用标记：
                // 不能当最终回答静默结束，否则用户会看到“模型呆住”。
                if !toolsByName.isEmpty, ToolCallMarkupDetector.containsUnparsedToolCall(reply.text) {
                    throw LLMError.unparsedToolCall
                }
                // 带工具的执行请求：只有推理、没有正文与工具调用 —— 这是「准备做但没做」的
                // 内部计划（例如「我需要安装……」），不能当作最终回答结束，必须显式未完成
                if !toolsByName.isEmpty, reply.isReasoningOnly {
                    HubLogger.shared.warning(
                        "Dispatcher request #\(stepsUsed) returned reasoning only "
                            + "(reasoningChars=\(reply.reasoning?.count ?? 0), toolCalls=0): marked incomplete"
                    )
                    throw LLMError.reasoningOnlyResponse
                }
                if let outcome = try await finishArrangedTeamFailure() { return outcome }
                if let spec = requestReport.executionSpec, !spec.isFulfilled(by: trace) { throw TurnArrangementError.missingReceipt }
                if try requestToolDiscoveryRecovery(reply: reply) { continue }
                // 输出被提供方截断（finish_reason = length/max_tokens）时续写补齐，
                // 避免"写到一半戛然而止"且无任何交代
                let text = try await completeAnswerIfTruncated(reply)
                // 完成判定：模型停止调用工具时，依据本轮技能脚本回执与产物文件校验收尾
                let completion = try await assessTaskCompletion()
                if try await requestCodingRepair(completion, reply: reply) { continue }
                if completion.isIncomplete {
                    HubLogger.shared.warning(
                        "Dispatcher run ended incomplete: code=\(completion.code?.rawValue ?? "none") "
                            + "skill=\(completion.skill ?? "-")"
                    )
                }
                return finalTextOutcome(text.isEmpty && reply.generatedImages.isEmpty ? "(empty response)" : text, completion: completion)
            }

            // 该轮以工具调用结束：其文本是中间叙述（思维链），不算最终回答
            if !reply.text.isEmpty, !reply.textUsedReasoningBackfill {
                thoughts.append(reply.text)
                publishThought(reply.text)
            }

            // 记录助手发起的工具调用
            // Assistant toolCalls and the in-flight batch marker are one state
            // transition. A handoff claim cannot slip between them.
            while true {
                try await waitForLocalExecutionRight()
                let started = stateLock.withLock { () -> Bool in
                    guard _handoffClaimID == nil else { return false }
                    _messages.append(EngineMessage(role: .assistant,
                        text: reply.textUsedReasoningBackfill ? "" : reply.text,
                        toolCalls: reply.toolCalls, continuation: reply.continuation))
                    _inFlightToolCallIds = reply.toolCalls.map(\.id)
                    return true
                }
                if started { break }
            }
            // 检查点：稳定工具调用 ID 已进上下文、副作用尚未执行——接管方据此持久化，
            // 崩溃恢复时沿用同一批 ID（回执可去重），不会重新生成调用 ID 而重放副作用
            guard publishCheckpoint() else {
                throw LLMError.configurationError(reason: Self.journalUnavailableError)
            }

            // 工具调用被截断：参数 JSON 多半不完整，执行只会得到"缺少参数"这类误导性错误。
            // 整轮拒绝并明确要求缩小/拆分参数，避免模型在残缺参数上反复重试
            if reply.isTruncated {
                truncatedToolRounds += 1
                for call in reply.toolCalls {
                    let rejection = Self.truncatedToolCallNotice(toolName: call.name)
                    messages.append(EngineMessage(role: .toolResult, text: rejection, toolCallId: call.id))
                    publishTrace(DispatcherTraceEntry(
                        toolName: call.name,
                        argumentsPreview: Self.preview(call.traceArguments),
                        resultPreview: rejection,
                        argumentsFull: Self.fullText(call.traceArguments),
                        resultFull: rejection,
                        duration: 0,
                        succeeded: false,
                        evidence: ToolExecutionEvidence(notExecutedBecauseTruncated: true)
                    ))
                }
                HubLogger.shared.info(
                    "Dispatcher tool round truncated (finish_reason=length); round rejected with guidance"
                )
                if truncatedToolRounds >= 2 {
                    messages.append(EngineMessage(role: .user, text: Self.splitPayloadInstruction))
                }
                finishToolBatch(pending: [])
                publishCheckpoint()
                continue
            }

            let executionCalls = reply.toolCalls.map { toolCatalog?.resolve($0) ?? $0 }
            if let outcome = try await executeToolBatch(executionCalls) { return outcome }
            // End on the recorded failure before another provider request or automatic repair.
            if let outcome = try await finishArrangedTeamFailure() { return outcome }

            if let stalled = try await postRoundHousekeeping(executed: executionCalls) {
                return stalled
            }
        }
        // Step 预算耗尽：团队 Worker 保留 team_submit_result 结构化出口，其余场景强制一次无工具总结收尾
        stateLock.withLock { _stepLimitReached = true }
        if let outcome = try await finalStructuredSubmitTurn(
            notice: "[System notice] The tool step budget (\(maxSteps)) is exhausted. "
                + "Do not call any exploration tools. Call 'team_submit_result' now with your best complete "
                + "deliverables and findings gathered so far (split large content across multiple artifacts if needed), "
                + "and note anything that remains unfinished in open_questions.",
            fallbackText: "(Reached maximum step budget of \(maxSteps) tool steps; see trace for details)",
            logMessage: "Dispatcher step budget exhausted; requesting structured team submission"
        ) {
            return outcome
        }
        messages.append(EngineMessage(
            role: .user,
            text: "[System notice] The tool step budget (\(maxSteps)) is exhausted. "
                + "Do not call any more tools. Based on the information gathered so far, "
                + "give the user your best complete answer now, and note anything that remains unfinished."
        ))
        HubLogger.shared.info("Dispatcher step budget exhausted; forcing final summary")
        let finalReply = try await chatStreamWithRetry(tools: [])
        let text = finalReply.text.isEmpty
            ? "(Reached maximum step budget of \(maxSteps) tool steps; see trace for details)"
            : finalReply.text
        let completion = try await assessTaskCompletion()
        return finalTextOutcome(text, completion: completion)
    }

    /// Failed arranged runs have a normal incomplete exit, never a replay or success receipt.
    func finishArrangedTeamFailure() async throws -> DispatcherOutcome? {
        guard let spec = requestReport.executionSpec, let failure = spec.terminalFailure(in: trace) else { return nil }
        try await waitForLocalExecutionRight()
        try Task.checkCancellation()
        // Manual recovery takes precedence over any otherwise reportable team result.
        if isJournalUnavailable { throw LLMError.configurationError(reason: Self.journalUnavailableError) }
        let completion = try await assessTaskCompletion()
        return finalTextOutcome(failure.resultDisplay, completion: completion)
    }

    /// 团队 Worker 在步数耗尽或熔断时仅保留 `team_submit_result`，避免剥夺唯一结构化出口导致整段工作作废。
    func finalStructuredSubmitTurn(
        notice: String,
        fallbackText: String,
        logMessage: String
    ) async throws -> DispatcherOutcome? {
        guard let submitTool = toolsByName["team_submit_result"] else { return nil }
        messages.append(EngineMessage(role: .user, text: notice))
        HubLogger.shared.info(logMessage)
        let finalReply = try await chatStreamWithRetry(tools: [submitTool.definition])
        if finalReply.wantsToolCall, !finalReply.isTruncated {
            let resolvedCalls = finalReply.toolCalls.map { toolCatalog?.resolve($0) ?? $0 }
            if resolvedCalls.allSatisfy({ $0.name == submitTool.definition.name }) {
                while true {
                    try await waitForLocalExecutionRight()
                    let started = stateLock.withLock { () -> Bool in
                        guard _handoffClaimID == nil else { return false }
                        _messages.append(EngineMessage(role: .assistant,
                            text: finalReply.textUsedReasoningBackfill ? "" : finalReply.text,
                            toolCalls: finalReply.toolCalls, continuation: finalReply.continuation))
                        _inFlightToolCallIds = finalReply.toolCalls.map(\.id)
                        return true
                    }
                    if started { break }
                }
                if publishCheckpoint(), let outcome = try await executeToolBatch(resolvedCalls) {
                    return outcome
                }
            }
        }
        let text = finalReply.text.isEmpty ? fallbackText : finalReply.text
        let completion = try await assessTaskCompletion()
        return finalTextOutcome(text, completion: completion)
    }

    func finalTextOutcome(_ response: String, completion: TaskCompletionAssessment) -> DispatcherOutcome {
        let entries = trace
        var text = response
        // A catalog lookup alone cannot supersede a deliverable. Once a business tool actually
        // runs, its result (including denial or failure) belongs in the new answer.
        if !completion.isIncomplete, let retry = messages.last(where: { $0.discoveryRetry != nil && $0.chatMessageID == nil })?.discoveryRetry,
           let candidate = retry.candidate, entries.dropFirst(retry.priorTraceCount).allSatisfy({ ToolCatalog.navigation.contains($0.toolName) }) {
            text = candidate
        }
        if !completion.isIncomplete, let scope = taskExecutionScope, let sessionID = scope.sessionID,
           entries.contains(where: { $0.succeeded && $0.evidence?.sourceReceipt?.source == .mail
               && ToolSourceReceipt.source(for: $0.toolName) == .mail }) {
            let binding = MailAnswerBinding(sessionID: sessionID, runID: scope.runID, displayDigest: ResponsesContextWindow.digest(text))
            stateLock.withLock { _requestReport.mailAnswerBinding = binding }
        }
        let useHostReason = [.requestedSourceMissing, .sourceActionIncomplete, .mailDeliveryUncertain, .mailDeliveredCheckCopy,
                             .mailDraftNotSaved, .mailSelectionAmbiguous].contains(completion.code)
        return .finished(text: useHostReason ? "" : text,
            thoughts: thoughts, trace: entries, tokens: totalTokens, inputTokens: totalInputTokens,
            outputTokens: totalOutputTokens, completion: completion)
    }
}
