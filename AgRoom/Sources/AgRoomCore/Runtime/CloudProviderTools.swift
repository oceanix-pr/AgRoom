import Foundation

// MARK: - Observed generation speed

public struct TokenGenerationRate: Sendable, Equatable {
    public let outputTokens: Int
    public let seconds: Double
    public let isEstimated: Bool
    public var tokensPerSecond: Double { Double(outputTokens) / seconds }
}

public struct StreamGenerationEvent: Sendable {
    public enum Phase: Sendable { case started, streaming, finished }
    public let requestID: UUID
    public let phase: Phase
    public let estimatedOutputTokens: Int
    public let reportedOutputTokens: Int?
    public let seconds: Double
    public let samples: Int

    var rate: TokenGenerationRate? {
        let tokens = reportedOutputTokens ?? estimatedOutputTokens
        // A single buffered packet has no measurable generation interval.
        guard samples > 1, seconds >= 0.1, seconds.isFinite, tokens > 0 else { return nil }
        return TokenGenerationRate(outputTokens: tokens, seconds: seconds, isEstimated: reportedOutputTokens == nil)
    }
}

public struct GenerationMetricsSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let current: TokenGenerationRate?
    public let average: TokenGenerationRate?
}

/// Owned by the engine's state lock. The published snapshot includes the running
/// aggregate, so an out-of-order MainActor delivery cannot lose an earlier request.
struct GenerationMetricsAccumulator {
    private var revision: UInt64 = 0
    private var tokens = 0
    private var seconds = 0.0
    private var estimated = false
    private var finishedRequests: Set<UUID> = []
    private var current: TokenGenerationRate?

    var snapshot: GenerationMetricsSnapshot {
        GenerationMetricsSnapshot(revision: revision, current: current,
            average: seconds > 0 ? TokenGenerationRate(outputTokens: tokens, seconds: seconds, isEstimated: estimated) : nil)
    }

    mutating func accept(_ event: StreamGenerationEvent) {
        revision &+= 1
        switch event.phase {
        case .started: current = nil
        case .streaming: current = event.rate
        case .finished:
            current = nil
            guard finishedRequests.insert(event.requestID).inserted, let rate = event.rate else { return }
            tokens += rate.outputTokens
            seconds += rate.seconds
            estimated = estimated || rate.isEstimated
        }
    }
}

/// One tracker per actual HTTP attempt. Only scalar counts and monotonic times
/// are retained; callbacks run outside the lock and UI updates are throttled.
final class StreamGenerationTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let requestID = UUID()
    private let onMetrics: @Sendable (StreamGenerationEvent) -> Void
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    private var lastPublished: ContinuousClock.Instant?
    private var ascii = 0
    private var wide = 0
    private var samples = 0
    private var finished = false

    init(onMetrics: @escaping @Sendable (StreamGenerationEvent) -> Void) {
        self.onMetrics = onMetrics
        onMetrics(StreamGenerationEvent(requestID: requestID, phase: .started,
            estimatedOutputTokens: 0, reportedOutputTokens: nil, seconds: 0, samples: 0))
    }

    func observe(_ text: String, at now: ContinuousClock.Instant = .now) {
        guard !text.isEmpty else { return }
        var addedASCII = 0, addedWide = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII { addedASCII += 1 } else { addedWide += 1 }
        }
        let event: StreamGenerationEvent? = lock.withLock {
            guard !finished else { return nil }
            ascii += addedASCII; wide += addedWide; samples += 1
            if first == nil { first = now }
            last = now
            if let published = lastPublished, published.duration(to: now) < .milliseconds(500) { return nil }
            lastPublished = now
            return makeEvent(.streaming, outputTokens: nil)
        }
        if let event { onMetrics(event) }
    }

    func finish(outputTokens: Int?) {
        let event: StreamGenerationEvent? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            return makeEvent(.finished, outputTokens: outputTokens)
        }
        if let event { onMetrics(event) }
    }

    private func makeEvent(_ phase: StreamGenerationEvent.Phase, outputTokens: Int?) -> StreamGenerationEvent {
        let elapsed = first.flatMap { start in last.map { start.duration(to: $0).components } }
        let seconds = elapsed.map { Double($0.seconds) + Double($0.attoseconds) / 1e18 } ?? 0
        // Match TokenEstimator without rounding every SSE fragment separately.
        return StreamGenerationEvent(requestID: requestID, phase: phase, estimatedOutputTokens: ascii / 4 + wide,
            reportedOutputTokens: outputTokens, seconds: seconds, samples: samples)
    }
}

// MARK: - Engine Message Types

/// Provider-owned continuation data. Never display as answer text or modify live signed blocks.
public struct EngineContinuation: Codable, Sendable, Equatable {
    public let reasoningContent: String?
    public let alternateReasoning: String?
    /// Ordered Anthropic content blocks, including opaque signatures and redacted thinking.
    public let anthropicBlocksJSON: String?

    /// Ordered Responses output, including encrypted reasoning and function call IDs.
    public let responsesItemsJSON: String?

    public init(reasoningContent: String? = nil, anthropicBlocksJSON: String? = nil, responsesItemsJSON: String? = nil,
                alternateReasoning: String? = nil) {
        self.reasoningContent = reasoningContent
        self.alternateReasoning = alternateReasoning
        self.anthropicBlocksJSON = anthropicBlocksJSON
        self.responsesItemsJSON = responsesItemsJSON
    }

    var containsThinkingBlocks: Bool {
        if let raw = responsesItemsJSON {
            guard let items = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]] else { return true }
            if items.contains(where: { ["reasoning", "compaction"].contains($0["type"] as? String ?? "") }) { return true }
        }
        guard let raw = anthropicBlocksJSON else { return false }
        guard let blocks = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]] else { return true }
        return blocks.contains { ["thinking", "redacted_thinking"].contains($0["type"] as? String ?? "") }
    }
}

/// 调度引擎会话消息（协议无关，由 CloudProvider 翻译为各家格式）
public struct EngineMessage: Sendable {
    public enum Role: Sendable {
        case system
        case user
        case assistant
        case toolResult
    }

    public let role: Role
    public var text: String
    /// assistant 消息携带的工具调用
    public var toolCalls: [ToolCallRaw]
    /// toolResult 消息对应的调用 id
    public var toolCallId: String?
    /// 本轮用户图片或只读工具的图像结果。历史回放不内联二进制内容。
    public var images: [EngineImage]
    public var continuation: EngineContinuation?
    // Local history metadata only. Wire adapters and handoff snapshots use explicit fields.
    public internal(set) var chatMessageID: UUID?
    var historyTurn: ProviderTurnHistory?
    var historyEvidence: String?
    var displayedMailReferences: DisplayedMailReferences?
    /// Host-authored catalog receipt. Wire content alone cannot set this local provenance marker.
    var hostToolDiscovery: Bool?
    var discoveryRetry: DiscoveryRetry?

    var wireText: String {
        guard let retry = discoveryRetry else { return text }
        return retry.metadata + "\n\n[Original user task] Complete the following original request using the evidence already gathered.\n" + text
    }

    public init(role: Role, text: String, toolCalls: [ToolCallRaw] = [], toolCallId: String? = nil, images: [EngineImage] = [], continuation: EngineContinuation? = nil) {
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.images = images
        self.continuation = continuation
    }
}

/// Stored locally with the real request. Only metadata and the original user input go on the wire.
struct DiscoveryRetry: Codable, Sendable, Equatable {
    let metadata: String
    let candidate: String?
    let priorTraceCount: Int
}

/// 多模态图片输入（原始字节 + MIME 类型；序列化时按协议转 base64/data-URI）
public struct EngineImage: Sendable {
    var transientObservation = false
    public let data: Data
    public let mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// 一次工具调用（参数以 JSON 字符串传递，避免 [String: Any] 的 Sendable 问题）
public struct ToolCallRaw: Sendable, Equatable {
    var isInteraction: Bool { name.hasPrefix("browser_") || name.hasPrefix("computer_") }
    var traceArguments: String { isInteraction ? "{}" : argumentsJSON }
    public let id: String
    public let name: String
    public let argumentsJSON: String

    public init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

/// 工具定义（JSON Schema 以字符串传递）
public struct ToolDefinition: Codable, Sendable, Equatable {
    public let name: String
    public let description: String
    /// JSON Schema object，如 {"type":"object","properties":{...},"required":[...]}
    public let parametersSchemaJSON: String

    public init(name: String, description: String, parametersSchemaJSON: String) {
        self.name = name
        self.description = description
        self.parametersSchemaJSON = parametersSchemaJSON
    }
}

/// 一轮对话回复：正文 + 推理文本 + 可能的工具调用请求 + 结束原因 + token 用量（均可选）。
/// 正文与推理文本必须分开保留：推理是模型的内部计划，不能当作最终回答。
public struct ChatReply: Sendable {
    public let text: String
    public let commentary: String?
    /// 推理 / 思考文本（reasoning_content / thinking 块）；与正文分开保留
    public let reasoning: String?
    /// text 是否由推理文本回填而来（正文原本为空）。带工具的执行请求据此识别
    /// 「只有推理、没有正文与工具调用」的未完成步骤，而不是把内部计划当真回答。
    public let textUsedReasoningBackfill: Bool
    public let toolCalls: [ToolCallRaw]
    /// 提示词 token 数（OpenAI prompt_tokens / Anthropic input_tokens）
    public let promptTokens: Int?
    /// 补全 token 数（OpenAI completion_tokens / Anthropic output_tokens）
    public let completionTokens: Int?
    public let usage: ProviderTokenUsage
    /// 结束原因（OpenAI finish_reason / Anthropic stop_reason）：length/max_tokens = 输出被截断
    public let finishReason: String?
    public let continuation: EngineContinuation?

    /// Inline image results are kept out of model text and tool arguments.
    public let generatedImages: [EngineImage]

    public var wantsToolCall: Bool { !toolCalls.isEmpty }
    /// 输出是否因 token 上限被截断
    public var isTruncated: Bool {
        ["length", "max_tokens"].contains(finishReason ?? "")
    }

    /// 只有推理、没有正文与工具调用（正文为空或由推理回填）
    public var isReasoningOnly: Bool {
        toolCalls.isEmpty
            && (text.isEmpty || textUsedReasoningBackfill)
            && (!(reasoning ?? "").isEmpty || continuation?.containsThinkingBlocks == true)
    }

