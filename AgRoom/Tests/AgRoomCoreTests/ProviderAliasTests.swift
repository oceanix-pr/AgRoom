import Foundation
import GRDB
import Testing
@testable import AgRoomCore

@Suite("Turn model history")
struct TurnModelHistoryTests {
    private func provider() -> LLMProviderConfig {
        LLMProviderConfig(name: "Original provider", endpoint: "https://turn-model.invalid/v1", model: "model-a", alias: "Original alias")
    }

    private func answer(_ model: TurnModelSnapshot?) -> ChatMessage {
        var message = ChatMessage(role: .assistant, content: "Fixture answer")
        message.modelSnapshot = model
        return message
    }

    @Test("Historical identity is captured by value, independent of provider names and aliases")
    func valueSnapshot() {
        var config = provider()
        let original = TurnModelSnapshot(provider: config, isResolved: true)
        config.name = "Renamed provider"; config.alias = "Renamed alias"
        let renamed = TurnModelSnapshot(provider: config, isResolved: true)
        #expect(original.providerName == "Original provider" && original.providerAlias == "Original alias")
        #expect(original.hasSameIdentity(as: renamed))
        config.model = "model-b"
        #expect(!original.hasSameIdentity(as: TurnModelSnapshot(provider: config, isResolved: true)))
        config.model = original.modelID; config.endpoint = "https://turn-model.invalid/another-channel"
        #expect(!original.hasSameIdentity(as: TurnModelSnapshot(provider: config, isResolved: true)))
        let other = LLMProviderConfig(name: original.providerName, endpoint: provider().endpoint, model: original.modelID)
        #expect(!original.hasSameIdentity(as: TurnModelSnapshot(provider: other, isResolved: true)))
    }

    @Test("Endpoint fingerprints ignore URL credentials, query parameters and default ports without storing them")
    func safeEndpointIdentity() throws {
        var config = provider()
        config.endpoint = "https://fixture-user:fixture-password@TURN-MODEL.invalid:443/v1/?token=fixture-token#fixture-fragment"
        let captured = TurnModelSnapshot(provider: config, isResolved: true)
        let plain = TurnModelSnapshot(provider: provider(), isResolved: true)
        #expect(captured.hasSameIdentity(as: TurnModelSnapshot(provider: config, isResolved: true)))
        config.endpoint = provider().endpoint
        #expect(captured.hasSameIdentity(as: TurnModelSnapshot(provider: config, isResolved: true)))
        #expect(captured.endpointDigest == plain.endpointDigest && captured.endpointDigest?.count == 64)
        let json = String(decoding: try JSONEncoder().encode(captured), as: UTF8.self)
        for secret in ["fixture-user", "fixture-password", "fixture-token", "fixture-fragment", "turn-model.invalid"] {
            #expect(!json.contains(secret))
        }
    }

