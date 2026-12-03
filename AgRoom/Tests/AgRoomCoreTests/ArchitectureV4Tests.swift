import Foundation
import GRDB
import Synchronization
import Testing
@testable import AgRoomCore

@Suite("Fourth-round architecture regressions")
struct ArchitectureV4Tests {
    @Test("Final recording progress survives output teardown and rotation is driven by size")
    func recording() {
        var heartbeat = NoteStreamHeartbeat()
        let start = Date()
        heartbeat.touch(at: start)
        #expect(heartbeat.timedOut(at: start.addingTimeInterval(13)))
        heartbeat.touch(at: start.addingTimeInterval(12)) // only a screen keepalive arrived
        #expect(!heartbeat.timedOut(at: start.addingTimeInterval(20)))
        var progress = NoteScreenProgress()
        let now = progress.startedAt.addingTimeInterval(61)
        #expect(progress.failure(now: now, duration: 0, bytes: 32) == .invalidContent)
        #expect(progress.failure(now: now, duration: 60, bytes: 32) == nil)
        #expect(!NoteScreenProgress.shouldRotate(bytes: 80 * 1024 * 1024 - 1))
        #expect(NoteScreenProgress.shouldRotate(bytes: 80 * 1024 * 1024))
        progress.finish(duration: 60, bytes: 80 * 1024 * 1024)
        #expect(progress.failure(now: now, duration: 0, bytes: 0) == nil)
        progress.finish(duration: 0, bytes: 0)
        #expect(progress.failure(now: now, duration: 0, bytes: 0) == .invalidContent)
    }