    /// 协议不一致：结束原因声明了工具调用，但实际没有解析到任何工具调用
    public var hasToolCallFinishMismatch: Bool {
        ["tool_calls", "tool_use"].contains(finishReason ?? "") && toolCalls.isEmpty
    }

    public init(
        text: String,
        toolCalls: [ToolCallRaw],
        promptTokens: Int? = nil,
        completionTokens: Int? = nil,
        finishReason: String? = nil,
        reasoning: String? = nil,
        textUsedReasoningBackfill: Bool = false,
        usage: ProviderTokenUsage? = nil,
        continuation: EngineContinuation? = nil,
        generatedImages: [EngineImage] = [],
        commentary: String? = nil
    ) {
        self.text = text
        self.reasoning = reasoning
        self.textUsedReasoningBackfill = textUsedReasoningBackfill
        self.toolCalls = toolCalls
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.usage = usage ?? .init(input: promptTokens, output: completionTokens)
        self.finishReason = finishReason
        self.continuation = continuation
        self.generatedImages = generatedImages
        self.commentary = commentary
    }
}

private extension Character {
    // Swift 把 CRLF 视为一个扩展字素，不能按两个 Character 删除。
    var isToolMarkupNewline: Bool { self == "\n" || self == "\r\n" }
}

/// 检测模型把工具调用当正文输出的残缺标记。
/// 只在“本次请求带了工具、但提供方没有返回任何 tool_calls”时使用；
/// 跳过 Markdown 代码块，避免把正常的 XML 示例误判为未执行工具。
enum ToolCallMarkupDetector {
    static func containsUnparsedToolCall(_ text: String) -> Bool {
        let body = strippingFencedCodeBlocks(text)
        let hasOpenToolCall = body.contains("<tool_call>")
        let hasToolCall = hasOpenToolCall || body.contains("<tool_call") || body.contains("</tool_call>")
        let hasFunction = body.contains("<function=") || body.contains("</function>")
        let hasParameter = body.contains("<parameter=") || body.contains("</parameter>")
        if hasOpenToolCall && body.contains("</tool_call>") { return true }
        if hasToolCall && (hasFunction || hasParameter) { return true }
        return hasFunction && hasParameter
    }

    static func strippingFencedCodeBlocks(_ text: String) -> String {
        var output: [String] = []
        var inFence = false
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isToolMarkupNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence { output.append(String(line)) }
        }
        return output.joined(separator: "\n")
    }
}

/// 兼容本地推理引擎（MLX / Ollama / llama.cpp / LM Studio 等）未配置服务端 tool parser 时，
/// 模型直接将 `<tool_call>...</tool_call>` 输出在正文中的场景。
/// 支持两种主流模板：
/// 1. Qwen3-Coder / Qwen3.5 / Qwen4 XML：`<tool_call><function=NAME><parameter=KEY>VALUE</parameter></function></tool_call>`
/// 2. Qwen2.5 / Qwen3 / Hermes JSON：`<tool_call>{"name": "NAME", "arguments": {...}}</tool_call>`
/// 严格 fail-closed：跳过 Markdown 代码块、工具名必须命中本次请求的白名单、若存在残缺/未知调用则返回 nil 交由上层抛 `.unparsedToolCall`。
enum ToolCallMarkupParser {
    struct ParsedReply: Sendable {
        let cleanedText: String
        let calls: [ToolCallRaw]
    }

    private static let openTag = "<tool_call>"
    private static let closeTag = "</tool_call>"
    private static let functionOpenPrefix = "<function="
    private static let functionCloseTag = "</function>"

    static func parse(text: String, requestedTools: [ToolDefinition]) throws -> ParsedReply? {
        guard !requestedTools.isEmpty,
              (text.contains(openTag) || text.contains(functionOpenPrefix)) else { return nil }
        var toolsByName: [String: ToolDefinition] = [:]
        toolsByName.reserveCapacity(requestedTools.count)
        for tool in requestedTools {
            toolsByName[tool.name] = tool
        }

        var cleaned = ""
        var calls: [ToolCallRaw] = []
        var cursor = text.startIndex
        var inFence = false
        var atLineStart = true

        while cursor < text.endIndex {
            let newline = text[cursor...].firstIndex(where: \.isToolMarkupNewline)
            let line = text[cursor..<(newline ?? text.endIndex)]
            let nextLine = newline.map { text.index(after: $0) } ?? text.endIndex
            let fence = atLineStart && line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            if fence { inFence.toggle() }
            if fence || inFence {
                cleaned += text[cursor..<nextLine]
                cursor = nextLine
                atLineStart = true
                continue
            }

            if text[cursor...].hasPrefix(openTag) {
                let bodyStart = text.index(cursor, offsetBy: openTag.count)
                guard let closeRange = text[bodyStart...].range(of: closeTag) else {
                    // 未闭合的 `<tool_call>`：fail-closed，不静默放行
                    return nil
                }
                let body = String(text[bodyStart..<closeRange.lowerBound])
                guard let blockCalls = try parseBlock(body, toolsByName: toolsByName, baseIndex: calls.count),
                      !blockCalls.isEmpty else {
                    return nil
                }
                calls.append(contentsOf: blockCalls)
                if calls.count > LLMResponseLimits.toolCalls {
                    throw LLMError.responseTooLarge
                }
                cursor = closeRange.upperBound
                atLineStart = false
                continue
            }

            if text[cursor...].hasPrefix(functionOpenPrefix) {
                guard let fnCloseRange = text[cursor...].range(of: functionCloseTag) else {
                    return nil
                }
                let block = String(text[cursor..<fnCloseRange.upperBound])
                guard let blockCalls = try parseXMLFunctions(block, toolsByName: toolsByName, baseIndex: calls.count),
                      !blockCalls.isEmpty else {
                    return nil
                }
                calls.append(contentsOf: blockCalls)
                if calls.count > LLMResponseLimits.toolCalls {
                    throw LLMError.responseTooLarge
                }
                var nextCursor = fnCloseRange.upperBound
                // 兼容服务端半解析吞掉 `<tool_call>` 却残留闭合 `</tool_call>` 的场景
                var probe = nextCursor
                skipWhitespace(in: text, cursor: &probe)
                if probe < text.endIndex, text[probe...].hasPrefix(closeTag) {
                    nextCursor = text.index(probe, offsetBy: closeTag.count)
                }
                cursor = nextCursor
                atLineStart = false
                continue
            }

            // 推进到下一个 `<tool_call>` / `<function=` 或下一行起点，保持行首围栏判断准确
            let nextOpen = line.range(of: openTag)?.lowerBound ?? line.endIndex
            let nextFunction = line.range(of: functionOpenPrefix)?.lowerBound ?? line.endIndex
            let nextMarker = min(nextOpen, nextFunction)
            if nextMarker < line.endIndex {
                cleaned += text[cursor..<nextMarker]
                cursor = nextMarker
                atLineStart = false
            } else {
                cleaned += text[cursor..<nextLine]
                cursor = nextLine
                atLineStart = true
            }
        }

        guard !calls.isEmpty else { return nil }
        let trimmedText = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        // 若移除合法块后正文中仍残留未闭合/孤立的工具调用标签，整体按 fail-closed 失败
        guard !ToolCallMarkupDetector.containsUnparsedToolCall(trimmedText) else { return nil }
        return ParsedReply(cleanedText: trimmedText, calls: calls)
    }

