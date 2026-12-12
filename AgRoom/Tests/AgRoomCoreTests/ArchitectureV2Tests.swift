import Foundation
import GRDB
import Testing
@testable import AgRoomCore

@Suite("Second architecture review")
struct ArchitectureV2Tests {
    @Test("Every user table has an explicit portability or local recovery policy; note versions migrate in ascending order")
    func backupSchema() throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        try db.read { db in
            let tables = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'"))
            let policies = Set(SpaceDatabaseBackupStore.portableTables).union(SpaceDatabaseBackupStore.coreTables)
                .union(SpaceDatabaseBackupStore.privateRecoveryTables).union(SpaceDatabaseBackupStore.rebuildableTables)
            #expect(tables.subtracting(policies).sorted().isEmpty)
            #expect(policies.subtracting(tables).isSubset(of: ["chat_message_quarantine"])) // Created only when a damaged legacy row is found.
            let names = ["v1_notes", "v2_note_transcription", "v3_note_workflows", "v4_note_voiceprints", "v5_note_capture_reports"]
            let migrations = try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid").filter(names.contains)
            #expect(migrations == names)
        }
    }
}

extension ArchitectureV2Tests {
    @Test("Consecutive LSP exchanges flush server replies and retain trailing frames from a single pipe write")
    func coalescedLSP() async throws {
        let receipt = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: receipt) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", #"""
        import json, os, sys
        def read():
            header = sys.stdin.buffer.readline()
            assert header.startswith(b"Content-Length:")
            assert sys.stdin.buffer.readline() == b"\r\n"
            return json.loads(sys.stdin.buffer.read(int(header.split(b":")[1])))
        def frame(message):
            body = json.dumps(message).encode()
            return b"Content-Length: %d\r\n\r\n" % len(body) + body
        assert read()["id"] == 1
        burst = [{"method":"workspace/configuration","id":"config","params":{"items":[{}]}},
                 {"id":1,"result":"first"}, {"method":"log"},
                 {"method":"workspace/applyEdit","id":"edit"}]
        os.write(1, b"".join(map(frame, burst)))
        reply = read()
        assert reply["id"] == "config" and reply["result"] == [None]
        open(sys.argv[1], "xb").close()
        batch = [read(), read()]
        assert any(m["id"] == 2 for m in batch)
        assert any(m["id"] == "edit" and m["result"] == {"applied":False} for m in batch)
        os.write(1, frame({"id":2, "result":"second"}))
        """#, receipt.path]
        let channel = try ManagedSubprocessChannel(process: process, framer: SourceKitLSPTransport.Framer(),
            label: "fixture.lsp", outgoingLimit: 16384, drainErrors: true)
        defer { channel.close() }
        func exchange(_ id: Int) throws -> String {
            let response = try SourceKitLSPTransport.exchange(channel, [["method": "query", "id": id]], id: id,
                deadline: ProcessInfo.processInfo.systemUptime + 5, cancelled: { false })
            return try JSONDecoder().decode(String.self, from: response)
        }
        #expect(try exchange(1) == "first")
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: receipt.path), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(FileManager.default.fileExists(atPath: receipt.path))
        #expect(try exchange(2) == "second")
    }

    @Test("Cancelling a live provider after its first summary token preserves the stored note and workflow stage")
    func partialSummaryCancellation() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let store = NoteStore(databaseQueue: db)
        var note = WorkNote(title: "Original")
        note.text = "Meeting source"
        note.summaries = [.init(text: "Original summary")]
        let saved = try await store.save(note)
        let job = try await store.enqueueWorkflow(note: saved, mediaID: nil, settings: .init(), summaryPrompt: "Summarize", steps: [.summary])
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UnfinishedSummaryProtocol.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        let provider = CloudProvider(config: .init(name: "Fixture", endpoint: "http://127.0.0.1:64072/v1/chat/completions", model: "fixture"),
                                     apiKey: "fixture", session: network)
        let preview = SummaryPreview()
        let generation = NoteGenerationSession(provider: provider) { await preview.update($0) }
        let runner = NoteWorkflowRunner(store: store) { source, prompt in try await generation.generate(source, prompt: prompt) }
        let task = Task { try await runner.run(id: job.id, progress: { _ in }) }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(4)
        while await preview.text.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await preview.text == "unfinished")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await store.get(id: saved.id) == saved)
        #expect(try await store.workflows().first?.stage == 0)
    }

    @Test("Split Unicode and CRLF, comments, named multiline events and an unterminated final event")
    func sseFraming() throws {
        let wire = Data("\u{feff}: pulse\r\nevent: message\rdata: 大\ndata: 家\r\n\r\ndata: final".utf8)
        var parser = SSEFrameStream.Parser(maxEventBytes: 64, maxTotalBytes: wire.count)
        var frames: [SSEFrameStream.Frame] = []
        for byte in wire {
            try parser.feed(Data([byte]))
            while let frame = try parser.nextFrame() { frames.append(frame) }
        }
        while let frame = try parser.nextFrame(eof: true) { frames.append(frame) }
        #expect(frames == [.comment, .event(name: "message", data: Data("大\n家".utf8)), .event(name: nil, data: Data("final".utf8))])
        #expect(throws: LLMError.self) { try parser.feed(Data([10])) }
    }

    @Test("Sessions are isolated by normalized origin, transport policy and space and carry no ambient state")
    func transportIsolation() throws {
        let pool = ScopedHTTPTransportPool()
        let url = try #require(URL(string: "https://EXAMPLE.com:443/a"))
        let key = ScopedHTTPTransportPool.Key(space: .personal, url: url, policy: .cloud)
        let personal = try pool.session(for: key)
        let same = try #require(URL(string: "https://example.com/b"))
        #expect(try pool.session(for: .init(space: .personal, url: same, policy: .cloud)) === personal)
        let work = ScopedHTTPTransportPool.Key(space: .work, url: url, policy: .cloud)
        let workSession = try pool.session(for: work)
        #expect(try workSession !== personal && pool.session(for: .init(space: nil, url: url, policy: .cloud)) !== personal)
        #expect(try pool.session(for: .init(space: .personal, url: url, policy: .mcp(timeout: 15))) !== personal)
        let local = try #require(URL(string: "http://127.0.0.1:8080"))
        let direct = try pool.session(for: .init(space: .personal, url: local, policy: .mcp(timeout: 12))).configuration
        #expect(direct.connectionProxyDictionary?["HTTPEnable"] as? Int == 0 && direct.timeoutIntervalForRequest == 12)
        let c = personal.configuration
        #expect(c.urlCache == nil && c.httpCookieStorage == nil && c.urlCredentialStorage == nil && !c.httpShouldSetCookies)
        #expect(c.timeoutIntervalForRequest == 3600 && c.timeoutIntervalForResource == 3600)
        pool.invalidate(space: .personal)
        #expect(try pool.session(for: key) !== personal && pool.session(for: work) === workSession)
        pool.invalidateAll()
        #expect(try pool.session(for: work) !== workSession)
    }

    @Test("Superseded artifact bodies are released and clearing one task retains the other")
    func blackboardRetention() async {
        let board = TeamBlackboard(), task = UUID(), sub = UUID(), other = UUID()
        let first = await board.commit(taskID: task, subtaskID: sub, producer: "a", drafts: [.init(title: "a", content: String(repeating: "a", count: 90000))])
        let second = await board.commit(taskID: task, subtaskID: sub, producer: "b", drafts: [.init(title: "b", content: "current")])
        await board.commit(taskID: other, subtaskID: sub, producer: "c", drafts: [.init(title: "c", content: "separate")])
        #expect(await board.artifacts(for: task) == second)
        #expect(await board.references(for: task) == (first + second).map(\.ref))
        #expect(second.first?.version == 2)
        await board.removeAll(for: task)
        #expect(await board.references(for: task).isEmpty)
        #expect(await board.artifacts(for: other).first?.content == "separate")
    }

    @Test("Embedding frames skip blanks and stay on scalar boundaries even for dense input")
    func embeddingBudget() throws {
        #expect(KnowledgeEmbeddingExecutor.embeddingFrame("\t \u{0000}\n", isQuery: true) == nil)
        for query in [true, false] {
            let data = try #require(KnowledgeEmbeddingExecutor.embeddingFrame(String(repeating: "<\\/+🪴>你", count: 4000), isQuery: query))
            #expect(data.count <= 1896 && String(data: data, encoding: .utf8) != nil)
        }
    }
}

private actor SummaryPreview {
    var text = ""
    func update(_ value: String) { text = value }
}

private final class UnfinishedSummaryProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("data: {\"choices\":[{\"delta\":{\"content\":\"unfinished\"}}]}\n\n".utf8))
    }
    override func stopLoading() {}
}

extension ArchitectureV2Tests {
    @Test("Loopback observes keep-alive reuse within a space and distinct sockets across spaces", .responsiveExecutor)
    func physicalConnections() async throws {
        let portFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: portFile) }
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", #"""
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        import sys
        class Peer(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def do_GET(self):
                data = str(self.client_address[1]).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            def log_message(self, *args): pass
        server = ThreadingHTTPServer(("127.0.0.1", 0), Peer)
        with open(sys.argv[1], "x") as port: port.write(str(server.server_port))
        server.serve_forever()
        """#, portFile.path]
        try server.run()
        defer { if server.isRunning { server.terminate() }; server.waitUntilExit() }
        let deadline = Date().addingTimeInterval(5)
        var port: Int?
        while port == nil, server.isRunning, Date() < deadline {
            port = (try? String(contentsOf: portFile, encoding: .utf8)).flatMap(Int.init)
            if port == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let address = try #require(port)
        let url = try #require(URL(string: "http://127.0.0.1:\(address)/peer"))
        let pool = ScopedHTTPTransportPool()
        defer { pool.invalidateAll() }
        func peer(_ space: AppSpace) async throws -> Data {
            let session = try pool.session(for: .init(space: space, url: url, policy: .cloud))
            return try await session.data(for: URLRequest(url: url, timeoutInterval: 3)).0
        }
        let first = try await peer(.personal), second = try await peer(.work)
        #expect(!first.isEmpty && first != second)
        #expect(try await peer(.personal) == first)
        pool.invalidate(space: .personal)
        #expect(try await peer(.work) == second)
        #expect(try await peer(.personal) != first)
    }

    @Test("A nonstatic inference worker reaps its real child when released")
    func releasesWorker() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let program = #"""
        import os, struct, sys
        while True:
            header = sys.stdin.buffer.read(4)
            if not header: break
            size, = struct.unpack(">I", header)
            sys.stdin.buffer.read(size)
            answer = str(os.getpid()).encode()
            os.write(1, struct.pack(">I", len(answer)) + answer)
        """#
        try program.write(to: fixture, atomically: true, encoding: .utf8)
        var worker: IdleExpiringProcessWorker? = .init(label: "fixture.worker")
        weak var observed = worker
        let reply = try await worker?.request([Data([1])], configuration: .init(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            model: fixture, identity: "test"), timeout: 5, limit: 16)
        let data = try #require(reply?.first)
        let pid = try #require(Int32(String(decoding: data, as: UTF8.self)))
        #expect(kill(pid, 0) == 0)
        worker = nil
        let deadline = Date().addingTimeInterval(5)
        while kill(pid, 0) == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(observed == nil && kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test("Excessive escaped input returns to routing fallback before opening model files")
    func intentBudget() async throws {
        let unused = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let router = LocalIntentRouter(modelURL: unused, executableURL: unused)
        #expect(try await router.classify(query: String(repeating: "<>", count: 1800)) == nil)
    }

    @Test("Private snapshots externalize large SQLite text, reject changed rows and roll back as text")
    func privateTextRecovery() async throws {
        let source = try DatabaseQueue(), target = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(source)
        try DatabaseBootstrap.prepareSpace(target)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let content = String(repeating: "旧文本🪴", count: 12000)
        var agent = Agent(name: "Fixture", systemPrompt: content)
        let targetAgents = AgentService(databaseQueue: target)
        try await targetAgents.save(agent)
        agent.systemPrompt = String(repeating: "新内容", count: 12000)
        try await AgentService(databaseQueue: source).save(agent)
        let archive = try await SpaceDatabaseBackupStore(queue: source, space: "work").export()
        let store = SpaceDatabaseBackupStore(queue: target, space: "work", blobs: .init(root: directory))
        let plan = try await store.plan(archive, sourceSpace: "work")
        let table = try #require(plan.before.tables.first { $0.name == "agents" })
        #expect(table.rows.joined().contains { if case .textFile = $0 { true } else { false } })
        let committed = try await store.apply(plan) { _ in }
        try await store.verify(committed)
        let saved = agent
        agent.systemPrompt += " edited"
        try await targetAgents.save(agent)
        await #expect(throws: MaintenanceError.self) { try await store.rollback(committed) }
        try await targetAgents.save(saved)
        try await store.rollback(committed)
        #expect(try await targetAgents.getAll().first?.systemPrompt == content)
    }

    @Test("Disclosure order survives stale session saves and restarts while the system prefix stays stable")
    func persistentToolOrder() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let sessions = SessionService(databaseQueue: db), session = ChatSession(title: "Tool order")
        try await sessions.save(session)
        let all = ["z_tool", "a_tool", "m_tool"].map { DisclosureProbe(name: $0) }
        let old = DispatcherEngine(tools: all, systemPrompt: "Stable", toolDisclosure: .intentRouted(["z_tool"]),
            disclosedToolNames: ["z_tool"], persistDisclosures: { found in _ = try await sessions.mergeDisclosedTools(id: session.id, appending: found) })
        _ = try await sessions.mergeDisclosedTools(id: session.id, appending: ["z_tool"])
        let before = old.publishedToolDefinitions.map(\.name)
        let search = try #require(old.toolsByName["tools_search"])
        for tool in ["m_tool", "a_tool", "a_tool"] {
            _ = try await search.execute(argumentsJSON: "{\"query\":\"\(tool)\",\"limit\":1}")
        }
        let discovered = old.effectiveTools().map(\.name)
        #expect(discovered == before + ["m_tool", "a_tool"])
        let snapshot = try JSONDecoder().decode(EngineRunSnapshot.self, from: JSONEncoder().encode(old.takeSnapshot()))
        #expect(snapshot.disclosedToolNames == discovered)
        try await sessions.save(session)
        let restored = try #require(try await SessionService(databaseQueue: db).getAll().first)
        #expect(restored.disclosedToolNames == ["z_tool", "m_tool", "a_tool"])
        let rebuilt = DispatcherEngine(tools: all, systemPrompt: "Stable", toolDisclosure: .intentRouted(Set(restored.disclosedToolNames)),
            disclosedToolNames: restored.disclosedToolNames)
        #expect(rebuilt.systemPrompt == old.systemPrompt && rebuilt.publishedToolDefinitions.map(\.name) == discovered)
    }
}

private struct DisclosureProbe: DispatcherTool {
    let name: String
    let requiresConfirmation = false
    var sideEffectClass: ToolSideEffectClass { .readOnly }
    var definition: ToolDefinition { .init(name: name, description: name, parametersSchemaJSON: #"{"type":"object","properties":{}}"#) }
    func execute(argumentsJSON: String) async throws -> String { name }
}

extension ArchitectureV2Tests {
    @Test("Legacy reversed note migrations retain their identifiers and existing note data")
    func legacyMigrationOrder() async throws {
        let queue = try DatabaseQueue()
        var old = DatabaseMigrator()
        old.registerMigration("v5_note_capture_reports") { db in
            try NoteStore.createSchema(db); try NoteStore.createCaptureReportSchema(db)
        }
        old.registerMigration("v4_note_voiceprints") { try NoteStore.createVoiceprintSchema($0) }
        old.registerMigration("v3_note_workflows") { try NoteStore.createWorkflowSchema($0) }
        old.registerMigration("v2_note_transcription") { try NoteStore.createTranscriptionSchema($0) }
        old.registerMigration("v1_notes") { try NoteStore.createSchema($0) }
        try old.migrate(queue)
        let note = WorkNote(title: "Existing note")
        let value = try JSONEncoder().encode(note)
        try await queue.write { db in
            try db.execute(sql: "INSERT INTO notes (id, title, searchText, revision, archived, pinned, updatedAt, contents) VALUES (?, ?, '', 0, 0, 0, ?, ?)",
                           arguments: [note.id.uuidString, note.title, note.updatedAt, value])
        }
        try DatabaseBootstrap.prepareSpace(queue)
        #expect(try await NoteStore(databaseQueue: queue).get(id: note.id)?.title == note.title)
        let ids = try await queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid LIMIT 5") }
        #expect(ids.first == "v5_note_capture_reports" && ids.last == "v1_notes")
    }
}

extension ArchitectureV2Tests {
    @Test("Worker shutdown interrupts an active pipe read before its original inference deadline")
    func interruptActiveWorker() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("wait.py"), ready = folder.appendingPathComponent("ready")
        try #"""
        import pathlib, sys, time
        sys.stdin.buffer.read(5)
        pathlib.Path(__file__).with_name("ready").touch()
        time.sleep(60)
        """#.write(to: file, atomically: true, encoding: .utf8)
        let worker = IdleExpiringProcessWorker(label: "fixture.blocked")
        let task = Task { try await worker.request([Data([1])], configuration: .init(executable: URL(fileURLWithPath: "/usr/bin/python3"),
            model: file, identity: "blocked"), timeout: 15, limit: 16) }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(4)
        while !FileManager.default.fileExists(atPath: ready.path), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        let start = ProcessInfo.processInfo.systemUptime
        worker.shutdown()
        #expect(ProcessInfo.processInfo.systemUptime - start < 3)
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
}
