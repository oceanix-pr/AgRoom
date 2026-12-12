import Foundation
import CryptoKit

extension DispatcherEngine {
    public func discardTransientObservations() {
        stateLock.withLock {
            for i in _messages.indices where !_messages[i].images.isEmpty {
                _messages[i].images.removeAll { $0.transientObservation }
            }
        }
    }


    // MARK: - Loop

    /// 带指数退避重试的模型请求：429/5xx/网络错误自动重试（最多 3 次），
    /// 已开始流式输出的请求不重试（增量已发往 UI，重试会导致内容重复）。
    /// 图片不支持（LLMError.imageUnsupported）：从引擎消息中永久剥离图片后立即重试
    /// （后续轮次不再带图，避免每轮重复 400），并在回复开头前置确定性本地化提示
    func chatStreamWithRetry(tools: [ToolDefinition]? = nil) async throws -> ChatReply {
        if let catalog = toolCatalog, !catalog.disclosureOrder.isEmpty { try await catalog.persist?(catalog.disclosureOrder) }
        guard let configured = provider else { throw LLMError.providerUnavailable }
        let policy = TaskDataPolicy.configuredServices.restricted(by: taskExecutionScope?.constraints ?? [])
        let provider = try configured.restricted(to: policy)
        let imageRequest = provider.isImageGenerationModel(for: config)
        var attempt = 0
        var imageNoticePending = false
        while true {
            attempt += 1
            // 流式开始标记：Sendable 闭包捕获用引用盒子（增量首达即置位）
            let startedBox = StreamStartedBox()
            let visibleTextStartedBox = StreamStartedBox()
            let requestSentBox = StreamStartedBox()
            let observedUsage = ProviderAttemptUsage()
            var budgetReservation: BudgetReservation?
            do {
                let requestMessages: [EngineMessage]
                if imageRequest {
                    guard allowsImageGeneration, let prompt = stateLock.withLock({ _imageGenerationPrompt }) else {
                        throw ImageGenerationError.textModelRequired
                    }
                    requestMessages = [.init(role: .user, text: prompt, images: messages.last?.images ?? [])]
                } else {
                    // Include the wire representation of tool frames in the request budget.
                    requestMessages = CloudProvider.expandingToolImages(messages)
                }
                let availableTools = effectiveTools()
                // Thinking signatures can bind the published tool schema as well as messages.
                // Keep that schema stable; execution guards still enforce narrowed skill scopes.
                // Older signed snapshots advertised the full face. Preserve it on that run.
                let legacyFullFace = toolCatalog != nil && stateLock.withLock { !ToolDisclosurePolicy.isDeferredReport(_requestReport.toolDisclosure) }
                let fallbackFace = legacyFullFace ? toolDefinitions.filter { !ToolCatalog.navigation.contains($0.name) }
                    : stateLock.withLock { _restoredPublishedToolFace ?? publishedToolDefinitions }
                let arrangement = requestReport.executionSpec
                let awaitingReceipt = arrangement.map { !$0.isResolved(by: trace) } ?? false
                let signedFace = stateLock.withLock { _signedToolFace } ?? (arrangement.map { appendingDisclosures([$0.requiredTool], to: fallbackFace) } ?? fallbackFace)
                let signed = requestMessages.contains { $0.continuation?.containsThinkingBlocks == true }
                let requestTools = imageRequest ? [] : (signed ? signedFace : (tools ?? availableTools))
                let answerOnly = tools?.isEmpty == true
                let callableNames = imageRequest ? [] : effectiveRegisteredToolNames()
                let breakdown = TokenEstimator.breakdown(messages: requestMessages, tools: requestTools,
                    historyMessageCount: stateLock.withLock { _requestReport.initialHistoryMessageCount ?? 0 })
                let estimate = breakdown.total
                stateLock.withLock {
                    _requestReport.toolNames = requestTools.map(\.name)
                    if tools == nil { _requestReport.availableToolNames = callableNames }
                    if imageRequest {
                        _requestReport.memoryIDs = []; _requestReport.memoryContents = nil
                        _requestReport.resourceContext = nil; _requestReport.mcpServers = nil
                    }
                    if tools == nil, _requestReport.mcpServers != nil {
                        _requestReport.mcpToolNames = callableNames.filter { $0.hasPrefix("mcp_") }
                    }
                    _requestReport.systemCharacters = requestMessages.filter { $0.role == .system }.reduce(0) { $0 + $1.text.count }
                    _requestReport.imageCount = requestMessages.reduce(0) { $0 + $1.images.count }
                    _requestReport.estimatedTokens = estimate
                    _requestReport.tokenEstimate = breakdown
                    _requestReport.contextTokenBudget = contextTokenBudget
                    _requestReport.compressedToolResults = requestMessages.filter {
                        ($0.role == .toolResult || $0.hostToolDiscovery == true)
                            && $0.text.contains("[Context compressed to stay within the token budget:")
                    }.count
                    if estimate <= contextTokenBudget { _requestReport.requestCount += 1 }
                }
                guard estimate <= contextTokenBudget else {
                    HubLogger.shared.warning("Dispatcher context budget exceeded: estimatedTokens=\(estimate) inputBudget=\(contextTokenBudget)")
                    throw LLMError.contextBudgetExceeded
                }
                // Resolve envelopes against the exact schemas this request presents, including
                // a frozen signed face. Publishing a schema does not grant execution authority.
                toolCatalog?.synchronize(with: requestMessages, publishedDefinitions: requestTools)
                try executionContext?.checkDeadline()
                var adjusted = config
                if answerOnly { adjusted.requestToolChoiceNone = true }
                if !answerOnly, !signed, awaitingReceipt, let name = arrangement?.requiredTool, requestTools.contains(where: { $0.name == name }) {
                    adjusted.requestForcedTool = name
                }
                if let threshold = adjusted.nativeCompactionThreshold {
                    adjusted.nativeCompactionThreshold = contextTokenBudget >= 2_000
                        ? min(threshold, max(1_000, contextTokenBudget / 2)) : nil
                }
                if let budgetLedger {
                    let flexibleOutput = !imageRequest && config.automaticOutputReserve != nil
                    if flexibleOutput, let capabilities = config.modelCapabilities {
                        adjusted = try capabilities.constrained(adjusted, inputTokens: estimate)
                    }
                    let reservation = try await budgetLedger.reserve(inputEstimate: estimate,
                        outputCap: adjusted.maxTokens, purpose: budgetPurpose, allowSmallerOutput: flexibleOutput)
                    budgetReservation = reservation
                    if flexibleOutput { adjusted.maxTokens = reservation.tokens - estimate }
                }
                let requestConfig = adjusted
                let requestDeadline = executionContext?.deadline ?? budgetLedger?.deadline
                let generationCallback: (@Sendable (StreamGenerationEvent) -> Void)?
                if onGenerationMetrics != nil {
                    generationCallback = { [weak self] event in self?.publishGenerationMetrics(event) }
                } else {
                    generationCallback = nil
                }
                let metadata = ProviderRequestMetadata(sessionID: executionContext?.sessionID, runID: executionContext?.runID ?? requestRunID,
                    parentRunID: executionContext?.parentRunID ?? ProviderRequestContext.current?.runID,
                    purpose: budgetPurpose, estimate: breakdown,
                    space: executionContext?.space ?? ProviderRequestContext.current?.space,
                    rootRunID: executionContext?.rootRunID ?? ProviderRequestContext.current?.rootRunID ?? requestRunID)
                let reply = try await ProviderRequestContext.$current.withValue(metadata) {
                return try await TaskDeadline.run(until: requestDeadline) { [self] in
                requestSentBox.set()
                if imageRequest {
                    return try await provider.generateImages(prompt: requestMessages[0].text,
                        images: requestMessages[0].images, config: config)
                }
                return try await provider.chatStream(messages: requestMessages, tools: requestTools, config: requestConfig,
                    onGenerationMetrics: generationCallback,
                    onUsage: { [weak self] usage in
                        observedUsage.record(usage)
                        self?.recordReasoningUsage(usage.reasoning)
                    }, onConfiguration: { [weak self] actual in
                        guard let self else { return }
                        let level = provider.reasoningProfile(actual).effectiveLevel(actual)
                        stateLock.withLock {
                            _requestReport.requestReasoningLevel = level
                            _requestReport.requestOutputLimit = actual.maxTokens
                        }
                    }
                ) { [weak self] delta in
                    startedBox.set()
                    visibleTextStartedBox.set()
                    if !awaitingReceipt { self?.publishDelta(delta) }
                } onReasoningDelta: { [weak self] delta in
                    // 推理增量同样已外发到 UI：必须标记「请求已开始」，
                    // 否则只有思考输出后断流会被判定为「尚未开始」而盲目重试，导致思考内容重复
                    startedBox.set()
                    self?.publishReasoningDelta(delta)
                }
                }
                }
                _ = startedBox // 保持生命周期到请求结束
                guard !answerOnly || reply.toolCalls.isEmpty else { throw LLMError.toolCallFinishMismatch }
                // A transient observation belongs to one successful provider request, never to a checkpoint.
                discardTransientObservations()
                if reply.continuation?.containsThinkingBlocks == true {
                    stateLock.withLock { if _signedToolFace == nil { _signedToolFace = requestTools } }
                }
                if let reasoning = reply.reasoning, !reasoning.isEmpty {
                    stateLock.withLock { _thoughts.append(reasoning) }
                }
                if let commentary = reply.commentary { stateLock.withLock { _thoughts.append(commentary) } }
                var usage = observedUsage.snapshot
                if usage.requests == 0 {
                    usage.requests = 1
                    usage.input = max(0, reply.promptTokens ?? 0)
                    usage.output = max(0, reply.completionTokens ?? 0)
                    usage.complete = reply.promptTokens != nil && reply.completionTokens != nil
                }
                recordTokenUsage(usage)
                if let budgetLedger, let reservation = budgetReservation {
                    await budgetLedger.settle(
                        reservation,
                        inputTokens: usage.complete ? usage.input : nil,
                        outputTokens: usage.complete ? usage.output : nil
                    )
                    budgetReservation = nil
                }
                if imageNoticePending {
                    // 提示已在剥离时发布过（流式顺序正确）；最终文本前置提示保证覆盖一致
                    let notice = Self.imageUnsupportedNotice()
                    return ChatReply(
                        text: notice + "\n\n" + reply.text,
                        toolCalls: reply.toolCalls,
                        promptTokens: reply.promptTokens,
                        completionTokens: reply.completionTokens, finishReason: reply.finishReason,
                        reasoning: reply.reasoning, textUsedReasoningBackfill: reply.textUsedReasoningBackfill,
                        usage: reply.usage, continuation: reply.continuation, generatedImages: reply.generatedImages,
                        commentary: reply.commentary
                    )
                }
                if !reply.wantsToolCall, let origin = conversationOrigin {
                    let pinned = stateLock.withLock { _pinnedUserDigest }
                    let turn = ProviderTurnHistory(origin: origin, request: requestMessages, pinnedUserDigest: pinned,
                                                   tools: requestTools, reply: reply)
                    stateLock.withLock { _completedProviderTurn = turn }
                }
                return reply
            } catch {
                let usage = observedUsage.snapshot
                if usage.requests > 0 { recordTokenUsage(usage) }
                if requestSentBox.isSet { stateLock.withLock { _usageComplete = false } }
                if let budgetLedger, let reservation = budgetReservation {
                    let rejected: Bool
                    switch error {
                    case LLMError.networkError(let status, _): rejected = (400...499).contains(status)
                    case LLMError.invalidAPIKey, LLMError.imageUnsupported, LLMError.rateLimited,
                         LLMError.unsupportedParameter: rejected = true
                    default: rejected = false
                    }
                    if startedBox.isSet || (usage.requests > 0 && !rejected) || (imageRequest && requestSentBox.isSet && !rejected) {
                        await budgetLedger.settle(reservation,
                            inputTokens: usage.requests > 0 && usage.complete ? usage.input : nil,
                            outputTokens: usage.requests > 0 && usage.complete ? usage.output : nil)
                    } else { await budgetLedger.cancel(reservation) }
                    budgetReservation = nil
                }
                if case LLMError.imageUnsupported = error { onImagesUnsupported?() }
                // 图片不支持：永久剥离后立即重试（不占退避次数；400 在流式开始前到达）
                if case LLMError.imageUnsupported = error,
                   !imageNoticePending, !startedBox.isSet, messages.contains(where: { !$0.images.isEmpty }) {
                    HubLogger.shared.info("Model does not support images; stripping them from engine messages")
                    var stripped = messages
                    for index in stripped.indices where !stripped[index].images.isEmpty {
                        stripped[index].images = []
                        stripped[index].text += "\n[Host notice] The endpoint rejected visual input. No images from this message are visible. "
                            + "Use a permitted OCR tool on a supplied image file for text if available; for desktop windows request computer_screenshot again for redacted OCR with logical coordinates. Do not infer a failed file import or claim to have seen any frames."
                    }
                    messages = stripped
                    imageNoticePending = true
                    publishDelta(Self.imageUnsupportedNotice() + "\n\n")
                    continue
                }
                let retryable = imageRequest ? Self.isRetryableImageRejection(error) : Self.isRetryable(error)
                let allowRetryAfterSilentReasoning = !visibleTextStartedBox.isSet
                    && self.onReasoningDelta == nil
                    && Self.isTransientEmptyModelOutputError(error)
                guard attempt < 3, (!startedBox.isSet || allowRetryAfterSilentReasoning), retryable else { throw error }
                let delay = UInt64(pow(2.0, Double(attempt))) * 500_000_000 // 1s, 2s
                HubLogger.shared.info("Dispatcher model request failed (attempt \(attempt)), retrying: \(HubLogger.safeErrorSummary(error))")
                try? await Task.sleep(nanoseconds: delay)
            }
        }
    }