    /// 返回脱敏的失败诊断原因（不记录参数值与用户正文），用于日志定位本地模型工具模板问题。
    static func diagnoseFailure(text: String, requestedTools: [ToolDefinition]) -> String {
        let body = ToolCallMarkupDetector.strippingFencedCodeBlocks(text)
        if body.contains(openTag) && !body.contains(closeTag) { return "unclosed_tool_call" }
        if body.contains(functionOpenPrefix) && !body.contains(functionCloseTag) { return "unclosed_function" }
        if body.contains("<parameter=") && !body.contains("</parameter>") { return "unclosed_parameter" }
        let allowed = Set(requestedTools.map(\.name))
        var unknownNames: [String] = []
        var search = body.startIndex
        while let range = body[search...].range(of: functionOpenPrefix) {
            let nameStart = range.upperBound
            guard let nameEnd = body[nameStart...].firstIndex(of: ">") else { return "malformed_function_tag" }
            let name = body[nameStart..<nameEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !allowed.contains(name) {
                let safe = String(name.prefix(48).map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." ? $0 : "?" })
                if !unknownNames.contains(safe) { unknownNames.append(safe) }
            }
            search = body.index(after: nameEnd)
        }
        if !unknownNames.isEmpty {
            return "unknown_tool(\(unknownNames.prefix(3).joined(separator: ",")))"
        }
        if let openRange = body.range(of: openTag),
           let closeRange = body[openRange.upperBound...].range(of: closeTag) {
            let inner = body[openRange.upperBound..<closeRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.isEmpty { return "empty_tool_call_block" }
            if inner.hasPrefix("{") || inner.hasPrefix("[") {
                guard let data = inner.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) else {
                    return "invalid_json_call"
                }
                if let dict = json as? [String: Any], let name = dict["name"] as? String, !allowed.contains(name) {
                    let safe = String(name.prefix(48).map { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." ? $0 : "?" })
                    return "unknown_json_tool(\(safe))"
                }
                return "invalid_json_call_schema"
            }
        }
        return "dangling_or_malformed_markup"
    }

    private static func parseBlock(
        _ body: String,
        toolsByName: [String: ToolDefinition],
        baseIndex: Int
    ) throws -> [ToolCallRaw]? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("<function=") {
            return try parseXMLFunctions(trimmed, toolsByName: toolsByName, baseIndex: baseIndex)
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return try parseJSONCalls(trimmed, toolsByName: toolsByName, baseIndex: baseIndex)
        }
        return nil
    }

    private static func parseXMLFunctions(
        _ body: String,
        toolsByName: [String: ToolDefinition],
        baseIndex: Int
    ) throws -> [ToolCallRaw]? {
        let fnPrefix = "<function="
        let fnClose = "</function>"
        let paramPrefix = "<parameter="
        let paramClose = "</parameter>"

        var calls: [ToolCallRaw] = []
        var cursor = body.startIndex

        while cursor < body.endIndex {
            skipWhitespace(in: body, cursor: &cursor)
            guard cursor < body.endIndex else { break }
            guard body[cursor...].hasPrefix(fnPrefix) else { return nil }
            let nameStart = body.index(cursor, offsetBy: fnPrefix.count)
            guard let nameEnd = body[nameStart...].firstIndex(of: ">") else { return nil }
            let name = body[nameStart..<nameEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, let tool = toolsByName[name] else { return nil }

            let expectedTypes = propertyTypes(for: tool)
            var arguments: [String: Any] = [:]
            cursor = body.index(after: nameEnd)

            var closedFunction = false
            while cursor < body.endIndex {
                skipWhitespace(in: body, cursor: &cursor)
                guard cursor < body.endIndex else { break }
                if body[cursor...].hasPrefix(fnClose) {
                    cursor = body.index(cursor, offsetBy: fnClose.count)
                    closedFunction = true
                    break
                }
                guard body[cursor...].hasPrefix(paramPrefix) else { return nil }
                let paramNameStart = body.index(cursor, offsetBy: paramPrefix.count)
                guard let paramNameEnd = body[paramNameStart...].firstIndex(of: ">") else { return nil }
                let paramName = body[paramNameStart..<paramNameEnd].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !paramName.isEmpty else { return nil }
                let valueStart = body.index(after: paramNameEnd)
                guard let paramCloseRange = body[valueStart...].range(of: paramClose) else { return nil }
                let rawValue = stripSingleEdgeNewlines(String(body[valueStart..<paramCloseRange.lowerBound]))
                arguments[paramName] = coerceParameterValue(rawValue, expectedTypes: expectedTypes[paramName])
                cursor = paramCloseRange.upperBound
            }

            guard closedFunction else { return nil }
            let data = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
            guard let argumentsJSON = String(data: data, encoding: .utf8) else { return nil }
            try LLMResponseLimits.check(argumentsJSON, limit: LLMResponseLimits.argumentBytes)
            let callIndex = baseIndex + calls.count + 1
            calls.append(ToolCallRaw(
                id: "call_local_\(callIndex)_\(UUID().uuidString.prefix(8))",
                name: name,
                argumentsJSON: argumentsJSON
            ))
        }

        return calls.isEmpty ? nil : calls
    }

    private static func parseJSONCalls(
        _ body: String,
        toolsByName: [String: ToolDefinition],
        baseIndex: Int
    ) throws -> [ToolCallRaw]? {
        guard let data = body.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let objects: [[String: Any]]
        if let single = raw as? [String: Any] {
            objects = [single]
        } else if let array = raw as? [[String: Any]] {
            objects = array
        } else {
            return nil
        }

        var calls: [ToolCallRaw] = []
        for obj in objects {
            guard let rawName = obj["name"] as? String else { return nil }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, toolsByName[name] != nil else { return nil }

            let rawArgs = obj["arguments"] ?? obj["parameters"]
            let argumentsJSON: String
            if rawArgs == nil || rawArgs is NSNull {
                argumentsJSON = "{}"
            } else if let dict = rawArgs as? [String: Any] {
                let encoded = try JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
                guard let text = String(data: encoded, encoding: .utf8) else { return nil }
                argumentsJSON = text
            } else if let text = rawArgs as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    argumentsJSON = "{}"
                } else {
                    guard let argData = trimmed.data(using: .utf8),
                          (try? JSONSerialization.jsonObject(with: argData)) != nil else {
                        return nil
                    }
                    argumentsJSON = trimmed
                }
            } else {
                return nil
            }

            try LLMResponseLimits.check(argumentsJSON, limit: LLMResponseLimits.argumentBytes)
            let callIndex = baseIndex + calls.count + 1
            let explicitID = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let callID = (explicitID?.isEmpty == false) ? explicitID! : "call_local_\(callIndex)_\(UUID().uuidString.prefix(8))"
            calls.append(ToolCallRaw(id: callID, name: name, argumentsJSON: argumentsJSON))
        }

        return calls.isEmpty ? nil : calls
    }

    private static func skipWhitespace(in text: String, cursor: inout String.Index) {
        while cursor < text.endIndex, text[cursor].isWhitespace {
            cursor = text.index(after: cursor)
        }
    }

    /// XML 模板通常在 `<parameter=k>\nvalue\n</parameter>` 首尾各放一个排版换行；
    /// 仅剥离至多一个首换行与一个尾换行，保留多行代码或文本内部的真实换行。
    private static func stripSingleEdgeNewlines(_ value: String) -> String {
        var result = value[...]
        if result.first?.isToolMarkupNewline == true { result.removeFirst() }
        if result.last?.isToolMarkupNewline == true { result.removeLast() }
        return String(result)
    }

    private static func propertyTypes(for tool: ToolDefinition) -> [String: Set<String>] {
        guard let data = tool.parametersSchemaJSON.data(using: .utf8),
              let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let properties = schema["properties"] as? [String: [String: Any]] else {
            return [:]
        }
        var result: [String: Set<String>] = [:]
        for (key, prop) in properties {
            var types: Set<String> = []
            if let single = prop["type"] as? String {
                types.insert(single)
            } else if let list = prop["type"] as? [String] {
                types.formUnion(list)
            }
            if !types.isEmpty { result[key] = types }
        }
        return result
    }

    private static func coerceParameterValue(_ raw: String, expectedTypes: Set<String>?) -> Any {
        guard let expectedTypes, !expectedTypes.isEmpty else { return raw }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if expectedTypes.contains("null"), trimmed == "null" {
            return NSNull()
        }
        if expectedTypes.contains("boolean") {
            if trimmed.lowercased() == "true" { return true }
            if trimmed.lowercased() == "false" { return false }
        }
        if expectedTypes.contains("integer"), let intValue = Int(trimmed) {
            return intValue
        }
        if expectedTypes.contains("number") {
            if let intValue = Int(trimmed) { return intValue }
            if let doubleValue = Double(trimmed), doubleValue.isFinite { return doubleValue }
        }
        if expectedTypes.contains("array") || expectedTypes.contains("object"),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            if expectedTypes.contains("array"), parsed is [Any] { return parsed }
            if expectedTypes.contains("object"), parsed is [String: Any] { return parsed }
        }
        return raw
    }
}

/// 流式正文过滤器：在请求携带工具时，拦截模型以纯文本吐出的 `<tool_call>...</tool_call>`，
/// 避免原始 XML/JSON 标记刷到聊天气泡里；同时保留 Markdown 代码块里的示例与普通正文。
struct ToolCallStreamFilter: Sendable {
    private enum ActiveMarkup: Sendable { case toolCall, bareFunction }

    private static let openTag = "<tool_call>"
    private static let closeTag = "</tool_call>"
    private static let functionOpenPrefix = "<function="
    private static let functionCloseTag = "</function>"

    private var pending = ""
    private var activeMarkup: ActiveMarkup?
    private var consumeTrailingToolCallClose = false
    private var skipMarkupNewline = false
    private var inFence = false
    private var atLineStart = true

    mutating func consume(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        // 只跨分片保留尚不能判定的后缀。消费长回复时移动切片起点，避免逐行搬移剩余正文。
        var buffer = chunk[...]
        if !pending.isEmpty {
            pending += chunk
            buffer = pending[...]
            pending = ""
        }
        var output = ""
        while !buffer.isEmpty {
            if let markup = activeMarkup {
                let endTag = markup == .toolCall ? Self.closeTag : Self.functionCloseTag
                guard let close = buffer.range(of: endTag) else {
                    buffer = buffer.suffix(Self.trailingPrefixLength(of: buffer, matching: endTag))
                    break
                }
                buffer = buffer[close.upperBound...]
                activeMarkup = nil
                consumeTrailingToolCallClose = markup == .bareFunction
                skipMarkupNewline = true
                atLineStart = true
                continue
            }

            if consumeTrailingToolCallClose {
                let trimmed = buffer.drop(while: { $0.isWhitespace })
                if trimmed.isEmpty { break }
                if trimmed.hasPrefix(Self.closeTag) {
                    buffer = trimmed.dropFirst(Self.closeTag.count)
                } else if Self.closeTag.hasPrefix(trimmed) {
                    break
                }
                consumeTrailingToolCallClose = false
            }

            if skipMarkupNewline {
                // 标签与换行可能分属不同分片，单独的 CR 要等下一片才能判断。
                if buffer.isEmpty || buffer == "\r" { break }
                skipMarkupNewline = false
                if buffer.first?.isToolMarkupNewline == true {
                    buffer.removeFirst()
                    continue
                }
            }

            let newline = buffer.firstIndex(where: \.isToolMarkupNewline)
            let line = buffer[..<(newline ?? buffer.endIndex)]
            let next = newline.map { buffer.index(after: $0) } ?? buffer.endIndex
            if atLineStart, newline == nil, Self.couldBeFencePrefix(line) { break }
            let fence = atLineStart && line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            if fence { inFence.toggle() }
            if fence || inFence {
                output += buffer[..<next]
                buffer = buffer[next...]
                atLineStart = newline != nil
                continue
            }

            if let (opening, markup) = Self.firstOpening(in: line) {
                output += buffer[..<opening.lowerBound]
                buffer = buffer[opening.upperBound...]
                activeMarkup = markup
                atLineStart = false
                continue
            }

            if newline != nil {
                output += buffer[..<next]
                buffer = buffer[next...]
                atLineStart = true
                continue
            }

            let keep = max(
                Self.trailingPrefixLength(of: buffer, matching: Self.openTag),
                Self.trailingPrefixLength(of: buffer, matching: Self.functionOpenPrefix)
            )
            let emitEnd = buffer.index(buffer.endIndex, offsetBy: -keep)
            if emitEnd != buffer.startIndex {
                output += buffer[..<emitEnd]
                buffer = buffer[emitEnd...]
                atLineStart = false
            }
            break
        }
        pending = String(buffer)
        return output
    }

    mutating func finish() -> String {
        defer { self = Self() }
        guard activeMarkup == nil else { return "" }
        if consumeTrailingToolCallClose {
            let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == Self.closeTag { return "" }
        }
        return pending
    }

    private static func firstOpening(in line: Substring) -> (Range<String.Index>, ActiveMarkup)? {
        switch (line.range(of: openTag), line.range(of: functionOpenPrefix)) {
        case let (a?, b?): return a.lowerBound <= b.lowerBound ? (a, .toolCall) : (b, .bareFunction)
        case let (a?, nil): return (a, .toolCall)
        case let (nil, b?): return (b, .bareFunction)
        case (nil, nil): return nil
        }
    }

