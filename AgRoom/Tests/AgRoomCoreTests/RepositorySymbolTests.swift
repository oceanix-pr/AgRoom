import Foundation
import Testing
@testable import AgRoomCore

struct RepositorySymbolTests {
    @Test("LSP framing is incremental and rejects ambiguous or oversized frames")
    func framing() throws {
        let frame = try SourceKitLSPTransport.Framer.encode(["id": 1, "result": "中文"])
        var framer = SourceKitLSPTransport.Framer(), packets: [Data] = []
        for byte in frame {
            try Data([byte]).withUnsafeBytes { try framer.feed($0) }
            while let packet = try framer.nextFrame() { packets.append(packet) }
        }
        #expect(packets.count == 1)
        let object = try #require(JSONSerialization.jsonObject(with: packets[0]) as? [String: Any])
        #expect(object["result"] as? String == "中文")
        try (frame + frame).withUnsafeBytes { try framer.feed($0) }
        #expect(try framer.nextFrame() == packets[0])
        #expect(try framer.nextFrame() == packets[0])
        #expect(try framer.nextFrame() == nil)
        #expect(throws: ToolExecutionFailure.self) { try Data("Content-Length: 1\r\nContent-Length: 2\r\n\r\nx".utf8).withUnsafeBytes { try framer.feed($0) }; _ = try framer.nextFrame() }
        var large = SourceKitLSPTransport.Framer()
        #expect(throws: ToolExecutionFailure.self) { try Data("Content-Length: 9999999999\r\n\r\n".utf8).withUnsafeBytes { try large.feed($0) }; _ = try large.nextFrame() }
    }

    @Test("Text navigation never starts LSP and native navigation retains host execution approval")
    func permissionsAndFallback() async throws {
        let f = try CodingWorkflowTests.Fixture(); defer { try? FileManager.default.removeItem(at: f.base) }
        _ = try f.file("Account.swift", "struct Account {}\nlet value = Account()\n")
        let tool = RepositorySymbolsTool(reader: f.reader, space: .work, query: { _ in
            Issue.record("Text backend must not start a process"); throw CancellationError()
        })
        let text = #"{"action":"definitions","path":"Account.swift","line":2,"column":13}"#
        let native = #"{"action":"definitions","backend":"sourcekit_lsp","path":"Account.swift","line":2,"column":13}"#
        #expect(tool.permissionClass(argumentsJSON: text) == .readOnly)
        #expect(!tool.requiresConfirmation(argumentsJSON: text))
        let engine = DispatcherEngine(tools: [tool], systemPrompt: "fixture", permissionPolicy: .init(mode: .readOnly, fileAreaPolicy: nil))
        guard case .finished(let report, _, _, _, _, _, _) = try await engine.executeCommand(.init(id: "text", name: "repo_symbols", argumentsJSON: text)) else {
            Issue.record("Text navigation should run without approval"); return
        }
        #expect(report.contains("\"semantic\":false") && report.contains("Account.swift"))
        #expect(tool.permissionClass(argumentsJSON: native) == .codeExecution)
        #expect(tool.requiresHardConfirmation(argumentsJSON: native))
        for mode in [PermissionMode.readOnly, .workspaceWrite] {
            let denied = PermissionPolicy(mode: mode, fileAreaPolicy: nil).assess(toolName: "repo_symbols",
                permissionClass: tool.permissionClass(argumentsJSON: native), argumentsJSON: native, skillWorkspace: nil)
            guard case .deny = denied else { Issue.record("Host LSP must be denied in \(mode)"); continue }
        }
        let host = DispatcherEngine(tools: [tool], systemPrompt: "fixture", permissionPolicy: .init(mode: .dangerFullAccess, fileAreaPolicy: nil))
        guard case .needsConfirmation = try await host.executeCommand(.init(id: "native", name: "repo_symbols", argumentsJSON: native)) else {
            Issue.record("Native project query must require fresh confirmation"); return
        }
        #expect(host.pendingAutoReviewRequest()?.requirement.kind == .hard)
        await #expect(throws: (any Error).self) {
            try await tool.execute(argumentsJSON: #"{"action":"read_symbol","symbol":"Account","path":"../escape.swift"}"#)
        }
    }