    private func recordTokenUsage(_ usage: ProviderAttemptUsage.Snapshot) {
        stateLock.withLock {
            _usageReplies += usage.requests
            _usageComplete = _usageComplete && usage.complete
            _totalInputTokens += usage.input
            _totalOutputTokens += usage.output
            _totalTokens += usage.input + usage.output
        }
    }

    /// A disconnected generation has an unknown outcome. Only a received HTTP
    /// rejection can authorize another image request without duplicating work.
    static func isRetryableImageRejection(_ error: Error) -> Bool {
        guard case LLMError.networkError(let status, _) = error else { return false }
        return status == 429 || status == 503
    }

    /// 图片被剥离时的确定性本地化提示（读 UI 层语言设置；system 时按系统首选语言解析）
    private static func imageUnsupportedNotice() -> String {
        switch uiLanguageCode() {
        case "zh-Hans":
            return "⚠️ 当前模型不支持图像输入，图片已被移除，以下回复仅基于文字内容。"
        case "zh-Hant":
            return "⚠️ 目前模型不支援影像輸入，圖片已被移除，以下回覆僅基於文字內容。"
        case "es": return "⚠️ Este modelo admite texto. La respuesta se basa en el texto del mensaje."
        case "fr": return "⚠️ Ce modèle accepte le texte. La réponse se base sur le texte du message."
        case "ar": return "⚠️ يدعم هذا النموذج النص. تستند الإجابة إلى نص الرسالة."
        case "ru": return "⚠️ Эта модель принимает текст. Ответ основан на тексте сообщения."
        default:
            return "⚠️ The current model does not support image input. The attached image(s) were removed; the reply below is based on text only."
        }
    }