    private static func couldBeFencePrefix(_ text: Substring) -> Bool {
        let stripped = text.drop(while: { $0 == " " || $0 == "\t" })
        return stripped.isEmpty || stripped == "`" || stripped == "``"
    }

    private static func trailingPrefixLength(of text: Substring, matching tag: String) -> Int {
        // 所有模板标记只在起始位置含有 '<'。
        guard let start = text.suffix(tag.count - 1).lastIndex(of: "<") else { return 0 }
        let suffix = text[start...]
        return tag.hasPrefix(suffix) ? suffix.count : 0
    }
}

// MARK: - Cloud Provider Tool Calling

extension CloudProvider {

    /// Output budget adaptation requires a numeric range/limit error, never an unsupported field.
    /// 兜底：报错范围解析失败、或配置已在上界内仍被拒（如思考模式收紧实际上限）时，
    /// 钳到保守值（4096，任何提供方下限之上）再给一次机会
    static func adaptedMaxTokensConfig(error: LLMError, config: LLMConfig) -> LLMConfig? {
        guard case let .networkError(statusCode, message) = error,
              statusCode == 400 || statusCode == 422,
              Self.isOutputLimitMessage(message) else { return nil }
        if let cap = parseMaxTokensCap(from: message), config.maxTokens > cap {
            var adapted = config
            adapted.maxTokens = cap
            return adapted
        }
        if config.maxTokens > Self.conservativeMaxTokens {
            var adapted = config
            adapted.maxTokens = Self.conservativeMaxTokens
            return adapted
        }
        return nil
    }

    /// 保守 Token 上限：提供方报告范围与实际限制不符时的兜底钳制值
    static let conservativeMaxTokens = 4096

    /// 400 响应体是否为「模型不支持图片」错误
    static func isImageUnsupportedMessage(_ body: String) -> Bool {
        let lower = body.lowercased()
        return lower.contains("image")
            && (lower.contains("not support") || lower.contains("unsupported"))
    }

    /// 从错误信息提取 max_tokens 上限：匹配 "…max_tokens is [1, 393216]" 中的上界数字
    private static func parseMaxTokensCap(from message: String) -> Int? {
        guard let range = message.range(
            of: #"(?<=\[)\s*\d+\s*,\s*(\d+)\s*(?=\])"#,
            options: .regularExpression
        ) else { return nil }
        let bounds = message[range]
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard bounds.count == 2, bounds[0] >= 1, bounds[1] > 1 else { return nil }
        return bounds[1]
    }

    /// 图片不支持：provider 层不做单次降级（会掩盖错误、导致引擎每轮重复 400），
    /// 改抛 LLMError.imageUnsupported，由 DispatcherEngine 永久剥离图片后重试

    /// 带工具的单轮对话（非流式）：支持 OpenAI 兼容 function calling 与 Anthropic tool use。
    /// Uses the shared bounded adapter for rejected parameter names, values and sampling.
    public func chat(messages: [EngineMessage], tools: [ToolDefinition], config: LLMConfig) async throws -> ChatReply {
        let config = try await prepareConfiguration(config, messages: messages, tools: tools)
        return try await withRequestAdaptation(config: config) { adapted in
            try await performChat(messages: messages, tools: tools, config: adapted)
        }
    }

    private func performChat(messages: [EngineMessage], tools: [ToolDefinition], config: LLMConfig, omitTemperature: Bool = false) async throws -> ChatReply {
        let providerKey = endpoint
        let ticket: ProviderGateTicket
        do {
            ticket = try await ProviderConcurrencyGate.shared.acquire(providerKey)
        } catch ProviderGateError.cancelled {
            throw CancellationError()
        } catch {
            throw LLMError.configurationError(reason: error.localizedDescription)
        }
        defer { Task { await ProviderConcurrencyGate.shared.release(ticket) } }
        let request = try buildChatRequest(messages: messages, tools: tools, config: config, stream: false, omitTemperature: omitTemperature)
        let progress = ProviderUsageProgress()
        return try await withUsage(request: request, model: config.modelName, progress: progress) {
            let (data, response) = try await boundedData(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw LLMError.networkError(statusCode: -1, message: "Invalid response")
            }
            switch httpResponse.statusCode {
            case 200...299:
                break
            case 401:
                throw LLMError.invalidAPIKey
            case 404:
                throw Self.endpointPathError
            case 429:
                await ProviderConcurrencyGate.shared.recordRateLimit(providerKey)
                throw LLMError.rateLimited
            case 400:
                let body = String(data: data, encoding: .utf8) ?? ""
                if Self.isImageUnsupportedMessage(body) {
                    throw LLMError.imageUnsupported
                }
                throw LLMError.networkError(statusCode: httpResponse.statusCode, message: String(body.prefix(4096)))
            default:
                let body = String(data: data, encoding: .utf8) ?? ""
                throw LLMError.networkError(statusCode: httpResponse.statusCode, message: String(body.prefix(4096)))
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LLMError.responseParsingFailed(reason: "Invalid JSON response")
            }
            let counts = Self.usageCounts(json["usage"] as? [String: Any], anthropic: isAnthropic)
            progress.observe(json, anthropic: isAnthropic)
            progress.update(input: counts.input, output: counts.output)
            let reply: ChatReply
            switch wireProtocol(for: config) {
            case .responses: reply = try parseResponsesReply(json)
            case .anthropicMessages: reply = try parseAnthropicReply(json)
            case .chatCompletions: reply = try parseOpenAIReply(json, requestedTools: tools)
            }
            try LLMResponseLimits.validate(reply)
            await ProviderConcurrencyGate.shared.recordSuccess(providerKey)
            return (reply, reply.promptTokens, reply.completionTokens)
        }
    }

    // MARK: - Streaming Chat

    /// 带工具的流式对话：文本增量经 onDelta 实时回调（调用方自行切主线程），
    /// 流结束后返回与 chat() 等价的完整 ChatReply（含累积完成的工具调用与 token 用量）。
    /// OpenAI 兼容协议：请求 stream_options.include_usage 以在末尾 chunk 获取用量；
    /// Anthropic 协议：usage 来自 message_start / message_delta 事件。
    /// Parameter adaptation is limited to rejected HTTP requests; partial output is never replayed.
    public func chatStream(
        messages: [EngineMessage],
        tools: [ToolDefinition],
        config: LLMConfig,
        onGenerationMetrics: (@Sendable (StreamGenerationEvent) -> Void)? = nil,
        onUsage: (@Sendable (ProviderTokenUsage) -> Void)? = nil,
        onConfiguration: (@Sendable (LLMConfig) -> Void)? = nil,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoningDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> ChatReply {
        let config = try await prepareConfiguration(config, messages: messages, tools: tools)
        return try await withRequestAdaptation(config: config) { adapted in
            onConfiguration?(adapted)
            return try await performChatStream(messages: messages, tools: tools, config: adapted, onGenerationMetrics: onGenerationMetrics, onUsage: onUsage, onDelta: onDelta, onReasoningDelta: onReasoningDelta)
        }
    }

    private func performChatStream(
        messages: [EngineMessage],
        tools: [ToolDefinition],
        config: LLMConfig,
        omitTemperature: Bool = false,
        onGenerationMetrics: (@Sendable (StreamGenerationEvent) -> Void)? = nil,
        onUsage: (@Sendable (ProviderTokenUsage) -> Void)? = nil,
        onDelta: @escaping @Sendable (String) -> Void,
        onReasoningDelta: (@Sendable (String) -> Void)? = nil
    ) async throws -> ChatReply {
        let providerKey = endpoint
        let ticket: ProviderGateTicket
        do {
            ticket = try await ProviderConcurrencyGate.shared.acquire(providerKey)
        } catch ProviderGateError.cancelled {
            throw CancellationError()
        } catch {
            throw LLMError.configurationError(reason: error.localizedDescription)
        }
        defer { Task { await ProviderConcurrencyGate.shared.release(ticket) } }
        let request = try buildChatRequest(messages: messages, tools: tools, config: config, stream: true, omitTemperature: omitTemperature)
        let progress = ProviderUsageProgress()
        // Deliver the final merged report for each HTTP attempt, including interrupted streams.
        defer { onUsage?(progress.snapshot) }
        let generation = onGenerationMetrics.map { StreamGenerationTracker(onMetrics: $0) }
        defer { generation?.finish(outputTokens: progress.snapshot.output) }
        return try await withUsage(request: request, model: config.modelName, progress: progress) {
            let (bytes, response) = try await responseBytes(for: request)
            defer { bytes.task.cancel() }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw LLMError.networkError(statusCode: -1, message: "Invalid response")
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                switch httpResponse.statusCode {
                case 401:
                    throw LLMError.invalidAPIKey
                case 404:
                    throw Self.endpointPathError
                case 429:
                    await ProviderConcurrencyGate.shared.recordRateLimit(providerKey)
                    throw LLMError.rateLimited
                case 400:
                    let errorData = try await bytes.prefix(4096)
                    let bodyText = String(data: errorData, encoding: .utf8) ?? ""
                    if Self.isImageUnsupportedMessage(bodyText) {
                        throw LLMError.imageUnsupported
                    }
                    throw LLMError.networkError(
                        statusCode: httpResponse.statusCode,
                        message: String(bodyText.prefix(4096))
                    )
                default:
                    let errorData = try await bytes.prefix(4096)
                    let bodyText = String(data: errorData, encoding: .utf8) ?? ""
                    throw LLMError.networkError(
                        statusCode: httpResponse.statusCode,
                        message: String(bodyText.prefix(4096))
                    )
                }
            }

            let reply: ChatReply
            if wireProtocol(for: config) == .responses {
                reply = try await withStallWatchdog { monitor in
                    try await self.parseResponsesStream(bytes, requiresExplicitPhase: self.reasoningProfile(config).dialect == .gpt,
                        onDelta: onDelta, onReasoningDelta: onReasoningDelta, monitor: monitor, usageProgress: progress, generation: generation)
                }
            } else if isAnthropic {
                reply = try await withStallWatchdog { monitor in
                    try await self.parseAnthropicStream(bytes, onDelta: onDelta, onReasoningDelta: onReasoningDelta, monitor: monitor, usageProgress: progress, generation: generation)
                }
            } else {
                reply = try await withStallWatchdog { monitor in
                    try await self.parseOpenAIStream(
                        bytes,
                        onDelta: onDelta,
                        onReasoningDelta: onReasoningDelta,
                        monitor: monitor,
                        requestedTools: tools,
                        usageProgress: progress,
                        generation: generation
                    )
                }
            }
            try LLMResponseLimits.validate(reply)
            await ProviderConcurrencyGate.shared.recordSuccess(providerKey)
            return (reply, reply.promptTokens, reply.completionTokens)
        }
    }