    @Test("Messages and answer revisions round-trip and legacy payloads leave the model unknown")
    func persistenceCompatibility() throws {
        var message = answer(TurnModelSnapshot(provider: provider(), isResolved: true))
        message.variations = [AnswerVariation(question: "Question", message: message)]
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(ChatMessage.self, from: data) == message)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "modelSnapshot")
        var versions = try #require(object["variations"] as? [[String: Any]])
        versions[0].removeValue(forKey: "modelSnapshot"); object["variations"] = versions
        let legacy = try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.modelSnapshot == nil && legacy.variations?.first?.modelSnapshot == nil)
    }

    @Test("Branching, protocol cleanup and error replacement retain each answer's model")
    func portableMetadata() throws {
        let model = TurnModelSnapshot(provider: provider(), isResolved: true)
        var message = answer(model)
        message.variations = [AnswerVariation(question: "Question", message: message)]
        var session = ChatSession(title: "Fixture")
        session.messages = [ChatMessage(role: .user, content: "Question"), message]
        let branch = try #require(session.branch(titleSuffix: " branch"))
        #expect(branch.messages.last?.id != message.id)
        #expect(branch.messages.last?.modelSnapshot == model)
        #expect(branch.messages.last?.variations?.first?.modelSnapshot == model)
        message.clearProviderHistory()
        #expect(message.modelSnapshot == model && message.variations?.first?.modelSnapshot == model)
        let failed = message.appendingError("Synthetic failure")
        #expect(failed.role == .error && failed.modelSnapshot == model)
        #expect(failed.variations?.first?.modelSnapshot == model)
    }

    @Test("Changes are attached to submitted questions, not duplicated for the same model or renamed aliases")
    func adjacentRoundMarkers() {
        var config = provider()
        let a = TurnModelSnapshot(provider: config, isResolved: true)
        config.model = "model-b"
        let b = TurnModelSnapshot(provider: config, isResolved: true)
        config.alias = "Another name"
        let renamedB = TurnModelSnapshot(provider: config, isResolved: true)
        let first = ChatMessage(role: .user, content: "First"), second = ChatMessage(role: .user, content: "Second")
        let third = ChatMessage(role: .user, content: "Third")
        let messages = [first, answer(a), second, answer(b), third, answer(renamedB)]
        let markers = TurnModelChange.markers(in: messages)
        #expect(Set(markers.keys) == [second.id])
        #expect(markers[second.id]?.previous == a && markers[second.id]?.current == b)
        // A same-model provider/channel switch is still a change.
        config.endpoint = "https://turn-model.invalid/other-channel"
        #expect(TurnModelChange.markers(in: [first, answer(b), second, answer(TurnModelSnapshot(provider: config, isResolved: true))]).count == 1)
    }

    @Test("Unknown, unresolved and unanswered rounds break comparison; pagination never invents a predecessor")
    func unknownBoundaries() {
        var config = provider()
        let a = TurnModelSnapshot(provider: config, isResolved: true)
        config.model = "model-b"
        let b = TurnModelSnapshot(provider: config, isResolved: true)
        let first = ChatMessage(role: .user, content: "First"), middle = ChatMessage(role: .user, content: "Unknown")
        let last = ChatMessage(role: .user, content: "Last")
        for unknown in [nil, TurnModelSnapshot(provider: config)] {
            #expect(TurnModelChange.markers(in: [first, answer(a), middle, answer(unknown), last, answer(b)]).isEmpty)
        }
        #expect(TurnModelChange.markers(in: [first, answer(a), middle, last, answer(b)]).isEmpty)
        #expect(TurnModelChange.markers(in: [first, answer(a), last]).isEmpty)
        #expect(TurnModelChange.markers(in: [last, answer(b)]).isEmpty)
        #expect(TurnModelChange.markers(in: [answer(a), last, answer(b)])[last.id]?.current == b)
        let error = answer(b).appendingError("Synthetic failure")
        #expect(TurnModelChange.markers(in: [first, answer(a), last, error])[last.id]?.current == b)
    }

    @Test("The engine reports the effective request ID, not just the provider's configured default")
    func effectiveEngineModel() {
        let cloud = CloudProvider(config: provider(), apiKey: "synthetic")
        let engine = DispatcherEngine(provider: cloud, tools: [], systemPrompt: "Fixture", config: LLMConfig(modelName: "actual-request-id"))
        #expect(engine.turnModelSnapshot?.isResolved == true)
        #expect(engine.turnModelSnapshot?.modelID == "actual-request-id")
        #expect(DispatcherEngine(tools: [], systemPrompt: "No provider").turnModelSnapshot == nil)
    }
}

@Suite("Provider aliases")
struct ProviderAliasTests {
    private func config(alias: String = "") -> LLMProviderConfig {
        LLMProviderConfig(name: "Fixture provider", endpoint: "https://provider-alias.invalid/v1/chat/completions",
                          model: "raw-model-v9", alias: alias)
    }

    @Test("Aliases use complete characters, stay within 20 characters and take precedence in chat labels")
    func limitsAndDisplay() {
        for character in ["a", "深", "👨‍👩‍👧‍👦", "e\u{301}"] {
            let expected = String(repeating: character, count: LLMProviderConfig.maxAliasLength)
            var provider = config(alias: expected + character)
            #expect(provider.alias == expected && provider.alias.count == 20)
            #expect(provider.chatDisplayName == expected && provider.model == "raw-model-v9")
            provider.alias = expected + character
            #expect(provider.alias == expected)
        }
        var provider = config(alias: "  快速\n模型  ")
        #expect(provider.alias == "快速 模型" && provider.chatDisplayName == "快速 模型")
        provider.alias = " \n\t "
        #expect(provider.alias.isEmpty && provider.chatDisplayName == "Fixture provider · raw-model-v9")
        provider.model = ""
        #expect(provider.chatDisplayName == provider.name)
    }