    /// 回答被截断且续写未完成时的确定性本地化提示（追加在正文尾部，避免"写到一半无交代"）
    static func truncatedNotice() -> String {
        switch uiLanguageCode() {
        case "zh-Hans":
            return "⚠️ 输出已达到单次回复上限并被截断，续写未能补全。可提高设置中的「单次回复上限」，或直接说「继续」。"
        case "zh-Hant":
            return "⚠️ 輸出已達單次回覆上限而被截斷，續寫未能補齊。可提高設定中的「單次回覆上限」，或直接說「繼續」。"
        case "es": return "⚠️ Se alcanzó el límite de la respuesta. Aumenta el límite en Ajustes o escribe «continúa»."
        case "fr": return "⚠️ La limite de réponse est atteinte. Augmentez-la dans les réglages ou écrivez «continuer»."
        case "ar": return "⚠️ وصلت الإجابة إلى الحد الأقصى. ارفع الحد في الإعدادات أو اكتب «تابع»."
        case "ru": return "⚠️ Достигнут лимит ответа. Увеличьте его в настройках или напишите «продолжай»."
        default:
            return "⚠️ The output hit the per-response token limit and was cut off; continuation did not complete. Raise \"Max tokens per response\" in Settings, or just say \"continue\"."
        }
    }