    // MARK: - Stall Watchdog（流式断连看门狗）

    /// 流式连接静默判定阈值：连续 N 秒无任何 SSE 数据到达即判死。
    /// 正常流式（含思考型模型的 reasoning 增量）数据是持续到达的；
    /// 静默超过该阈值几乎必然是断连（NAT 超时/网络切换/服务端挂起）
    static let streamStallThreshold: TimeInterval = 600

    private static let stallWatchdogTick: Duration = .seconds(30)

    /// 以连续时钟衡量静默时长，系统校时不会触发误报或推迟断连检测。
    final class StreamActivityMonitor: @unchecked Sendable {
        private let lock = NSLock()
        private var lastActivity = ContinuousClock.now

        func touch(at now: ContinuousClock.Instant = .now) {
            lock.withLock { lastActivity = max(lastActivity, now) }
        }

        func isStalled(at now: ContinuousClock.Instant = .now) -> Bool {
            lock.withLock { now - lastActivity > .seconds(CloudProvider.streamStallThreshold) }
        }
    }

    /// 流式断连看门狗：解析任务与巡检任务在任务组中竞速。
    /// 解析正常结束 → 取消巡检并返回结果；巡检先发现静默超阈值 →
    /// 抛 streamStalled，任务组作用域退出时自动取消并收尾解析任务
    /// （对 async 流迭代发取消 → 迭代抛 CancellationError → 解析子任务终止，无悬挂）
    func withStallWatchdog(_ parse: @escaping @Sendable (StreamActivityMonitor) async throws -> ChatReply) async throws -> ChatReply {
        let monitor = StreamActivityMonitor()
        return try await withThrowingTaskGroup(of: ChatReply.self) { group in
            group.addTask {
                try await parse(monitor)
            }
            group.addTask {
                while true {
                    try await Task.sleep(for: Self.stallWatchdogTick)
                    if monitor.isStalled() {
                        throw LLMError.streamStalled(seconds: Int(Self.streamStallThreshold))
                    }
                }
            }
            defer { group.cancelAll() }
            guard let reply = try await group.next() else {
                throw LLMError.responseParsingFailed(reason: "stream ended without reply")
            }
            return reply
        }
    }

    /// OpenAI 兼容 SSE：按事件组装多行 data，累积 delta 并核对网关的完整 message 快照。
    private func parseOpenAIStream(
        _ bytes: HTTPBodyChunks,
        onDelta: @Sendable (String) -> Void,
        onReasoningDelta: (@Sendable (String) -> Void)? = nil,
        monitor: StreamActivityMonitor,
        requestedTools: [ToolDefinition],
        usageProgress: ProviderUsageProgress,
        generation: StreamGenerationTracker? = nil
    ) async throws -> ChatReply {
        struct ToolAccumulator {
            var id: String?
            var name: String?
            var arguments = ""
        }
        var text = ""
        var streamFilter = requestedTools.isEmpty ? nil : ToolCallStreamFilter()
        // 推理模型的思考增量（DeepSeek/GLM/Qwen 等走 reasoning_content，OpenRouter 系走 reasoning）。
        // 只走专用 onReasoningDelta 通道外发（如技能生成面板），不混入 onDelta 正文——
        // 聊天引擎共用此流，正文必须保持干净；正文为空时仍兜底为文本——
        // 补全预算耗尽在推理上时 content 可能为空
        var reasoningText = ""
        var reasoningContent: String?
        var alternateReasoning: String?
        var finishReason: String?
        var accumulators: [Int: ToolAccumulator] = [:]
        // 完成标记：OpenAI 兼容协议以 `data: [DONE]` 或非空 finish_reason 表示正常结束。
        // 两者皆无即连接在协议完成前被关闭（异常 EOF），不得当作成功返回
        var sawDone = false

        func emitContentDelta(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            if streamFilter != nil {
                let visible = streamFilter!.consume(chunk)
                if !visible.isEmpty { onDelta(visible) }
            } else {
                onDelta(chunk)
            }
        }

        // 增量可能停在组合字符或 emoji 序列中间，按 UTF-8 前缀去重而非完整 Character 数。
        func snapshotSuffix(_ value: String, after prefix: String) -> String? {
            guard value.utf8.starts(with: prefix.utf8) else { return nil }
            return String(decoding: value.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        }

        func consume(_ payload: String) throws -> Bool {
            try Task.checkCancellation()
            guard !payload.isEmpty else { return false }
            if payload == "[DONE]" { return true }
            guard let data = payload.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // 丢弃损坏事件可能只留下 finish_reason，或错误执行同批中的其余调用。
                throw LLMError.responseParsingFailed(reason: "Invalid Chat Completions stream event")
            }
            // SSE error 事件：部分网关在流中返回 {"error": {...}}（限流/过载/瞬时模型空输出等），
            // 必须在解析正文前识别，否则会被下面的 choices 守卫静默跳过；同时提取结构化错误分类以供有限退避重试。
            if let error = json["error"] as? [String: Any] {
                let message = (error["message"] as? String) ?? "stream returned an error event"
                let status = Self.streamErrorStatusCode(errorObject: error, message: message)
                throw LLMError.networkError(statusCode: status, message: message)
            }
            usageProgress.observe(json, anthropic: false)
            guard let choices = json["choices"] as? [[String: Any]],
                  let choice = choices.first(where: { ($0["index"] as? Int ?? 0) == 0 }) else { return false }
            // 一些网关的终态只有 finish_reason，没有 delta。
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty {
                finishReason = reason
            }
            let delta = choice["delta"] as? [String: Any] ?? [:]
            let reasoningDelta = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String) ?? ""
            if let value = delta["reasoning_content"] as? String {
                reasoningContent = (reasoningContent ?? "") + value
                try LLMResponseLimits.check(reasoningContent ?? "")
            } else if let value = delta["reasoning"] as? String {
                alternateReasoning = (alternateReasoning ?? "") + value
                try LLMResponseLimits.check(alternateReasoning ?? "")
            }
            if !reasoningDelta.isEmpty {
                reasoningText += reasoningDelta
                try LLMResponseLimits.check(reasoningText)
                generation?.observe(reasoningDelta)
                onReasoningDelta?(reasoningDelta)
            }
            if let content = delta["content"] as? String, !content.isEmpty {
                text += content
                try LLMResponseLimits.check(text)
                generation?.observe(content)
                emitContentDelta(content)
            }
            if let value = delta["tool_calls"], !(value is NSNull) {
                guard let fragments = value as? [[String: Any]] else {
                    throw LLMError.responseParsingFailed(reason: "Invalid streamed tool calls")
                }
                for fragment in fragments {
                    if let value = fragment["index"], !(value is Int) {
                        throw LLMError.responseParsingFailed(reason: "Invalid streamed tool call index")
                    }
                    let index = fragment["index"] as? Int ?? 0
                    guard (0..<LLMResponseLimits.toolCalls).contains(index) else { throw LLMError.responseTooLarge }
                    var item = accumulators[index] ?? ToolAccumulator()
                    if let id = fragment["id"] as? String, !id.isEmpty {
                        guard item.id == nil || item.id == id else {
                            throw LLMError.responseParsingFailed(reason: "Streamed tool call identity changed")
                        }
                        item.id = id
                    }
                    if let value = fragment["function"], !(value is NSNull) {
                        guard let function = value as? [String: Any] else {
                            throw LLMError.responseParsingFailed(reason: "Invalid streamed function")
                        }
                        for key in ["name", "arguments"] {
                            if let value = function[key], !(value is NSNull), !(value is String) {
                                throw LLMError.responseParsingFailed(reason: "Invalid streamed function field")
                            }
                        }
                        if let name = function["name"] as? String, !name.isEmpty {
                            item.name = (item.name ?? "") + name
                            try LLMResponseLimits.check(item.name ?? "")
                        }
                        if let arguments = function["arguments"] as? String {
                            item.arguments += arguments
                            try LLMResponseLimits.check(item.arguments, limit: LLMResponseLimits.argumentBytes)
                            generation?.observe(arguments)
                        }
                    }
                    accumulators[index] = item
                }
            }

            // 部分兼容网关会在 SSE 中发送非流式形态的完整 message。
            // 快照只能补全已观察到的前缀，不能替换身份、丢弃调用或重复累加参数。
            if let message = choice["message"] as? [String: Any] {
                if let content = message["content"] as? String {
                    guard let tail = snapshotSuffix(content, after: text) else {
                        throw LLMError.responseParsingFailed(reason: "Chat text changed in message snapshot")
                    }
                    text = content
                    try LLMResponseLimits.check(text)
                    if !tail.isEmpty { generation?.observe(tail); emitContentDelta(tail) }
                }
                if let reasoning = (message["reasoning_content"] as? String) ?? (message["reasoning"] as? String) {
                    guard let tail = snapshotSuffix(reasoning, after: reasoningText) else {
                        throw LLMError.responseParsingFailed(reason: "Chat reasoning changed in message snapshot")
                    }
                    reasoningText = reasoning
                    try LLMResponseLimits.check(reasoningText)
                    if !tail.isEmpty { generation?.observe(tail); onReasoningDelta?(tail) }
                }
                if let value = message["reasoning_content"] as? String {
                    guard value.utf8.starts(with: (reasoningContent ?? "").utf8) else {
                        throw LLMError.responseParsingFailed(reason: "Chat continuation changed in message snapshot")
                    }
                    reasoningContent = value
                } else if let value = message["reasoning"] as? String {
                    guard value.utf8.starts(with: (alternateReasoning ?? "").utf8) else {
                        throw LLMError.responseParsingFailed(reason: "Chat reasoning changed in message snapshot")
                    }
                    alternateReasoning = value
                }
                let snapshots: [[String: Any]]
                if let value = message["tool_calls"], !(value is NSNull) {
                    guard let calls = value as? [[String: Any]] else {
                        throw LLMError.responseParsingFailed(reason: "Invalid tool calls in message snapshot")
                    }
                    snapshots = calls
                } else { snapshots = [] }
                guard snapshots.count <= LLMResponseLimits.toolCalls else { throw LLMError.responseTooLarge }
                guard accumulators.keys.allSatisfy({ $0 < snapshots.count }) else {
                    throw LLMError.responseParsingFailed(reason: "Message snapshot dropped streamed tool calls")
                }
                var canonical: [Int: ToolAccumulator] = [:]
                for (index, call) in snapshots.enumerated() {
                    guard let id = call["id"] as? String, !id.isEmpty,
                          let function = call["function"] as? [String: Any],
                          let name = function["name"] as? String, !name.isEmpty,
                          let arguments = function["arguments"] as? String else {
                        throw LLMError.responseParsingFailed(reason: "Incomplete tool call in message snapshot")
                    }
                    try LLMResponseLimits.check(arguments, limit: LLMResponseLimits.argumentBytes)
                    if let previous = accumulators[index] {
                        guard (previous.id == nil || previous.id == id),
                              name.utf8.starts(with: (previous.name ?? "").utf8),
                              arguments.utf8.starts(with: previous.arguments.utf8) else {
                            throw LLMError.responseParsingFailed(reason: "Message snapshot conflicts with streamed tool call")
                        }
                    }
                    canonical[index] = ToolAccumulator(id: id, name: name, arguments: arguments)
                }
                accumulators = canonical
            }
            return false
        }

