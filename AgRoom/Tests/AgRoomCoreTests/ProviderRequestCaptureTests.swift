import Foundation
import GRDB
import Testing
import AppKit
import SwiftUI
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Complete, space-bound inference inputs")
struct ProviderRequestCaptureTests {
    private func queue() throws -> DatabaseQueue {
        let value = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(value)
        return value
    }

    private func provider(queue: DatabaseQueue, path: String, model: String = "capture-model", source: String = "auto-title") -> CloudProvider {
        let config = LLMProviderConfig(name: "Capture fixture", endpoint: "http://localhost/\(path)", model: model)
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [RequestCaptureProtocol.self]
        return CloudProvider(config: config, apiKey: "sk-capture-credential", session: URLSession(configuration: session),
            usageRecorder: ProviderUsageRecorder(service: UsageService(databaseQueue: queue), source: source, space: .work), space: .work)
    }

    @Test("All inference entry points retain their final wire body, including auxiliary generation", arguments: ["generate", "stream", "chat", "chatStream", "responses", "messages", "images", "imageEdit", "transcription"])
    func inferenceEntryPoints(_ entry: String) async throws {
        let queue = try queue(), usage = UsageService(databaseQueue: queue)
        let root = "capture/\(UUID().uuidString)"
        let binary = entry == "imageEdit" || entry == "transcription"
        let media = entry == "images" || binary
        let route = media ? "\(root)/v1/chat/completions" : "\(root)/\(entry)"
        let provider = provider(queue: queue, path: route, model: entry == "images" || entry == "imageEdit" ? "gpt-image-1" : "capture-model")
        let config = LLMConfig(maxTokens: 1024)
        let input = "Draw an animated SVG. " + String(repeating: "Keep every detail. ", count: 12_000)
        let messages = [EngineMessage(role: .system, text: "Use SVG"), EngineMessage(role: .user, text: input)]
        let tools = [ToolDefinition(name: "inspect", description: "Inspect local data", parametersSchemaJSON: #"{"type":"object","properties":{}}"#)]
        switch entry {
        case "generate": _ = try await provider.generate(prompt: input, config: config)
        case "stream": for try await _ in try await provider.stream(prompt: input, config: config) {}
        case "chatStream": _ = try await provider.chatStream(messages: messages, tools: tools, config: config, onDelta: { _ in })
        case "images": _ = try await provider.generateImages(prompt: "Draw a pelican", config: config)
        case "imageEdit":
            let image = EngineImage(data: try #require(Data(base64Encoded: RequestCaptureProtocol.png)), mimeType: "image/png")
            _ = try await provider.generateImages(prompt: "Animate this pelican", images: [image], config: config)
        case "transcription": _ = try await provider.transcribeAudio(Data("synthetic-audio".utf8), modelName: "whisper-1", language: "en")
        default: _ = try await provider.chat(messages: messages, tools: tools, config: config)
        }
        let records = try await usage.getRecords()
        let record = try #require(records.first)
        #expect(records.count == 1 && record.status == "succeeded")
        #expect(record.source == "auto-title" && record.sessionID == nil)
        let snapshot = try #require(try await usage.requestSnapshot(id: record.id))
        let wire = try #require(RequestCaptureProtocol.observed.values(for: snapshot.url).first)
        #expect(snapshot.body == wire)
        #expect(!snapshot.headers.keys.contains { $0.lowercased() == "authorization" || $0.lowercased() == "x-api-key" })
        #expect(!String(decoding: try snapshot.exportJSON(), as: UTF8.self).contains("sk-capture-credential"))
        if binary {
            #expect(snapshot.headers["Content-Type"]?.hasPrefix("multipart/form-data") == true)
            let export = try #require(try JSONSerialization.jsonObject(with: snapshot.exportJSON()) as? [String: Any])
            #expect(Data(base64Encoded: try #require(export["body_base64"] as? String)) == wire)
        } else {
            let body = try #require(try JSONSerialization.jsonObject(with: snapshot.body) as? [String: Any])
            if entry == "responses" { #expect(body["input"] != nil && body["max_output_tokens"] != nil) }
            if entry == "messages" { #expect(body["system"] != nil && snapshot.headers["anthropic-version"] != nil) }
        }
        if !media { #expect(snapshot.body.count > 200_000) }
    }

    @Test("Each adaptation retry retains its own original parameters")
    func adaptationRetries() async throws {
        let queue = try queue(), service = UsageService(databaseQueue: queue)
        let provider = provider(queue: queue, path: "retry/\(UUID().uuidString)")
        _ = try await provider.chat(messages: [.init(role: .user, text: "A small answer")], tools: [], config: .init(maxTokens: 4096))
        let records = try await service.getRecords()
        #expect(records.count == 2)
        var limits: [String: Int] = [:]
        for record in records {
            let snapshot = try #require(try await service.requestSnapshot(id: record.id))
            let body = try #require(try JSONSerialization.jsonObject(with: snapshot.body) as? [String: Any])
            limits[record.status] = body["max_tokens"] as? Int
            #expect(RequestCaptureProtocol.observed.values(for: snapshot.url).contains(snapshot.body))
        }
        #expect(limits["failed"] == 4096 && limits["succeeded"] == 1024)
    }

    @Test("Inputs survive interrupted streaming and preserve partial token usage")
    func interruptedStream() async throws {
        let queue = try queue(), service = UsageService(databaseQueue: queue)
        let provider = provider(queue: queue, path: "interrupted/\(UUID().uuidString)")
        await #expect(throws: LLMError.self) {
            _ = try await provider.chatStream(messages: [.init(role: .user, text: "Continue")], tools: [], config: .init(maxTokens: 1024), onDelta: { _ in })
        }
        let record = try #require(try await service.getRecords().first)
        #expect(record.status == "failed" && record.usage.input == 3)
        #expect(try await service.requestSnapshot(id: record.id) != nil)
    }

    @Test("Authentication headers, URL credentials and escaped keys never reach persistence or export")
    func credentialRedaction() async throws {
        let key = "sk-secret-\"quoted\\value"
        var request = URLRequest(url: URL(string: "https://user:password@relay.example/v1/messages?api_key=secret&api-version=2026-01-01#fragment")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("private-cookie", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let nested = String(decoding: try JSONSerialization.data(withJSONObject: ["api_key": key]), as: UTF8.self)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["messages": [["role": "user", "content": "Key: \(key)"]], "api_key": "a-different-private-key", "arguments": nested])
        let queue = try queue(), service = UsageService(databaseQueue: queue)
        let recorder = ProviderUsageRecorder(service: service, source: "fixture", space: .work)
        let id = try await recorder.beginAttempt(providerID: UUID(), model: "model", providerName: "Fixture", request: request, credential: key)
        let snapshot = try #require(try await service.requestSnapshot(id: id.uuidString))
        let url = try #require(URLComponents(string: snapshot.url))
        #expect(url.host == "relay.example" && url.user == nil && url.password == nil && url.fragment == nil)
        #expect(url.queryItems?.first { $0.name == "api_key" }?.value == "[REDACTED]")
        #expect(url.queryItems?.first { $0.name == "api-version" }?.value == "2026-01-01")
        #expect(snapshot.headers == ["Content-Type": "application/json"])
        #expect(snapshot.credentialsRedacted)
        let output = String(decoding: try snapshot.exportJSON(), as: UTF8.self)
        #expect(!output.contains("sk-secret") && !output.contains("a-different-private-key") && !output.contains("private-cookie"))
        #expect(!String(decoding: snapshot.body, as: UTF8.self).contains("sk-secret"))
        #expect(snapshot.originalBodyBytes == request.httpBody?.count)
    }

    @Test("Multipart inputs export in full, with a decodable byte-for-byte body")
    func binaryRoundTrip() async throws {
        var request = URLRequest(url: URL(string: "http://localhost/v1/images/edits")!)
        request.setValue("multipart/form-data; boundary=Fixture", forHTTPHeaderField: "Content-Type")
        let bytes = Data([0, 1, 2, 255]) + Data(String(repeating: "multipart contents\r\n", count: 20_000).utf8)
        request.httpBody = bytes
        let snapshot = try ProviderRequestSnapshot.capture(id: UUID(), request: request, credential: "secret")
        let value = try #require(try JSONSerialization.jsonObject(with: snapshot.exportJSON()) as? [String: Any])
        #expect(value["body_encoding"] as? String == "base64")
        #expect(Data(base64Encoded: try #require(value["body_base64"] as? String)) == bytes)
        request.httpBody = bytes + Data("secret".utf8)
        let redacted = try ProviderRequestSnapshot.capture(id: UUID(), request: request, credential: "secret")
        #expect(redacted.credentialsRedacted && redacted.body.starts(with: bytes))
        #expect(redacted.body.range(of: Data("secret".utf8)) == nil)
    }

    @Test("Identical IDs remain isolated and deleting a conversation removes only its local payloads")
    func spaceIsolationAndDeletion() async throws {
        let work = try queue(), personal = try queue()
        let session = ChatSession(title: "Capture fixture"), id = UUID()
        for (queue, text) in [(work, "work-private-body"), (personal, "personal-private-body")] {
            try await SessionService(databaseQueue: queue).save(session)
            var request = URLRequest(url: URL(string: "http://localhost/capture")!)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{\"prompt\":\"\(text)\"}".utf8)
            let prepared = try ProviderRequestStore.Prepared(ProviderRequestSnapshot.capture(id: id, request: request, credential: ""))
            try await UsageService(databaseQueue: queue).begin(id: id, providerID: UUID(), model: "fixture", source: "test", sessionID: session.id, payload: prepared)
        }
        let workService = UsageService(databaseQueue: work), personalService = UsageService(databaseQueue: personal)
        let workBody = try #require(try await workService.requestSnapshot(id: id.uuidString))
        let personalBody = try #require(try await personalService.requestSnapshot(id: id.uuidString))
        #expect(workBody.body != personalBody.body)
        try await SessionService(databaseQueue: work).delete(id: session.id)
        #expect(try await workService.requestSnapshot(id: id.uuidString) == nil)
        #expect(try await personalService.requestSnapshot(id: id.uuidString) == personalBody)
        #expect(try await workService.getRecords().count == 1)
        let portableRecords = try await personalService.exportRecords()
        #expect(!String(decoding: try JSONEncoder().encode(portableRecords), as: UTF8.self).contains("personal-private-body"))
        #expect(!SpaceDatabaseBackupStore.portableTables.contains("provider_request_payloads"))
        // A late auxiliary request cannot recreate the deleted conversation's retained inputs.
        let recorder = ProviderUsageRecorder(service: workService, source: "auto-title", sessionID: session.id, space: .work)
        var request = URLRequest(url: URL(string: "http://localhost/capture")!); request.httpBody = Data("{}".utf8)
        await #expect(throws: LLMError.self) {
            _ = try await recorder.beginAttempt(providerID: UUID(), model: "fixture", providerName: "Fixture", request: request, credential: "")
        }
        #expect(try await workService.getRecords().count == 1)
        // Task-local routing cannot write a personal request through a work recorder.
        let unbound = ProviderUsageRecorder(service: workService, source: "fixture", space: .work)
        let frozenRequest = request
        await #expect(throws: LLMError.self) {
            try await ProviderRequestContext.$current.withValue(ProviderRequestMetadata(space: .personal)) {
                _ = try await unbound.beginAttempt(providerID: UUID(), model: "fixture", providerName: "Fixture", request: frozenRequest, credential: "")
            }
        }
        await #expect(throws: LLMError.self) {
            _ = try await unbound.beginAttempt(providerID: UUID(), model: "fixture", providerName: "Fixture", request: frozenRequest, credential: "", transportSpace: .personal)
        }
    }

    @Test("A failed capture transaction rolls back the receipt and never sends inference")
    func failedCapturePreventsSending() async throws {
        let queue = try queue(), path = "unsent/\(UUID().uuidString)"
        try await queue.write { db in try db.drop(table: "provider_request_payloads") }
        let provider = provider(queue: queue, path: path)
        await #expect(throws: LLMError.self) {
            _ = try await provider.generate(prompt: "Must be retained", config: .init(maxTokens: 1024))
        }
        #expect(RequestCaptureProtocol.observed.values(for: "http://localhost/\(path)").isEmpty)
        #expect(try await UsageService(databaseQueue: queue).getRecords().isEmpty)
    }

    @Test("Auxiliary workflows can retain an identity before creating a chat row")
    func auxiliaryIdentity() async throws {
        let queue = try queue(), service = UsageService(databaseQueue: queue), sessionID = UUID()
        let recorder = ProviderUsageRecorder(service: service, source: "native-app-flow", sessionID: sessionID, space: .work)
        var request = URLRequest(url: URL(string: "http://localhost/capture")!)
        request.httpBody = Data("{}".utf8)
        let id = try await recorder.beginAttempt(providerID: UUID(), model: "fixture", providerName: "Fixture", request: request, credential: "")
        #expect(try await service.requestSnapshot(id: id.uuidString) != nil)
    }
}

@Suite("Native request inspection", .serialized, .appKitHost)
@MainActor
struct ProviderRequestInspectorHostTests {
    @Test("The inspector displays and copies the entire retained request into an isolated pasteboard")
    func fullBodyAndCopy() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = UsageService(databaseQueue: queue)
        let session = ChatSession(title: "Inspection fixture")
        try await SessionService(databaseQueue: queue).save(session)
        let recorder = ProviderUsageRecorder(service: service, source: "fixture", sessionID: session.id, space: .work)
        var request = URLRequest(url: URL(string: "http://localhost/capture")!)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let end = "END-OF-COMPLETE-REQUEST"
        request.httpBody = try JSONSerialization.data(withJSONObject: ["prompt": String(repeating: "long input ", count: 25_000) + end])
        let id = try await recorder.beginAttempt(providerID: UUID(), model: "fixture", providerName: "Fixture", request: request, credential: "sk-not-retained")
        let record = try #require(try await service.getRecords().first)
        let snapshot = try #require(try await service.requestSnapshot(id: id.uuidString))
        let expected = String(decoding: try snapshot.exportJSON(), as: UTF8.self)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 680), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: UsageRequestInspector(record: record, scope: hub.scope(for: .work), pasteboard: pasteboard))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        var nativeText: NSTextView?
        for _ in 0..<150 {
            window.contentView?.layoutSubtreeIfNeeded()
            nativeText = window.contentView.flatMap { descendants($0).compactMap { $0 as? NSTextView }.first { $0.string.contains(end) } }
            if nativeText != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let text = try #require(nativeText)
        #expect(text.string == expected && !text.isEditable && text.isSelectable)
        let content = try #require(window.contentView)
        var target: (any NSAccessibilityProtocol)?
        var nativeTarget: NSButton?
        for _ in 0..<150 {
            content.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            // SwiftUI's bordered buttons can expose their action on the native control
            // rather than the hosting view's accessibility bridge in a SwiftPM host.
            nativeTarget = descendants(content).compactMap { $0 as? NSButton }.first {
                $0.identifier?.rawValue == "usage.request.copy" || $0.title == L.string("usage.request.copy") ||
                    $0.accessibilityLabel() == L.string("usage.request.copy")
            }
            target = accessibilityNodes(content).first {
                $0.accessibilityIdentifier() == "usage.request.copy" ||
                    ($0.accessibilityRole() == .button &&
                        ($0.accessibilityLabel() == L.string("usage.request.copy") || $0.accessibilityTitle() == L.string("usage.request.copy")))
            }
            if target != nil || nativeTarget != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if let button = nativeTarget {
            #expect(button.isEnabled)
            button.performClick(nil)
        } else if let target {
            #expect(target.accessibilityPerformPress())
        } else {
            try await window.clickRenderedText(L.string("usage.request.copy"))
        }
        for _ in 0..<150 {
            if pasteboard.string(forType: .string) == expected { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(pasteboard.string(forType: .string) == expected)
        try await SessionService(databaseQueue: queue).delete(id: session.id)
        for _ in 0..<150 {
            if !descendants(content).contains(where: { ($0 as? NSTextView)?.string.contains(end) == true }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!descendants(content).contains { ($0 as? NSTextView)?.string.contains(end) == true })
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func accessibilityNodes(_ view: NSView) -> [any NSAccessibilityProtocol] {
        var visited = Set<ObjectIdentifier>()
        func visit(_ object: AnyObject, depth: Int = 0) -> [any NSAccessibilityProtocol] {
            guard depth < 50, visited.insert(ObjectIdentifier(object)).inserted else { return [] }
            var result: [any NSAccessibilityProtocol] = []
            if let node = object as? any NSAccessibilityProtocol {
                result.append(node)
                for child in node.accessibilityChildren() ?? [] { result += visit(child as AnyObject, depth: depth + 1) }
            }
            if let native = object as? NSView {
                for child in native.subviews { result += visit(child, depth: depth + 1) }
            }
            return result
        }
        return visit(view)
    }
}

private final class RequestCaptureProtocol: URLProtocol, @unchecked Sendable {
    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l9sAAAAASUVORK5CYII="
    final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String: [Data]] = [:]
        func append(_ body: Data, url: String) { lock.withLock { bodies[url, default: []].append(body) } }
        func values(for url: String) -> [Data] { lock.withLock { bodies[url] ?? [] } }
    }
    static let observed = Observed()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream, data.isEmpty {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let url = request.url!, path = url.path
        Self.observed.append(data, url: url.absoluteString)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let retry = path.hasPrefix("/retry/") && (body["max_tokens"] as? Int ?? 0) > 1024
        let streaming = body["stream"] as? Bool == true
        let payload: String
        if retry { payload = #"{"error":{"message":"the valid range of max_tokens is [1, 1024]"}}"# }
        else if path.contains("/images/") {
            payload = "{\"data\":[{\"b64_json\":\"\(Self.png)\"}],\"usage\":{\"input_tokens\":3,\"output_tokens\":1}}"
        } else if path.hasSuffix("/audio/transcriptions") {
            payload = #"{"text":"ok","segments":[]}"#
        } else if path.hasSuffix("/responses") {
            payload = #"{"id":"resp_fixture","status":"completed","output":[{"type":"message","id":"msg_fixture","role":"assistant","content":[{"type":"output_text","text":"ok"}]}],"usage":{"input_tokens":3,"output_tokens":1}}"#
        } else if path.hasSuffix("/messages") {
            payload = #"{"id":"msg_fixture","type":"message","role":"assistant","content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":1}}"#
        } else if streaming {
            payload = "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}],\"usage\":{\"prompt_tokens\":3,\"completion_tokens\":1}}\n\n" +
                (path.hasPrefix("/interrupted/") ? "" : "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
        } else { payload = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":1}}"# }
        let response = HTTPURLResponse(url: url, statusCode: retry ? 400 : 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": streaming ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
