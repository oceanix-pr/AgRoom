import GRDB
import Foundation
import Testing
@testable import AgRoomCore

@Suite("Prompt caching and bounded context")
struct PromptCachingTests {
    private func body(endpoint: String, model: String, policy: PromptCachePolicy? = .automatic,
                      space: AppSpace? = .work, sessionID: UUID? = nil, enabled: Bool = true,
                      tools: [ToolDefinition] = []) throws -> [String: Any] {
        let provider = CloudProvider(config: .init(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            name: "Fixture", endpoint: endpoint, model: model, promptCachingEnabled: enabled), apiKey: "fixture")
        var config = LLMConfig(modelName: model)
        config.promptCachePolicy = policy
        return try ProviderRequestContext.$current.withValue(.init(sessionID: sessionID, space: space)) {
            let request = try provider.buildChatRequest(messages: [.init(role: .system, text: "stable rules"),
                .init(role: .system, text: "project context"), .init(role: .user, text: "private task")],
                tools: tools, config: config, stream: false)
            let data = try #require(request.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    @Test("Routing keys are stable within a session, opaque across sessions, and controlled by the provider")
    func routingKeyIsolation() throws {
        let session = UUID(), endpoint = "https://project.openai.azure.com/openai/v1/chat/completions"
        func key(_ id: UUID, enabled: Bool = true) throws -> String? {
            try body(endpoint: endpoint, model: "gpt-4o", sessionID: id, enabled: enabled)["prompt_cache_key"] as? String
        }
        let first = try #require(try key(session))
        #expect(try key(session) == first)
        #expect(try key(UUID()) != first)
        #expect(!first.contains(session.uuidString))
        #expect(try key(session, enabled: false) == nil)
        let tool = ToolDefinition(name: "clock", description: "Current time", parametersSchemaJSON: #"{"type":"object"}"#)
        let request = try body(endpoint: "https://api.anthropic.com/v1/messages", model: "claude-sonnet", tools: [tool])
        let blocks = try #require(request["tools"] as? [[String: Any]])
        #expect((blocks.last?["cache_control"] as? [String: String])?["type"] == "ephemeral")
    }

    @Test("Cache fields follow official endpoint and model capabilities without changing privacy mode")
    func officialEndpointPolicies() throws {
        let modern = try body(endpoint: "https://api.openai.com/v1/responses", model: "gpt-5.6")
        #expect((modern["prompt_cache_options"] as? [String: String]) == ["mode": "implicit", "ttl": "30m"])
        #expect(modern["store"] as? Bool == false)
        let input = try #require(modern["input"] as? [[String: Any]])
        #expect(input[0]["role"] as? String == "developer")
        let content = try #require(input[0]["content"] as? [[String: Any]])
        #expect(content[0]["prompt_cache_breakpoint"] is [String: Any])
        #expect((input.last?["content"] as? [[String: Any]])?.first?["prompt_cache_breakpoint"] == nil)
        let legacy = try body(endpoint: "https://api.openai.com/v1/responses", model: "gpt-5.4")
        #expect(legacy["prompt_cache_options"] == nil)
        #expect(legacy["prompt_cache_key"] != nil)
        let otherSpace = try body(endpoint: "https://api.openai.com/v1/responses", model: "gpt-5.6", space: .personal)
        #expect(modern["prompt_cache_key"] as? String != otherSpace["prompt_cache_key"] as? String)
        let claude = try body(endpoint: "https://api.anthropic.com/v1/messages", model: "claude-sonnet-4-6")
        #expect((claude["system"] as? [[String: Any]])?.last?["cache_control"] as? [String: String] == ["type": "ephemeral"])
        #expect(claude["prompt_cache_options"] == nil)
    }

    @Test("Provider default, old snapshots, unknown spaces and relays receive no new cache controls")
    func conservativeCachePolicy() throws {
        for endpoint in ["https://relay.invalid/v1/responses", "https://relay.invalid/v1/messages", "http://localhost/v1/chat/completions"] {
            let result = try body(endpoint: endpoint, model: "gpt-5.6")
            #expect(result["prompt_cache_options"] == nil && result["cache_control"] == nil && result["prompt_cache_key"] == nil)
        }
        let policies: [PromptCachePolicy?] = [nil, .providerDefault]
        for policy in policies {
            let result = try body(endpoint: "https://api.openai.com/v1/responses", model: "gpt-5.6", policy: policy)
            #expect(result["prompt_cache_options"] == nil && result["prompt_cache_key"] == nil)
        }
        #expect(try body(endpoint: "https://api.openai.com/v1/responses", model: "gpt-5.6", space: nil)["prompt_cache_options"] == nil)
        #expect(ModelParameterPreferences().resolved(mode: .coding, capabilities: nil).config.promptCachePolicy == .automatic)
        #expect(ModelParameterPreferences().resolved(mode: .chat, capabilities: nil).config.promptCachePolicy == .automatic)
        let old = try JSONDecoder().decode(ModelParameterPreferences.self, from: Data("{}".utf8))
        #expect(old.promptCachePolicy == nil)
    }

    @Test("Relevant memory and preferred skills fit independent budgets and omit disabled entries")
    func boundedSelection() async throws {
        let relevant = MemoryItem(content: "Swift 严格并发项目使用 actor 管理状态", category: .decision)
        var preference = MemoryItem(content: "优先给出中文说明", category: .preference)
        preference.alwaysInclude = true
        let unrelated = MemoryItem(content: "holiday " + String(repeating: "x", count: 50_000), category: .fact)
        let disabled = MemoryItem(content: "Swift 并发 hidden", isEnabled: false)
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let store = MemoryService(databaseQueue: queue)
        let diet = MemoryItem(content: "我喜欢吃辣", category: .preference)
        let report = MemoryItem(content: "项目周报统一导出为 PDF", category: .decision)
        for item in [unrelated, disabled, relevant, preference, diet, report] { try await store.save(item) }
        let selected = PromptContextSelection.budgetedMemories(try await store.search("Swift 并发问题", includePinned: true))
        let chinese = try await store.search("周报该用什么格式")
        #expect(chinese.map(\.id) == [report.id])
        let tool = try await MemorySearchTool(service: store).execute(argumentsJSON: #"{"query":"周报该用什么格式"}"#)
        #expect(tool.contains(report.content) && !tool.contains(diet.content))
        #expect(Set(selected.map(\.id)) == [relevant.id, preference.id])
        #expect(selected.reduce(0) { $0 + TokenEstimator.estimate($1.content) + 12 } <= 1_200)
        var skills = (0..<200).map { Skill(name: "fixture-\($0)", description: String(repeating: "description ", count: 100)) }
        skills.append(Skill(name: "swift-project", alias: "Swift 编程", description: "Swift concurrency"))
        skills.append(Skill(name: "unavailable", description: "Swift", isEnabled: false))
        let chosen = PromptContextSelection.skills(skills, query: "Swift", preferred: ["swift-project"])
        #expect(chosen.first?.name == "swift-project")
        #expect(chosen.count <= 8 && !chosen.contains { $0.name == "unavailable" })
        #expect(chosen.reduce(0) { $0 + TokenEstimator.estimate($1.name + $1.alias + $1.description) + 12 } <= 900)
    }

    @Test("Separating project context does not misclassify history or double-count opaque output")
    func contextBreakdown() {
        let messages: [EngineMessage] = [.init(role: .system, text: "static rules"), .init(role: .system, text: "project rules"),
            .init(role: .user, text: "historical input"), .init(role: .user, text: "current input"),
            .init(role: .assistant, text: "do not count visible twice", continuation: .init(responsesItemsJSON: "[]"))]
        let breakdown = TokenEstimator.breakdown(messages: messages, tools: [], historyMessageCount: 1)
        #expect(breakdown.history == TokenEstimator.estimate("historical input"))
        #expect(breakdown.conversation == TokenEstimator.estimate("current input"))
        #expect(breakdown.total == TokenEstimator.estimate(messages: messages))
    }
}

extension PromptCachingTests {
    @Test("Anthropic cache markers skip empty, signed and redacted content")
    func eligibleBlocks() throws {
        let provider = CloudProvider(config: .init(name: "Fixture", endpoint: "https://gateway.invalid/v1/messages", model: "claude-sonnet"), apiKey: "")
        var config = LLMConfig.default
        config.promptCachePolicy = .automatic
        let values = [["type":"text","text":"actual input"],["type":"text","text":"  "],["type":"thinking","thinking":"opaque"],["type":"redacted_thinking","data":"opaque"]]
        var body: [String: Any] = ["system":"   ", "messages":[["role":"user","content":values]]]
        provider.applyPromptCaching(to: &body, config: config)
        let messages = try #require(body["messages"] as? [[String: Any]])
        let blocks = try #require(messages[0]["content"] as? [[String: Any]])
        #expect(body["system"] as? String == "   ")
        #expect(blocks.first?["cache_control"] != nil && blocks.dropFirst().allSatisfy { $0["cache_control"] == nil })
    }

    @Test("Opted-in Anthropic HTTPS gateways mark only the system, last tool and last user content block")
    func rollingAnthropicMarker() throws {
        let endpoint = "https://gateway.invalid/v1/messages"
        let provider = CloudProvider(config: .init(name: "Fixture", endpoint: endpoint, model: "claude-sonnet", promptCachingEnabled: true), apiKey: "")
        let tools = [["name": "first"], ["name": "last"]]
        let first: [String: Any] = ["role": "user", "content": "initial"]
        let results: [String: Any] = ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "one", "content": "first"],
            ["type": "tool_result", "tool_use_id": "two", "content": "last"]]]
        var body: [String: Any] = ["system": "rules", "tools": tools, "messages": [first, results, ["role": "assistant", "content": "next"]]]
        var config = LLMConfig(); config.promptCachePolicy = .automatic
        provider.applyPromptCaching(to: &body, config: config)
        let systems = try #require(body["system"] as? [[String: Any]])
        let declared = try #require(body["tools"] as? [[String: Any]])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let blocks = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(systems[0]["cache_control"] != nil && declared[1]["cache_control"] != nil && blocks[1]["cache_control"] != nil)
        #expect(declared[0]["cache_control"] == nil && blocks[0]["cache_control"] == nil && messages[0]["content"] as? String == "initial")
        let json = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        #expect(json.components(separatedBy: "\"cache_control\"").count - 1 == 3)
    }
}
