import Foundation
import CryptoKit

// MARK: - Token Estimator

/// 粗估 token 数：ASCII 约 4 字符/token，CJK 等非 ASCII 字符约 1 字符/token。
/// 仅用于上下文预算与历史裁剪——不追求精确，宁可保守留余量
public enum TokenEstimator {
    public static func estimate(_ text: String) -> Int {
        var ascii = 0
        var wide = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII { ascii += 1 } else { wide += 1 }
        }
        return ascii / 4 + wide
    }

    public static func estimate(messages: [EngineMessage]) -> Int {
        breakdown(messages: messages, tools: []).total
    }

    public static func breakdown(messages: [EngineMessage], tools: [ToolDefinition], historyMessageCount: Int = 0) -> RequestTokenEstimate {
        var result = RequestTokenEstimate()
        var callNames: [String: String] = [:]
        let evidenceTools: Set<String> = ["files_read", "file_read", "files_read_range", "repo_search", "project_inspect", "repo_symbols", "read_symbol", "symbol_definition", "symbol_references", "docs_read", "web_fetch", "browser_read"]
        var remainingHistory = max(0, historyMessageCount)
        for message in messages {
            let isHistory = message.role != .system && remainingHistory > 0
            if isHistory { remainingHistory -= 1 }
            result.framing += 8
            for call in message.toolCalls { callNames[call.id] = call.attributedName }
            if let blocks = message.continuation?.responsesItemsJSON ?? message.continuation?.anthropicBlocksJSON {
                // Opaque signed blocks cannot be split or counted again as visible text.
                result.continuation += estimate(blocks)
            } else {
                let text = estimate(message.wireText)
                if message.text.hasPrefix("[Coding checkpoint") { result.taskState += text }
                else if message.role == .system { result.system += text }
                else if isHistory { result.history += text }
                else if message.role == .toolResult {
                    let name = message.toolCallId.flatMap { callNames[$0] } ?? ""
                    if evidenceTools.contains(name) { result.sourceEvidence += text }
                    else if name == ToolCatalog.searchName { result.toolSchema += text }
                    else if name.hasPrefix("task_") || name.hasPrefix("coding_task_") { result.taskState += text }
                    else { result.otherToolResults += text }
                } else { result.conversation += text }
                result.continuation += estimate(message.continuation?.reasoningContent ?? message.continuation?.alternateReasoning ?? "")
                for call in message.toolCalls {
                    result.conversation += estimate(call.name + call.argumentsJSON)
                    result.framing += 8
                }
            }
            result.images += message.images.count * 800
        }
        for tool in tools {
            result.toolSchema += estimate(tool.name + tool.description + tool.parametersSchemaJSON)
            result.framing += 16
        }
        return result
    }

    public static func estimate(messages: [EngineMessage], tools: [ToolDefinition]) -> Int {
        breakdown(messages: messages, tools: tools).total
    }
}