    /// UI 语言代码（读 App 语言设置；system 时按系统首选语言解析）。
    /// 引擎侧面向用户的确定性文案（警告/提示）据此选择语言
    private static func uiLanguageCode() -> String {
        let raw = UserDefaults.standard.string(forKey: "agroom.language") ?? "system"
        switch raw {
        case "zh-Hans", "zh-Hant", "en", "es", "fr", "ar", "ru":
            return raw
        default:
            for preferred in Locale.preferredLanguages {
                if preferred.hasPrefix("zh-Hant") || preferred.hasPrefix("zh-TW") || preferred.hasPrefix("zh-HK") || preferred.hasPrefix("zh-MO") { return "zh-Hant" }
                if preferred.hasPrefix("zh") { return "zh-Hans" }
                let code = String(preferred.split(separator: "-").first ?? "")
                if ["en", "es", "fr", "ar", "ru"].contains(code) { return code }
            }
            return "en"
        }
    }

    /// 流式开始标记（Sendable 闭包安全捕获）
    private final class StreamStartedBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// 可重试错误判定：**按错误类型与错误码判定，不依赖本地化文案**。
    ///
    /// 旧实现用 `localizedDescription` 匹配英文关键词（"network"/"connection"/"offline"…），
    /// 但断网时 `session.bytes(for:)` 抛的是未包装的 `URLError`，其描述跟随系统语言——
    /// 中文 macOS 下为「似乎已断开与互联网的连接。」，不含任何被匹配的关键词，
    /// 导致指数退避对网络层故障**静默失效**（一次即抛给用户）。
    /// 现改为：URLError 按 code 判定、LLMError 按 case 判定，文本匹配仅作为未知错误的兜底。
    /// internal（非 private）：失败路径必须可测，见 RetryClassificationTests
    static func isRetryable(_ error: Error) -> Bool {
        // 1) Foundation 网络层：按 URLError.Code 判定（与系统语言无关）
        if let urlError = error as? URLError {
            return isRetryableURLError(urlError.code)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            // URLError.Code 是非穷举 struct，init(rawValue:) 不会失败；未知码由白名单判为不可重试
            return isRetryableURLError(URLError.Code(rawValue: nsError.code))
        }

        // 2) 协议层：按 LLMError case 判定（429/5xx/流式静默可重试，4xx 与配置类不重试）
        if let llmError = error as? LLMError {
            switch llmError {
            case .rateLimited:
                return true
            case .networkError(let statusCode, _):
                // -1（非法响应）与 4xx 重试无意义；429 限流与 5xx 服务端故障值得退避重试
                return statusCode == 429 || (500...599).contains(statusCode)
            case .streamStalled:
                // 连接静默死亡：增量尚未外发时重试是正解（已开始流式由 startedBox 另行拦截）
                return true
            case .streamIncomplete:
                // 协议完成前 EOF：尚无增量外发时重试是正解；已外发由 startedBox 拦截，不盲目重试
                return true
            case .providerUnavailable, .invalidAPIKey, .configurationError, .invalidToolSchema, .unsupportedParameter,
                 .imageUnsupported, .responseTooLarge, .contextBudgetExceeded, .requestRecordingFailed, .responseParsingFailed, .balanceUnsupported,
                 .unparsedToolCall, .reasoningOnlyResponse, .toolCallFinishMismatch:
                return false
            }
        }

        // 3) 未知错误类型（提供方自定义 Error）：保留关键词兜底，不再作为主判据
        let text = error.localizedDescription.lowercased()
        if text.contains("api key") || text.contains("unauthorized") || text.contains("401")
            || text.contains("forbidden") || text.contains("403") || text.contains("not found")
            || text.contains("404") || text.contains("invalid request") || text.contains("400") {
            return false
        }
        return text.contains("429") || text.contains("rate limit")
            || text.contains("500") || text.contains("502") || text.contains("503")
            || text.contains("504") || text.contains("server error")
            || text.contains("timeout") || text.contains("timed out")
            || text.contains("network") || text.contains("connection")
            || text.contains("offline") || text.contains("resume")
    }

    /// 服务端明确以空输出错误中止（无正文且无工具调用）且提示重试；用于允许无前台思考流消费者的 Worker 安全退避重试。
    private static func isTransientEmptyModelOutputError(_ error: Error) -> Bool {
        guard case let LLMError.networkError(statusCode, message) = error, statusCode == 500 else { return false }
        let lower = message.lowercased()
        return lower.contains("model output must contain either output text or tool calls")
            || (lower.contains("model output error") && lower.contains("try again"))
    }

    /// 可重试的 URLError 错误码：断网、连接丢失、超时、DNS、主机不可达、TLS 握手瞬时失败。
    /// 鉴权类、证书不受信（配置问题）与用户取消类错误重试无意义，不在此列。
    private static func isRetryableURLError(_ code: URLError.Code) -> Bool {
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .timedOut,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .internationalRoamingOff, .callIsActive, .dataNotAllowed,
             .secureConnectionFailed, .httpTooManyRedirects,
             .resourceUnavailable, .cannotLoadFromNetwork:
            return true
        default:
            return false
        }
    }
}