    @Test("Legacy JSON defaults to no alias, and decoding enforces the same character limit")
    func jsonCompatibility() throws {
        let original = config(alias: "My model")
        #expect(try JSONDecoder().decode(LLMProviderConfig.self, from: JSONEncoder().encode(original)) == original)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object.removeValue(forKey: "alias")
        let legacy = try JSONDecoder().decode(LLMProviderConfig.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.alias.isEmpty && legacy.id == original.id && legacy.createdAt == original.createdAt)
        object["alias"] = String(repeating: "🧑🏽‍💻", count: 21)
        let decoded = try JSONDecoder().decode(LLMProviderConfig.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.alias == String(repeating: "🧑🏽‍💻", count: 20) && decoded.model == original.model)
    }

    @Test("The global migration preserves existing providers; aliases survive reopen and can be cleared")
    func migrationAndPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("provider-alias-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("global.sqlite").path
        let database = try DatabaseQueue(path: path)
        let original = config()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_llm_providers") { db in
            try db.execute(sql: """
                CREATE TABLE llm_providers (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, endpoint TEXT NOT NULL,
                    model TEXT NOT NULL DEFAULT '', isEnabled BOOLEAN NOT NULL DEFAULT 1, createdAt DATETIME NOT NULL
                )
                """)
        }
        try migrator.migrate(database)
        try await database.write { db in
            try db.execute(sql: "INSERT INTO llm_providers(id,name,endpoint,model,isEnabled,createdAt) VALUES(?,?,?,?,?,?)",
                arguments: [original.id.uuidString, original.name, original.endpoint, original.model, original.isEnabled, original.createdAt])
        }
        try DatabaseBootstrap.prepareGlobal(database)
        try DatabaseBootstrap.prepareGlobal(database)
        let service = ProviderConfigService(databaseQueue: database)
        var saved = try #require(try await service.getAll().first)
        #expect(saved.alias.isEmpty && saved.id == original.id && saved.model == original.model)
        let createdAt = saved.createdAt
        saved.alias = "研究用模型"; saved.isEnabled = false
        try await service.save(saved, apiKey: nil)
        let reopened = try DatabaseQueue(path: path)
        try DatabaseBootstrap.prepareGlobal(reopened)
        let restored = try #require(try await ProviderConfigService(databaseQueue: reopened).getAll().first)
        #expect(restored == saved && restored.createdAt == createdAt && restored.chatDisplayName == "研究用模型")
        saved.alias = ""
        try await service.save(saved, apiKey: nil)
        let cleared = try #require(try await ProviderConfigService(databaseQueue: reopened).getAll().first)
        #expect(cleared.alias.isEmpty && cleared.chatDisplayName == "Fixture provider · raw-model-v9")
    }

    @Test("Provider aliases never replace the actual model in ordinary or streaming requests")
    func actualModelRequests() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AliasModelProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let provider = CloudProvider(config: config(alias: "Friendly display name"), apiKey: "synthetic", session: session)
        #expect(try await provider.generate(prompt: "Synthetic") == "Synthetic answer")
        let reply = try await provider.chatStream(messages: [.init(role: .user, text: "Synthetic")], tools: [], config: .default) { _ in }
        #expect(reply.text == "Synthetic answer")
    }
}

private final class AliasModelProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "provider-alias.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        #expect(object["model"] as? String == "raw-model-v9")
        #expect(object["alias"] == nil)
        let streaming = object["stream"] as? Bool == true
        let body = streaming
            ? "data: {\"choices\":[{\"delta\":{\"content\":\"Synthetic answer\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
            : #"{"choices":[{"message":{"content":"Synthetic answer"},"finish_reason":"stop"}]}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": streaming ? "text/event-stream" : "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