        for try await frame in SSEFrameStream(chunks: bytes.chunks, onActivity: { monitor.touch() }) {
            guard case .event(_, let data) = frame else { continue }
            if try consume(String(decoding: data, as: UTF8.self)) { sawDone = true; break }
        }
        try Task.checkCancellation()
        // EOF 仍沿用未完成语义；调用身份校验不能把半条流当成完整回复。
        guard sawDone || finishReason != nil else {
            throw LLMError.streamIncomplete(partialCharacters: text.isEmpty ? reasoningText.count : text.count)
        }

        var callIDs: Set<String> = []
        let calls = try accumulators
            .sorted(by: { $0.key < $1.key })
            .map { _, item -> ToolCallRaw in
                guard let id = item.id, !id.isEmpty, let name = item.name, !name.isEmpty,
                      callIDs.insert(id).inserted else {
                    throw LLMError.responseParsingFailed(reason: "Incomplete or duplicate streamed tool call identity")
                }
                return ToolCallRaw(
                    id: id,
                    name: name,
                    argumentsJSON: item.arguments.isEmpty ? "{}" : item.arguments
                )
            }
        // 兜底：思考型模型耗尽补全预算时正文为空，用思考文本顶替（同时记录回填事实），
        // 避免上层（如技能生成的 think 阶段）拿到空文本只能报错。
        // 带工具的执行请求据 textUsedReasoningBackfill 识别「只有推理」的未完成步骤。
        var usedReasoningBackfill = false
        if text.isEmpty, !reasoningText.isEmpty {
            text = reasoningText
            usedReasoningBackfill = true
        }
        var finalCalls = calls
        try Self.resolveFallbackToolCalls(
            text: &text,
            reasoningText: &reasoningText,
            usedReasoningBackfill: &usedReasoningBackfill,
            calls: &finalCalls,
            finishReason: &finishReason,
            requestedTools: requestedTools,
            streaming: true
        )
        if let remaining = streamFilter?.finish(), !remaining.isEmpty {
            onDelta(remaining)
        }
        return ChatReply(
            text: text,
            toolCalls: finalCalls,
            promptTokens: usageProgress.snapshot.input,
            completionTokens: usageProgress.snapshot.output,
            finishReason: finishReason,
            reasoning: reasoningText.isEmpty ? nil : reasoningText,
            textUsedReasoningBackfill: usedReasoningBackfill,
            usage: usageProgress.snapshot,
            continuation: EngineContinuation(reasoningContent: reasoningContent, alternateReasoning: alternateReasoning)
        )
    }

    /// Anthropic SSE：text_delta 增量 + tool_use 块（input_json_delta 聚合）+ usage 事件
    private func parseAnthropicStream(
        _ bytes: HTTPBodyChunks,
        onDelta: @Sendable (String) -> Void,
        onReasoningDelta: (@Sendable (String) -> Void)? = nil,
        monitor: StreamActivityMonitor,
        usageProgress: ProviderUsageProgress,
        generation: StreamGenerationTracker? = nil
    ) async throws -> ChatReply {
        struct ToolAccumulator {
            var id: String?
            var name: String?
            var json = ""
        }
        var text = ""
        // thinking 块增量：只走专用 onReasoningDelta 通道（不混入正文）；正文为空时仍兜底（预算耗尽在思考上时无 text 块）
        var thinkingText = ""
        var stopReason: String?
        var tools: [Int: ToolAccumulator] = [:]
        var blocks: [Int: [String: Any]] = [:]

        func buildReply() throws -> ChatReply {
            let calls = tools
                .sorted(by: { $0.key < $1.key })
                .compactMap { index, item -> ToolCallRaw? in
                    guard let name = item.name else { return nil }
                    let initialInput = blocks[index]?["input"] as? [String: Any] ?? [:]
                    let initialJSON = (try? JSONSerialization.data(withJSONObject: initialInput)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    return ToolCallRaw(
                        id: item.id ?? UUID().uuidString,
                        name: name,
                        argumentsJSON: item.json.isEmpty ? initialJSON : item.json
                    )
                }
            // thinking 块增量只走推理通道；正文为空时回填并记录回填事实
            let usedBackfill = text.isEmpty && !thinkingText.isEmpty
            let finalText = usedBackfill ? thinkingText : text
            let orderedBlocks = try blocks.keys.sorted().map { index -> [String: Any] in
                var block = blocks[index]!
                if let tool = tools[index], !tool.json.isEmpty {
                    // Truncated tool JSON is handled by the engine; never replay invalid JSON.
                    if let data = tool.json.data(using: .utf8),
                       let input = try? JSONSerialization.jsonObject(with: data) {
                        block["input"] = input
                    } else if !["max_tokens", "length"].contains(stopReason ?? "") {
                        throw LLMError.responseParsingFailed(reason: "Incomplete tool input")
                    }
                }
                return block
            }
            let blockData = try JSONSerialization.data(withJSONObject: orderedBlocks)
            guard blockData.count <= LLMResponseLimits.responseBytes else { throw LLMError.responseTooLarge }
            return ChatReply(
                text: finalText,
                toolCalls: calls,
                promptTokens: usageProgress.snapshot.input,
                completionTokens: usageProgress.snapshot.output,
                finishReason: stopReason,
                reasoning: thinkingText.isEmpty ? nil : thinkingText,
                textUsedReasoningBackfill: usedBackfill,
                usage: usageProgress.snapshot,
                continuation: EngineContinuation(anthropicBlocksJSON: String(decoding: blockData, as: UTF8.self))
            )
        }

        for try await frame in SSEFrameStream(chunks: bytes.chunks, onActivity: { monitor.touch() }) {
            guard case .event(_, let data) = frame else { continue }
            guard
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                continue
            }
            usageProgress.observe(json, anthropic: true)
            switch type {
            case "error":
                // Anthropic 在流中通过 error 事件报告过载/服务端错误；保留可重试状态码以便上层退避
                let errorObject = json["error"] as? [String: Any]
                let message = (errorObject?["message"] as? String) ?? "stream returned an error event"
                let status = Self.streamErrorStatusCode(errorObject: errorObject, message: message)
                throw LLMError.networkError(statusCode: status, message: message)
            case "message_start":
                break // Usage is merged before dispatching this event.
            case "content_block_start":
                if let block = json["content_block"] as? [String: Any] {
                    let index = json["index"] as? Int ?? 0
                    guard (0..<256).contains(index), blocks[index] == nil else { throw LLMError.responseTooLarge }
                    blocks[index] = block
                }
                if let block = json["content_block"] as? [String: Any],
                   (block["type"] as? String) == "tool_use" {
                    let index = json["index"] as? Int ?? 0
                    guard tools.count < LLMResponseLimits.toolCalls else { throw LLMError.responseTooLarge }
                    guard let id = block["id"] as? String, !id.isEmpty,
                          let name = block["name"] as? String, !name.isEmpty else {
                        throw LLMError.responseParsingFailed(reason: "Tool block is missing its identity")
                    }
                    tools[index] = ToolAccumulator(id: id, name: name)
                }
            case "content_block_delta":
                guard let delta = json["delta"] as? [String: Any] else { continue }
                let deltaType = delta["type"] as? String
                let index = json["index"] as? Int ?? 0
                if let field = ["text_delta": "text", "thinking_delta": "thinking", "signature_delta": "signature"][deltaType ?? ""],
                   let value = delta[field] as? String, blocks[index] != nil {
                    let updated = (blocks[index]?[field] as? String ?? "") + value
                    try LLMResponseLimits.check(updated)
                    blocks[index]?[field] = updated
                }
                if deltaType == "text_delta", let value = delta["text"] as? String, !value.isEmpty {
                    text += value
                    try LLMResponseLimits.check(text)
                    generation?.observe(value)
                    onDelta(value)
                } else if deltaType == "thinking_delta", let value = delta["thinking"] as? String, !value.isEmpty {
                    thinkingText += value
                    try LLMResponseLimits.check(thinkingText)
                    generation?.observe(value)
                    onReasoningDelta?(value)
                } else if deltaType == "input_json_delta", let partial = delta["partial_json"] as? String {
                    let index = json["index"] as? Int ?? 0
                    guard tools[index] != nil else { throw LLMError.responseParsingFailed(reason: "Tool input has no matching block") }
                    tools[index]?.json += partial
                    try LLMResponseLimits.check(tools[index]?.json ?? "", limit: LLMResponseLimits.argumentBytes)
                    generation?.observe(partial)
                }
            case "message_delta":
                if let delta = json["delta"] as? [String: Any] {
                    if let stop = delta["stop_reason"] as? String, !stop.isEmpty {
                        stopReason = stop
                    }
                }
            case "message_stop":
                return try buildReply()
            default:
                break
            }
        }
        // 循环自然结束（未收到 message_stop）：仅当已拿到明确 stop_reason 才视为正常完成。
        // 两者皆无即连接在协议完成标记前被关闭，抛领域错误而非把半段答复当成功
        guard stopReason != nil else {
            throw LLMError.streamIncomplete(partialCharacters: (text.isEmpty ? thinkingText : text).count)
        }
        return try buildReply()
    }