    @Test("Single-character and prefix searches survive a blocked rebuild and exclude obsolete postings")
    func pendingSearch() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = KnowledgeService(databaseQueue: queue)
        let item = KnowledgeItem(title: "旅行计划", content: "Transport November")
        try await service.save(item)
        for token in ["旅", "nov"] {
            #expect(try await service.searchCandidates(tokens: [token], limit: 3).map(\.id) == [item.id])
        }
        try await queue.write { db in
            #expect(try String.fetchOne(db, sql: "SELECT contentHash FROM knowledge_items") == KnowledgeService.contentHash(item.content))
            let plan = try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM knowledge_items WHERE (contentHash=? OR contentHash IS NULL) AND content=?", arguments: ["hash", "x"])
            #expect(plan.contains { ($0["detail"] as String).contains("idx_knowledge_items_content_hash") })
            try db.execute(sql: "UPDATE knowledge_items SET title='公园地图',content='November weather'")
        }
        let lease = try ResourceMaintenance.Lease(key: queue.maintenanceKey, exclusive: true)
        defer { withExtendedLifetime(lease) {} }
        for token in ["园", "weat"] {
            #expect(try await service.searchCandidates(tokens: [token], limit: 3).map(\.id) == [item.id])
        }
        #expect(try await service.searchCandidates(tokens: ["旅"], limit: 3).isEmpty)
        #expect(try await service.searchCandidates(tokens: ["weat"], limit: 3, allowedItemIDs: [UUID()]).isEmpty)
        #expect(try await queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM knowledge_terms_pending") } == 1)
    }

    @Test("Incremental output keeps valid UTF-8 and the first prefix until reset")
    func boundedOutput() throws {
        let buffer = BoundedStreamAccumulator(byteLimit: 7)
        buffer.append("好"); buffer.append("AB"); buffer.append("🌐"); buffer.append("Z")
        #expect(buffer.snapshot.text == "好AB" && buffer.snapshot.truncated)
        buffer.reset(); buffer.append("🌐好")
        #expect(buffer.snapshot.text == "🌐好" && !buffer.snapshot.truncated)
        let config = LLMConfig.auxiliary(maxTokens: 64, temperature: 0, systemPrompt: "classify")
        #expect(config.reasoningEffort == .fast && config.promptCachePolicy == .providerDefault && config.maxTokens == 64)
        let fenced = "<think>draft {}</think>\n```json\n[\"keep ```\"]\n```"
        #expect(try StructuredModelOutput.decode([String].self, from: fenced) == ["keep ```"])
        #expect(throws: (any Error).self) { try StructuredModelOutput.decode([String].self, from: fenced, stripReasoning: false) }
    }

    @Test("Bounded web transport isolates sessions, checks headers, truncates, fails or cancels")
    func network() async throws {
        let pool = makePublicPool()
        defer { pool.invalidateAll() }
        let origin = URL(string: "https://\(UUID().uuidString.lowercased()).invalid")!
        let policy = ScopedHTTPTransportPool.TLSPolicy.publicWeb(timeout: 30)
        let p = try pool.session(for: .init(space: .personal, url: origin, policy: policy))
        #expect(try pool.session(for: .init(space: .personal, url: origin, policy: policy)) === p)
        #expect(try pool.session(for: .init(space: .work, url: origin, policy: policy)) !== p)
        #expect(p.configuration.httpCookieStorage == nil && p.configuration.urlCache == nil)
        func get(_ leaf: String, limit: Int, _ mode: HTTPBodyChunks.Overflow) async throws -> HTTPBodyChunks.Download {
            try await HTTPBodyChunks.download(URLRequest(url: origin.appendingPathComponent(leaf)), space: .personal,
                                              limit: limit, overflow: mode, pool: pool)
        }
        let exact = try await get("ok", limit: 8, .fail)
        #expect(exact.data == Data("abcdefgh".utf8) && !exact.truncated)
        let prefix = try await get("ok", limit: 5, .truncate)
        #expect(prefix.data == Data("abcde".utf8) && prefix.truncated)
        await #expect(throws: WebDocumentError.tooLarge) { try await get("ok", limit: 5, .fail) }
        for leaf in ["binary", "status"] {
            await #expect(throws: WebDocumentError.unavailable) { try await get(leaf, limit: 8, .truncate) }
        }
        for path in ["slow-headers", "slow-body"] {
            let url = origin.appendingPathComponent(path)
            let downloading = Task { try await HTTPBodyChunks.download(URLRequest(url: url), space: .work, limit: 8, overflow: .fail, pool: pool) }
            try await ProbeWebProtocol.wait(url, stopped: false)
            downloading.cancel()
            await #expect(throws: CancellationError.self) { try await downloading.value }
            try await ProbeWebProtocol.wait(url, stopped: true)
        }
    }

    @Test("DuckDuckGo stores results only in the owning space and clears that space independently")
    func searchCache() async throws {
        let pool = makePublicPool()
        defer { pool.invalidateAll() }
        let key = UUID().uuidString
        let p = DuckDuckGoSearchChannel(space: .personal, pool: pool), w = DuckDuckGoSearchChannel(space: .work, pool: pool)
        let a = try #require(await p.search(query: key).first)
        let b = try #require(await w.search(query: key).first)
        #expect(a.title != b.title)
        #expect(await p.search(query: key).first == a)
        #expect(await w.search(query: key).first == b)
        DuckDuckGoSearchChannel.clear(space: .personal)
        #expect(await p.search(query: key).first != a)
        #expect(await w.search(query: key).first == b)
    }

    @Test("Import publishes independent files, rejects oversized inputs, directories and symbolic links")
    func boundedImport() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt"), archive = root.appendingPathComponent("attachments")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: source)
        let copy = try AttachmentService.importFile(at: source, destinationDirectory: archive)
        try Data("second".utf8).write(to: source)
        #expect(try Data(contentsOf: copy) == Data("first".utf8))
        let link = root.appendingPathComponent("alias.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        #expect(throws: SafeFileError.unsafePath) { try AttachmentService.importFile(at: link, destinationDirectory: archive) }
        #expect(throws: SafeFileError.unsafePath) { try AttachmentService.importFile(at: root, destinationDirectory: archive) }
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(AttachmentService.maximumFileBytes) + 1)
        try handle.close()
        #expect(throws: SafeFileError.tooLarge) { try AttachmentService.importFile(at: source, destinationDirectory: archive) }
        #expect(try fm.contentsOfDirectory(atPath: archive.path) == [copy.lastPathComponent])
    }

    @Test("Archive sweep preserves variations, text references, live runs, user files and other spaces")
    func orphanCleanup() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let archive = root.appendingPathComponent("personal/attachments"), audio = root.appendingPathComponent("MeetMemo")
        let work = root.appendingPathComponent("work/attachments"), project = root.appendingPathComponent("project")
        let legacy = project.appendingPathComponent(".agroom-attachments")
        for dir in [archive, work, audio, legacy] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let store = ConversationAttachmentStore(archive: archive, audio: audio)
        func file(_ dir: URL, _ name: String) throws -> URL {
            let url = dir.appendingPathComponent(name); try Data("data".utf8).write(to: url); return url
        }
        let name = "generated-" + UUID().uuidString + ".png"
        let orphan = try file(archive, name), other = try file(work, name), shared = try file(audio, "20260101000104.m4a")
        let user = try file(archive, "user-notes.txt"), keep = try file(archive, "20260101000101.txt")
        let mention = try file(archive, "20260101000102-3.pdf"), old = try file(legacy, "user-file")
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = SessionService(databaseQueue: queue), daemon = DaemonHandoffStore(baseDirectory: root.appendingPathComponent("daemon"))
        var session = ChatSession(title: "archive")
        var variant = AnswerVariation(question: "prior", content: "old")
        variant.attachments = [ChatAttachment(name: "reference", path: keep.path, isImage: false)]
        session.messages = [ChatMessage(role: .assistant, content: mention.path, variations: [variant])]
        try await service.save(session)
        let cutoff = Date().addingTimeInterval(120)
        func sweep(_ idle: Bool, _ cutoff: Date) async throws {
            try await store.prune(sessions: service, handoffs: daemon, workspaces: [project],
                                  before: cutoff, whileStable: { idle })
        }
        try await sweep(false, cutoff)
        try await sweep(true, Date().addingTimeInterval(-86_400))
        #expect(fm.fileExists(atPath: orphan.path))
        let waitingID = UUID()
        let waiting = ChatMessage(role: .assistant, content: "", runStatus: .waitingForInput, taskRun: .init(id: waitingID))
        let crashedID = UUID(), mountedID = UUID()
        session.messages.append(ChatMessage(role: .assistant, content: "", runStatus: .running, taskRun: .init(id: crashedID)))
        session.messages.append(waiting)
        session.pendingConfirmation = .init(messageId: waiting.id, toolName: "fixture", argumentsDisplay: "")
        try await service.save(session)
        let stale = store.directory(crashedID), active = store.directory(waitingID), mounted = store.directory(mountedID)
        for dir in [active, stale, mounted] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        var reader: FileAreaService? = try store.mounting(runID: mountedID, on: .standard.scoped(to: [project]))
        try await sweep(true, cutoff)
        #expect(fm.fileExists(atPath: orphan.path) && fm.fileExists(atPath: active.path) && !fm.fileExists(atPath: stale.path))
        #expect(fm.fileExists(atPath: mounted.path))
        withExtendedLifetime(reader) {}
        reader = nil
        session.pendingConfirmation = nil
        session.messages.removeLast(2)
        try await service.save(session)
        try await sweep(true, cutoff)
        #expect(!fm.fileExists(atPath: orphan.path) && !fm.fileExists(atPath: active.path) && !fm.fileExists(atPath: mounted.path))
        for url in [keep, mention, user, other, shared, old] { #expect(fm.fileExists(atPath: url.path)) }
        try fm.removeItem(at: old)
        ConversationAttachmentStore.removeEmptyLegacyDirectory(in: project)
        #expect(!fm.fileExists(atPath: legacy.path))
    }
}