    @Test("Semantic locations are scoped; symbol reads retain a current digest and evidence identity")
    func scopedResults() async throws {
        let f = try CodingWorkflowTests.Fixture(); defer { try? FileManager.default.removeItem(at: f.base) }
        let file = try f.file("Account.swift", "struct Account {\n let value = 1\n}\n")
        let tool = RepositorySymbolsTool(reader: f.reader, space: .work, query: { request in
            if request.method == "textDocument/documentSymbol" {
                return Data(#"[{"name":"Account","range":{"start":{"line":0,"character":0},"end":{"line":2,"character":1}}}]"#.utf8)
            }
            return try JSONSerialization.data(withJSONObject: [
                ["uri": file.absoluteString, "range": ["start": ["line": 0, "character": 7], "end": ["line": 0, "character": 14]]],
                ["uri": "file:///etc/passwd", "range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 1]]]
            ])
        })
        let definitions = try await tool.execute(argumentsJSON: #"{"action":"definitions","backend":"sourcekit_lsp","path":"Account.swift","line":1,"column":8}"#)
        let object = try #require(JSONSerialization.jsonObject(with: Data(definitions.utf8)) as? [String: Any])
        #expect((object["locations"] as? [Any])?.count == 1 && object["excluded_locations"] as? Int == 1)
        #expect(!definitions.contains("passwd"))
        #expect((object["index_status"] as? [String: Any])?["complete"] as? Bool == false)
        let read = try await tool.execute(argumentsJSON: #"{"action":"read_symbol","backend":"sourcekit_lsp","symbol":"Account","path":"Account.swift"}"#)
        let page = try JSONDecoder().decode(FilesReadRangeTool.Page.self, from: Data(read.utf8))
        #expect(page.lines.count == 3 && page.sha256.count == 64)
        let messages: [EngineMessage] = [.init(role: .assistant, text: "", toolCalls: [
            .init(id: "c", name: "tools_invoke", argumentsJSON: #"{"name":"repo_symbols","arguments_json":"{}"}"#)]),
            .init(role: .toolResult, text: read, toolCallId: "c")]
        #expect(RepositoryEvidence.references(in: messages).first?.symbol == "Account")
        #expect(TokenEstimator.breakdown(messages: messages, tools: []).sourceEvidence > 0)
    }

    @Test("A changed source invalidates a semantic lookup and cancellation never becomes text success")
    func staleAndCancelled() async throws {
        let f = try CodingWorkflowTests.Fixture(); defer { try? FileManager.default.removeItem(at: f.base) }
        let file = try f.file("Value.swift", "let value = 1\n")
        let args = #"{"action":"references","backend":"sourcekit_lsp","path":"Value.swift","line":1,"column":5}"#
        let stale = RepositorySymbolsTool(reader: f.reader, space: .work, query: { _ in
            try Data("let value = 2\n".utf8).write(to: file); return Data("[]".utf8)
        })
        await #expect(throws: ToolExecutionFailure.self) { try await stale.execute(argumentsJSON: args) }
        let cancelled = RepositorySymbolsTool(reader: f.reader, space: .work, query: { _ in throw CancellationError() })
        await #expect(throws: CancellationError.self) { try await cancelled.execute(argumentsJSON: args) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGROOM_TEST_SOURCEKIT_LSP"] == "1"))
    func realSourceKitSymbolRead() async throws {
        let f = try CodingWorkflowTests.Fixture(); defer { try? FileManager.default.removeItem(at: f.base) }
        _ = try f.file("Account.swift", "struct Account {\n let balance = 42\n}\n")
        let scopedReader = try RepositoryReader(root: f.reader.root, service: f.service.scoped(to: [f.reader.root]), space: .work)
        let tool = RepositorySymbolsTool(reader: scopedReader, space: .work)
        let read = try await tool.execute(argumentsJSON: #"{"action":"read_symbol","backend":"sourcekit_lsp","path":"Account.swift","symbol":"Account"}"#)
        let object = try #require(JSONSerialization.jsonObject(with: Data(read.utf8)) as? [String: Any])
        #expect(object["backend"] as? String == "sourcekit_lsp")
        #expect(object["symbol"] as? String == "Account")
        #expect((object["lines"] as? [Any])?.count == 3)
        _ = try f.file("Account.swift", "struct UpdatedAccount {\n let balance = 43\n}\n")
        let updated = try await tool.execute(argumentsJSON: #"{"action":"read_symbol","backend":"sourcekit_lsp","path":"Account.swift","symbol":"UpdatedAccount"}"#)
        let second = try #require(try JSONSerialization.jsonObject(with: Data(updated.utf8)) as? [String: Any])
        #expect(second["backend"] as? String == "sourcekit_lsp")
        #expect(second["symbol"] as? String == "UpdatedAccount")
    }
}

extension RepositorySymbolTests {
    @Test("A real LSP mount reclaims stale work without following symlinks or removing leased directories",
          .enabled(if: ProcessInfo.processInfo.environment["AGROOM_TEST_SOURCEKIT_LSP"] == "1"))
    func leasedCacheCleanup() async throws {
        let f = try CodingWorkflowTests.Fixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        let caches = try SafeDirectoryHandle(url: f.base.appendingPathComponent("caches"), create: true)
        let root = try caches.kernelURL()
        let stale = "lsp-" + UUID().uuidString, active = "lsp-" + UUID().uuidString, link = "lsp-" + UUID().uuidString
        _ = try caches.child(stale, create: true)
        let lease = try caches.child(active, create: true)
        try #require(flock(lease.fd, LOCK_EX | LOCK_NB) == 0)
        defer { flock(lease.fd, LOCK_UN) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(link), withDestinationURL: f.reader.root)
        let text = "struct Sample { let n = 7 }\n"
        let file = try f.file("Sample.swift", text)
        let response = try await SourceKitLSPTransport.query(.init(root: f.reader.root, file: file, text: text,
            method: "textDocument/documentSymbol", line: 0, character: 0, space: .personal, cacheRoot: root))
        defer { SourceKitLSPTransport.invalidate(.personal) }
        #expect(String(decoding: response, as: UTF8.self).contains("Sample"))
        let names = try caches.names(limit: 100)
        #expect(!names.contains(stale) && names.contains(active) && names.contains(link) && names.contains("clang-modules"))
        let scratch = try #require(names.first { $0.hasPrefix("lsp-") && $0 != active && $0 != link })
        SourceKitLSPTransport.invalidate(.personal)
        let deadline = Date().addingTimeInterval(5)
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(scratch).path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(scratch).path))
    }
}