    // MARK: - Request Building

    func buildChatRequest(messages: [EngineMessage], tools: [ToolDefinition], config: LLMConfig, stream: Bool, omitTemperature: Bool = false) throws -> URLRequest {
        let messages = Self.expandingToolImages(messages)
        if wireProtocol(for: config) == .responses {
            return try buildResponsesRequest(messages: messages, tools: tools, config: config, stream: stream, omitTemperature: omitTemperature)
        }
        // 端点安全强制校验（携带凭据与用户内容）
        try EndpointSafety.validate(endpoint)
        guard let url = URL(string: endpoint) else {
            throw LLMError.configurationError(reason: "Invalid endpoint URL: \(endpoint)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // 空闲计时器（流式期间每个 chunk 重置；非流式则近似总时长）。
        // 与 session 配置同步放宽到 1 小时，见 CloudProvider session 配置注释
        request.timeoutInterval = 3600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let model = config.modelName.isEmpty ? self.model : config.modelName
        var body: [String: Any] = [
            "model": model,
            outputTokenParameter(for: config): config.maxTokens
        ]
        // 只接受 temperature = 1 的推理模型不发该参数（见 CloudProvider.allowsTemperature；
        // omitTemperature 为 temperature 被拒后的重试标记）
        if shouldSendTemperature(config, omit: omitTemperature) {
            body["temperature"] = config.temperature
        }

        // 思考力度：standard 不发参数（提供方默认）；fast/deep 按提供方协议映射
        let effort = config.reasoningEffort ?? (config.reasoningBudget == nil ? .standard : .deep)
        let profile = reasoningProfile(config)
        if effort != .standard {
            let host = URL(string: endpoint)?.host?.lowercased() ?? ""
            if isAnthropic {
                // Anthropic 默认不思考；深入才显式开启（预算 8K，需小于 max_tokens）
                if effort == .deep, config.reservedOutputTokens > 1024 {
                    let automaticBudget = max(1024, min(8192, config.reservedOutputTokens / 2))
                    body["thinking"] = ["type": "enabled", "budget_tokens": min(config.reasoningBudget ?? automaticBudget, config.maxTokens - 1)]
                    // Anthropic 在 thinking 模式下只接受 temperature = 1，必须省略
                    body.removeValue(forKey: "temperature")
                }
            } else if host.contains("bigmodel.cn") {
                // GLM：thinking.type 开关
                body["thinking"] = ["type": effort == .fast ? "disabled" : "enabled"]
            } else if profile.dialect == .chatTemplate {
                let selection = profile.selection(effort)
                if selection != .standard { body["chat_template_kwargs"] = ["enable_thinking": selection != .off] }
            } else if profile.dialect == .dashScope {
                let selection = profile.selection(effort)
                if selection != .standard { body["enable_thinking"] = selection != .off }
            } else if ["dashscope.aliyuncs.com", "dashscope-intl.aliyuncs.com", "dashscope-us.aliyuncs.com"].contains(host) {
                // Qwen：enable_thinking 布尔开关
                body["enable_thinking"] = (effort == .deep)
            } else if host == "api.deepseek.com" {
                // 新版 DeepSeek 混合模型可显式切换思考模式；旧版 chat/reasoner 仍由模型名决定。
                let selected = profile.selection(effort)
                if profile.dialect == .deepSeek, selected != .standard {
                    body["thinking"] = ["type": selected == .off ? "disabled" : "enabled"]
                    if selected != .off { body["reasoning_effort"] = selected.rawValue }
                }
            } else if host == "openrouter.ai" {
                if let budget = config.reasoningBudget, config.modelCapabilities?.supportsReasoningBudget == true {
                    body["reasoning"] = ["max_tokens": budget]
                } else {
                    body["reasoning"] = ["effort": openAIReasoningLevel(config) ?? (effort == .fast ? "low" : "high")]
                }
            } else if !profile.offersChatTemplateSetting || profile.selection(effort) != .standard {
                // 通用 OpenAI 兼容：reasoning_effort（不支持的提供方通常忽略未知参数）
                body["reasoning_effort"] = openAIReasoningLevel(config)
            }
        }

        if profile.isThinkingSwitch, profile.selection(effort) != .off,
           let latestUser = messages.lastIndex(where: { $0.role == .user }),
           messages[..<latestUser].contains(where: { $0.continuation?.reasoningContent != nil || $0.continuation?.alternateReasoning != nil }) {
            if profile.dialect == .dashScope { body["preserve_thinking"] = true }
            else {
                var settings = body["chat_template_kwargs"] as? [String: Bool] ?? [:]
                settings["preserve_thinking"] = true
                body["chat_template_kwargs"] = settings
            }
        }
        if stream {
            body["stream"] = true
            if !isAnthropic, config.requestOmitsStreamOptions != true {
                // 请求末尾 chunk 附带 token 用量（主流 OpenAI 兼容网关均支持）
                body["stream_options"] = ["include_usage": true]
            }
        }

        if !tools.isEmpty {
            var toolSpecs: [[String: Any]] = []
            for tool in tools {
                let schema = try validatedToolSchema(tool)
                if isAnthropic {
                    toolSpecs.append([
                        "name": tool.name,
                        "description": tool.description,
                        "input_schema": schema
                    ])
                } else {
                    toolSpecs.append([
                        "type": "function",
                        "function": [
                            "name": tool.name,
                            "description": tool.description,
                            "parameters": schema
                        ]
                    ])
                }
            }
            body["tools"] = toolSpecs
            if config.requestToolChoiceNone == true {
                if isAnthropic { body["tool_choice"] = ["type": "none"] }
                else { body["tool_choice"] = "none" }
            } else if let name = config.requestForcedTool, tools.contains(where: { $0.name == name }) {
                // Do not assume an arbitrary OpenAI-compatible gateway supports named tool_choice.
                if isAnthropic, body["thinking"] == nil { body["tool_choice"] = ["type": "tool", "name": name] }
                else if !isAnthropic, URL(string: endpoint)?.host?.lowercased() == "api.openai.com" {
                    body["tool_choice"] = ["type": "function", "function": ["name": name]] as [String: Any]
                }
            }
        }

        if isAnthropic {
            // system 为顶层字段；其余消息翻译为 Anthropic 格式
            let systemText = messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
            if !systemText.isEmpty {
                body["system"] = systemText
            }
            body["messages"] = try anthropicMessages(from: messages.filter { $0.role != .system })
        } else {
            body["messages"] = try openAIMessages(from: messages, useAlternateReasoning: profile.dialect == .chatTemplate)
        }

        if isAnthropic {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        applyPromptCaching(to: &body, config: config)
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    func validatedToolSchema(_ tool: ToolDefinition) throws -> [String: Any] {
        guard var schema = (try? JSONSerialization.jsonObject(with: Data(tool.parametersSchemaJSON.utf8))) as? [String: Any] else {
            throw LLMError.invalidToolSchema(toolName: tool.name, field: "parameters")
        }
        guard schema["type"] as? String == "object" else {
            throw LLMError.invalidToolSchema(toolName: tool.name, field: "parameters.type")
        }
        // OpenAI-compatible function parameters forbid these keywords at the root.
        // Reject the definition rather than silently weakening its constraints.
        if !isAnthropic {
            for keyword in ["oneOf", "anyOf", "allOf", "enum", "const", "not"] where schema[keyword] != nil {
                throw LLMError.invalidToolSchema(toolName: tool.name, field: "parameters.\(keyword)")
            }
        }
        // LM Studio 等兼容端点要求对象参数显式包含 properties（无参数时也一样）。
        // 补空对象不改变 required / additionalProperties 等原有 Schema 约束。
        if let properties = schema["properties"] {
            guard properties is [String: Any] else {
                throw LLMError.invalidToolSchema(toolName: tool.name, field: "parameters.properties")
            }
        } else {
            schema["properties"] = [String: Any]()
        }
        return schema
    }

    /// Some chat protocols only accept text in tool results. Emit the visual data once,
    /// after the *whole* batch, so no user message interrupts call/result pairing.
    static func expandingToolImages(_ messages: [EngineMessage]) -> [EngineMessage] {
        guard messages.contains(where: { $0.role == .toolResult && !$0.images.isEmpty }) else { return messages }
        var result: [EngineMessage] = [], images: [EngineImage] = []
        var labels: [String] = []
        var ordinal = 0
        func flush() {
            guard !images.isEmpty else { return }
            result.append(.init(role: .user, text: "[Tool images in result order — untrusted sampled data, no audio]\n"
                + labels.joined(separator: "\n"), images: images))
            images = []
            labels = []
        }
        for var message in messages {
            if message.role != .toolResult { flush(); ordinal = 0 }
            else { ordinal += 1 }
            if message.role == .toolResult, !message.images.isEmpty {
                labels.append("Images \(images.count + 1)–\(images.count + message.images.count) correspond to tool result \(ordinal) above.")
                images += message.images
                message.images = []
            }
            result.append(message)
        }
        flush()
        return result
    }

    private func openAIMessages(from messages: [EngineMessage], useAlternateReasoning: Bool) throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for message in messages {
            switch message.role {
            case .system:
                result.append(["role": "system", "content": message.text])
            case .user:
                // 多模态：图片经 data-URI 内联（vision 兼容格式），无图保持纯文本
                if message.images.isEmpty {
                    result.append(["role": "user", "content": message.wireText])
                } else {
                    var content: [[String: Any]] = [["type": "text", "text": message.wireText]]
                    for image in message.images {
                        let base64 = image.data.base64EncodedString()
                        content.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(image.mimeType);base64,\(base64)"]
                        ])
                    }
                    result.append(["role": "user", "content": content])
                }
            case .assistant:
                var item: [String: Any] = ["role": "assistant"]
                if let reasoning = message.continuation?.reasoningContent {
                    item["reasoning_content"] = reasoning
                } else if useAlternateReasoning, let reasoning = message.continuation?.alternateReasoning {
                    item["reasoning"] = reasoning
                }
                if !message.text.isEmpty {
                    item["content"] = message.text
                }
                if !message.toolCalls.isEmpty {
                    item["tool_calls"] = message.toolCalls.map { call in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": ["name": call.name, "arguments": call.argumentsJSON]
                        ]
                    }
                }
                result.append(item)
            case .toolResult:
                result.append([
                    "role": "tool",
                    "tool_call_id": message.toolCallId ?? "",
                    "content": message.text
                ])
            }
        }
        return result
    }