private func makePublicPool() -> ScopedHTTPTransportPool {
    ScopedHTTPTransportPool { key in
        let config = ScopedHTTPTransportPool.configuration(key)
        config.protocolClasses = [ProbeWebProtocol.self]
        return URLSession(configuration: config)
    }
}

private final class ProbeWebProtocol: URLProtocol, @unchecked Sendable {
    private struct Events { var starts = 0; var stopped = false }
    private static let events = Mutex<[URL: Events]>([:])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    static func wait(_ url: URL, stopped: Bool) async throws {
        let until = ContinuousClock.now + .seconds(4)
        while !events.withLock({ stopped ? $0[url]?.stopped == true : $0[url] != nil }) {
            try #require(.now < until)
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    override func startLoading() {
        let url = request.url!
        let number = Self.events.withLock { $0[url, default: Events()].starts += 1; return $0[url]!.starts }
        let path = url.lastPathComponent
        guard path != "slow-headers" else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: path == "status" ? 503 : 200,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": path == "binary" ? "image/png" : "text/html"])!, cacheStoragePolicy: .notAllowed)
        guard path != "slow-body" else { return }
        if url.host == "html.duckduckgo.com" {
            client?.urlProtocol(self, didLoad: Data("<a class=\"result__a\" href=\"https://example.org/\">result-\(number)</a>".utf8))
        } else {
            for part in ["abc", "defgh"] { client?.urlProtocol(self, didLoad: Data(part.utf8)) }
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        if let url = request.url { Self.events.withLock { $0[url, default: Events()].stopped = true } }
    }
}
