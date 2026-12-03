import Foundation
import CryptoKit
import Darwin
import AgRoomScriptIPC

// MARK: - Memory Tools

/// 使用空间内的记忆索引检索相关条目，可按类别筛选。
struct MemorySearchTool: DispatcherTool {
    let service: MemoryService

    var definition: ToolDefinition {
        ToolDefinition(
            name: "memory_search",
            description: "Search the user's long-term memory by keywords, optionally restricted to one category. "
                + "Use when the user refers to past information, preferences or context.",
            parametersSchemaJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"Keywords to search"},"category":{"type":"string","enum":["preference","fact","decision","entity","other"],"description":"Optional: only return memories in this category"}},"required":["query"]}"#
        )
    }
    let requiresConfirmation = false
    /// 只读：不入副作用日志，可安全重试
    let sideEffectClass = ToolSideEffectClass.readOnly

    init(service: MemoryService) {
        self.service = service
    }

    func execute(argumentsJSON: String) async throws -> String {
        let args = ToolArguments.parse(argumentsJSON)
        let query = ToolArguments.string(args, "query")
            .lowercased()
            .trimmingCharacters(in: .whitespaces)
        // 非法或缺失的类别视为不过滤，避免因参数抖动丢掉检索结果
        let category = MemoryCategory(
            rawValue: ToolArguments.string(args, "category")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        )
        let matched = try await service.search(query, category: category)
        guard !matched.isEmpty else {
            return "No matching memories found."
        }
        return matched.map { "- [\($0.category.rawValue)] \($0.promptDescription)" }.joined(separator: "\n")
    }
}

/// 内置工具：保存长期记忆（写操作，需用户确认）
struct MemorySaveTool: DispatcherTool {
    let service: MemoryService

    var definition: ToolDefinition {
        ToolDefinition(
            name: "memory_save",
            description: "Save a new long-term memory for the user. Use ONLY when the user explicitly asks to remember something. "
                + "Pick the category that fits best: \(MemoryCategory.promptTaxonomy).",
            parametersSchemaJSON: #"{"type":"object","properties":{"content":{"type":"string","description":"The fact or preference to remember, stated declaratively"},"scope":{"type":"string","enum":["space","workspace"],"description":"Use workspace for project-specific instructions; space for general preferences."},"category":{"type":"string","enum":["preference","fact","decision","entity","other"],"description":"Best-fitting category: preference = tastes/styles/habits; fact = objective facts; decision = choices already made; entity = people/projects/systems; other = anything else"}},"required":["content","category"]}"#
        )
    }
    let requiresConfirmation = true

    init(service: MemoryService) {
        self.service = service
    }

    func execute(argumentsJSON: String) async throws -> String {
        let args = ToolArguments.parse(argumentsJSON)
        let content = ToolArguments.string(args, "content")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else {
            throw LLMError.configurationError(reason: "memory_save requires non-empty content")
        }
        // 模型给的类别非法/缺失时回退 other，不因分类抖动拒绝整次保存
        let category = MemoryCategory(
            rawValue: ToolArguments.string(args, "category")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
        ) ?? .other
        var item = MemoryItem(content: content, category: category)
        if ToolArguments.string(args, "scope") == "workspace" {
            guard let id = service.runWorkspaceID else { throw LLMError.configurationError(reason: "No current workspace for this memory") }
            item.workspaceID = id
        }
        try await service.save(item)
        return "Memory saved [\(category.rawValue)]: \(content)"
    }
}