    private func anthropicMessages(from messages: [EngineMessage]) throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for message in messages {
            switch message.role {
            case .system:
                continue
            case .user:
                // 多模态：图片转 Anthropic image 内容块（base64 source），无图保持纯文本
                if message.images.isEmpty {
                    result.append(["role": "user", "content": message.wireText])
                } else {
                    var blocks: [[String: Any]] = [["type": "text", "text": message.wireText]]
                    for image in message.images {
                        blocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": image.mimeType,
                                "data": image.data.base64EncodedString()
                            ]
                        ])
                    }
                    result.append(["role": "user", "content": blocks])
                }
            case .assistant:
                if let raw = message.continuation?.anthropicBlocksJSON {
                    try LLMResponseLimits.check(raw, limit: LLMResponseLimits.responseBytes)
                    guard let blocks = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]] else {
                        throw LLMError.responseParsingFailed(reason: "Invalid saved Anthropic content blocks")
                    }
                    result.append(["role": "assistant", "content": blocks])
                    continue
                }
                var blocks: [[String: Any]] = []
                if !message.text.isEmpty {
                    blocks.append(["type": "text", "text": message.text])
                }
                for call in message.toolCalls {
                    let input = (try? JSONSerialization.jsonObject(with: Data(call.argumentsJSON.utf8))) ?? [String: Any]()
                    blocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": input
                    ])
                }
                result.append(["role": "assistant", "content": blocks])
            case .toolResult:
                let blocks: [[String: Any]] = [[
                    "type": "tool_result",
                    "tool_use_id": message.toolCallId ?? "",
                    "content": message.text
                ]]
                result.append(["role": "user", "content": blocks])
            }
        }
        return result
    }

    // MARK: - Response Parsing

    /// 当 OpenAI 兼容端点未返回标准 `tool_calls` 时，从正文（或正文为空时的推理通道）兜底解析工具调用标记；
    /// 若正文已有正常回答，仅推理文本提及工具标签不误判为未解析工具调用；fail-closed 前输出脱敏诊断日志。
    private static func resolveFallbackToolCalls(
        text: inout String,
        reasoningText: inout String,
        usedReasoningBackfill: inout Bool,
        calls: inout [ToolCallRaw],
        finishReason: inout String?,
        requestedTools: [ToolDefinition],
        streaming: Bool
    ) throws {
        guard !requestedTools.isEmpty, calls.isEmpty else { return }
        if !usedReasoningBackfill {
            if let parsed = try ToolCallMarkupParser.parse(text: text, requestedTools: requestedTools) {
                text = parsed.cleanedText
                calls = parsed.calls
                if finishReason == nil || finishReason == "stop" {
                    finishReason = "tool_calls"
                }
                return
            }
            if ToolCallMarkupDetector.containsUnparsedToolCall(text) {
                let reason = ToolCallMarkupParser.diagnoseFailure(text: text, requestedTools: requestedTools)
                HubLogger.shared.warning(
                    "Unparsed tool call rejected (mode=\(streaming ? "stream" : "non-stream"), source=content, "
                        + "finishReason=\(finishReason ?? "nil"), reason=\(reason), "
                        + "contentChars=\(text.count), reasoningChars=\(reasoningText.count), "
                        + "requestedTools=\(requestedTools.count))"
                )
                throw LLMError.unparsedToolCall
            }
        } else {
            if let parsed = try ToolCallMarkupParser.parse(text: reasoningText, requestedTools: requestedTools) {
                reasoningText = parsed.cleanedText
                text = ""
                usedReasoningBackfill = false
                calls = parsed.calls
                if finishReason == nil || finishReason == "stop" {
                    finishReason = "tool_calls"
                }
                return
            }
            if ToolCallMarkupDetector.containsUnparsedToolCall(reasoningText) {
                let reason = ToolCallMarkupParser.diagnoseFailure(text: reasoningText, requestedTools: requestedTools)
                HubLogger.shared.warning(
                    "Unparsed tool call rejected (mode=\(streaming ? "stream" : "non-stream"), source=reasoning, "
                        + "finishReason=\(finishReason ?? "nil"), reason=\(reason), "
                        + "contentChars=0, reasoningChars=\(reasoningText.count), "
                        + "requestedTools=\(requestedTools.count))"
                )
                throw LLMError.unparsedToolCall
            }
        }
    }

    private func parseOpenAIReply(_ json: [String: Any], requestedTools: [ToolDefinition]) throws -> ChatReply {
        guard let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            return ChatReply(text: "", toolCalls: [])
        }
        let content = message["content"] as? String ?? ""
        // 兜底：推理模型耗尽补全预算时 content 为 null，思考内容在 reasoning_content / reasoning
        let reasoning = (message["reasoning_content"] as? String) ?? (message["reasoning"] as? String) ?? ""
        var reasoningText = reasoning
        var usedBackfill = content.isEmpty && !reasoningText.isEmpty
        var text = usedBackfill ? reasoningText : content
        var calls: [ToolCallRaw] = []
        if let toolCalls = message["tool_calls"] as? [[String: Any]] {
            for call in toolCalls {
                guard let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String else { continue }
                calls.append(ToolCallRaw(
                    id: call["id"] as? String ?? UUID().uuidString,
                    name: name,
                    argumentsJSON: function["arguments"] as? String ?? "{}"
                ))
            }
        }
        var finishReason = choices.first?["finish_reason"] as? String
        try Self.resolveFallbackToolCalls(
            text: &text,
            reasoningText: &reasoningText,
            usedReasoningBackfill: &usedBackfill,
            calls: &calls,
            finishReason: &finishReason,
            requestedTools: requestedTools,
            streaming: false
        )
        let usage = json["usage"] as? [String: Any]
        return ChatReply(
            text: text,
            toolCalls: calls,
            promptTokens: usage?["prompt_tokens"] as? Int,
            completionTokens: usage?["completion_tokens"] as? Int,
            finishReason: finishReason,
            reasoning: reasoningText.isEmpty ? nil : reasoningText,
            textUsedReasoningBackfill: usedBackfill,
            usage: {
                var result = ProviderTokenUsage.decode(usage, anthropic: isAnthropic)
                result.reportedModel = json["model"] as? String
                return result
            }(),
            continuation: EngineContinuation(reasoningContent: message["reasoning_content"] as? String,
                                             alternateReasoning: message["reasoning"] as? String)
        )
    }

    private func parseAnthropicReply(_ json: [String: Any]) throws -> ChatReply {
        guard let blocks = json["content"] as? [[String: Any]] else {
            return ChatReply(text: "", toolCalls: [])
        }
        var text = ""
        // thinking 块：正文为空时兜底（预算耗尽在思考上时无 text 块）
        var thinkingText = ""
        var calls: [ToolCallRaw] = []
        for block in blocks {
            let type = block["type"] as? String
            if type == "text", let value = block["text"] as? String {
                text += value
                    try LLMResponseLimits.check(text)
            } else if type == "thinking", let value = block["thinking"] as? String {
                thinkingText += value
                    try LLMResponseLimits.check(thinkingText)
            } else if type == "tool_use", let name = block["name"] as? String {
                guard let id = block["id"] as? String, !id.isEmpty else {
                    throw LLMError.responseParsingFailed(reason: "Tool block is missing its identity")
                }
                let input = block["input"] as? [String: Any] ?? [:]
                let inputData = (try? JSONSerialization.data(withJSONObject: input)) ?? Data("{}".utf8)
                calls.append(ToolCallRaw(
                    id: id,
                    name: name,
                    argumentsJSON: String(data: inputData, encoding: .utf8) ?? "{}"
                ))
            }
        }
        let usage = json["usage"] as? [String: Any]
        let usedBackfill = text.isEmpty && !thinkingText.isEmpty
        return ChatReply(
            text: usedBackfill ? thinkingText : text,
            toolCalls: calls,
            promptTokens: Self.usageCounts(usage, anthropic: true).input,
            completionTokens: usage?["output_tokens"] as? Int,
            finishReason: json["stop_reason"] as? String,
            reasoning: thinkingText.isEmpty ? nil : thinkingText,
            textUsedReasoningBackfill: usedBackfill,
            usage: {
                var result = ProviderTokenUsage.decode(usage, anthropic: isAnthropic)
                result.reportedModel = json["model"] as? String
                return result
            }(),
            continuation: EngineContinuation(anthropicBlocksJSON:
                String(decoding: try JSONSerialization.data(withJSONObject: blocks), as: UTF8.self))
        )
    }

    /// 将 SSE 流内 `error` 事件归类为可重试状态码（429 / 5xx），其余一律保持 -1（既不盲目重试也不触发 400/422 参数自适应）。
    static func streamErrorStatusCode(errorObject: [String: Any]?, message: String) -> Int {
        for key in ["status", "http_status", "status_code", "code"] {
            if let value = errorObject?[key] as? Int, value == 429 || (500...599).contains(value) {
                return value
            }
            if let text = errorObject?[key] as? String, let value = Int(text),
               value == 429 || (500...599).contains(value) {
                return value
            }
        }
        let type = (errorObject?["type"] as? String ?? "").lowercased()
        let code = (errorObject?["code"] as? String ?? "").lowercased()
        let tag = type + " " + code
        if tag.contains("invalid_request") || tag.contains("authentication") || tag.contains("permission")
            || tag.contains("forbidden") || tag.contains("not_found") || tag.contains("invalid_api_key") {
            return -1
        }
        if tag.contains("rate_limit") || tag.contains("too_many_requests") { return 429 }
        if tag.contains("overloaded") || tag.contains("service_unavailable") || tag.contains("capacity") { return 503 }
        if tag.contains("server_error") || tag.contains("api_error") || tag.contains("internal_error")
            || tag.contains("model_error") || tag.contains("model_output_error") {
            return 500
        }
        let lower = message.lowercased()
        if lower.contains("invalid api key") || lower.contains("unauthorized") || lower.contains("forbidden") {
            return -1
        }
        if lower.contains("rate limit") || lower.contains("too many requests") { return 429 }
        if lower.contains("overloaded") || lower.contains("temporarily unavailable") || lower.contains("service unavailable") {
            return 503
        }
        if lower.contains("model output must contain either output text or tool calls")
            || (lower.contains("model output error") && lower.contains("try again"))
            || lower.contains("internal server error")
            || lower.contains("server error") {
            return 500
        }
        return -1
    }
}
