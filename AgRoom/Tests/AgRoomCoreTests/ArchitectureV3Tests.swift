import Foundation
import GRDB
import Testing
@testable import AgRoomCore

@Suite("Third-round architecture regressions")
struct ArchitectureV3Tests {
    @Test("Memory pressure drains an active response and subsequent requests get a new session")
    func drainingTransport() async throws {
        let url = URL(string: "https://\(UUID().uuidString.lowercased()).invalid/stream")!
        let (events, producer) = AsyncStream<PressureProtocol.Pending>.makeStream()
        PressureProtocol.listeners.set(url, producer)
        defer { PressureProtocol.listeners.clear(url); producer.finish() }
        let pool = ScopedHTTPTransportPool { key in
            let config = ScopedHTTPTransportPool.configuration(key)
            config.protocolClasses = [PressureProtocol.self]
            return URLSession(configuration: config)
        }
        let key = ScopedHTTPTransportPool.Key(space: .work, url: url, policy: .cloud)
        let original = try pool.session(for: key)
        let task = Task { try await original.data(from: url).0 }
        var iterator = events.makeAsyncIterator()
        let started = try #require(await iterator.next())
        pool.drainIdleSessions()
        #expect(try pool.session(for: key) !== original)
        started.finishLoading()
        #expect(try await task.value == Data("first and last".utf8))
    }

    @Test("Queued cancellation, foreground priority and repeated releases preserve exclusive ownership")
    func fairGate() async throws {
        let gate = AsyncFairGate()
        let owner = try await gate.acquire()
        let background = Task { try await gate.acquire(background: true) }
        while gate.waitingCount < 1 { await Task.yield() }
        let cancelled = Task { try await gate.acquire() }
        while gate.waitingCount < 2 { await Task.yield() }
        let foreground = Task { try await gate.acquire() }
        while gate.waitingCount < 3 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        owner.release()
        let next = try await foreground.value
        owner.release()
        #expect(gate.waitingCount == 1 && !gate.isIdle)
        next.release()
        try await background.value.release()
        #expect(gate.isIdle)
    }

    @Test("Contended and cancelled handoffs have at most one holder and drain all waiters")
    func concurrentGateHandoffs() async throws {
        actor Holders {
            var count = 0
            var peak = 0
            func enter() { count += 1; peak = max(peak, count) }
            func leave() { count -= 1 }
        }
        let gate = AsyncFairGate(), holders = Holders()
        for _ in 0..<4 {
            let owner = try await gate.acquire()
            let tasks = (0..<128).map { index in Task {
                let lease = try await gate.acquire(background: index.isMultiple(of: 5))
                defer { lease.release() }
                await holders.enter()
                await Task.yield()
                await holders.leave()
                try Task.checkCancellation()
            } }
            let deadline = ContinuousClock.now + .seconds(10)
            while gate.waitingCount < tasks.count {
                try #require(.now < deadline)
                await Task.yield()
            }
            for i in stride(from: 0, to: tasks.count, by: 3) { tasks[i].cancel() }
            owner.release()
            for i in stride(from: 1, to: tasks.count, by: 3) { tasks[i].cancel() }
            for task in tasks {
                do { try await task.value } catch is CancellationError {}
            }
            #expect(gate.isIdle && gate.waitingCount == 0)
        }
        #expect(await holders.peak == 1)
        #expect(await holders.count == 0)
    }

    @Test("Compaction preserves current signatures and removes old thinking only after tool trimming is exhausted")
    func signedCompression() throws {
        let raw = #"[{"type":"thinking","thinking":"HISTORY","signature":"opaque"},{"type":"redacted_thinking","data":"old"},{"type":"text","text":"old answer"}]"#
            .replacingOccurrences(of: "HISTORY", with: String(repeating: "old thinking ", count: 500))
        let current = EngineMessage(role: .user, text: "current request")
        let currentBlocks = #"[{"type":"thinking","thinking":"live","signature":"keep"},{"type":"tool_use","id":"b","name":"read","input":{}}]"#
        let messages: [EngineMessage] = [
            .init(role: .user, text: "old question"),
            .init(role: .assistant, text: "", toolCalls: [.init(id: "a", name: "read", argumentsJSON: "{}")]),
            .init(role: .toolResult, text: String(repeating: "large historic tool result ", count: 400), toolCallId: "a"),
            .init(role: .assistant, text: "old answer", continuation: .init(anthropicBlocksJSON: raw)), current,
            .init(role: .assistant, text: "", toolCalls: [.init(id: "b", name: "read", argumentsJSON: "{}")],
                  continuation: .init(anthropicBlocksJSON: currentBlocks)),
            .init(role: .toolResult, text: "active result", toolCallId: "b")]
        let pinned = ResponsesContextWindow.digest(current.text)
        let first = try #require(DispatcherEngine.compressContext(messages: messages, budget: TokenEstimator.estimate(messages: messages) - 1, pinnedUserDigest: pinned))
        #expect(first[2].text != messages[2].text && first[3].continuation == messages[3].continuation)
        let second = try #require(DispatcherEngine.compressContext(messages: messages, budget: 1, pinnedUserDigest: pinned))
        #expect(second[3].continuation?.containsThinkingBlocks == false && second[3].text == "old answer")
        #expect(second[5].continuation?.anthropicBlocksJSON == currentBlocks && second[6].text == "active result")
        #expect(second.map(\.toolCalls) == messages.map(\.toolCalls) && second.map(\.toolCallId) == messages.map(\.toolCallId))
    }

    @Test("Message projections survive legacy content, malformed neighbors, edits and accented or Cyrillic searches")
    func messageProjections() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let sessions = SessionService(databaseQueue: queue)
        let message = ChatMessage(role: .assistant, content: "Résumé ПРИВЕТ")
        var chat = ChatSession(title: "Fixture")
        chat.messages = [ChatMessage(role: .user, content: "Before"), message]
        let id = chat.id
        try await sessions.save(chat)
        try await queue.write { db in
            try db.execute(sql: "UPDATE chat_messages SET payload='broken' WHERE sessionId=? AND seq=0", arguments: [id.uuidString])
            try db.execute(sql: "UPDATE chat_messages SET payload=json_set(payload,'$.thoughts','hidden-trace') WHERE sessionId=? AND seq=1", arguments: [id.uuidString])
        }
        for term in ["resume", "привет"] {
            #expect(try await sessions.searchSessionIds(matching: term) == [id])
            let hits = try await SpaceSearchService(databaseQueue: queue, space: .work).search(term, kind: .conversation).hits
            #expect(hits.map(\.sourceID) == [message.id.uuidString])
        }
        #expect(try await sessions.searchSessionIds(matching: "hidden-trace").isEmpty)
        try await sessions.updateMessage(sessionId: id, messageId: message.id) { $0.content = "mañana" }
        #expect(try await sessions.searchSessionIds(matching: "resume").isEmpty)
        #expect(try await sessions.searchSessionIds(matching: "MANANA") == [id])
        try await queue.read { db in
            for index in ["idx_chat_messages_session_msgid","idx_kg_relations_item","idx_kg_similarity_to"] {
                let name = try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE type='index' AND name=?", arguments: [index])
                #expect(name == index)
            }
        }

        let old = try DatabaseQueue()
        try await old.write { db in
            try db.execute(sql: "CREATE TABLE chat_messages (sessionId TEXT,seq INTEGER,payload TEXT, PRIMARY KEY(sessionId,seq))")
            try db.execute(sql: #"INSERT INTO chat_messages VALUES('s',0,'{"id":"m","content":"visible","thoughts":"private"}'),('s',1,'bad')"#)
            try SessionService.addMessageProjections(db)
            #expect(try String.fetchOne(db, sql: "SELECT searchContent FROM chat_messages WHERE messageId='m'") == "visible")
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chat_messages WHERE messageId IS NULL AND searchContent IS NULL") == 1)
        }
    }

    @Test("Knowledge terms stay in the owner's space across direct imports, edits and deletes")
    func termIndex() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = KnowledgeService(databaseQueue: queue)
        let item = KnowledgeItem(title: "队列恢复", content: "initial token Привет")
        try await service.save(item)
        #expect(try await service.searchCandidates(tokens: ["恢复"], limit: 4).map(\.id) == [item.id])
        #expect(try await service.searchCandidates(tokens: ["ПРИВЕТ"], limit: 4).map(\.id) == [item.id])
        try await queue.write { db in
            try db.execute(sql: "UPDATE knowledge_items SET title='different',content='replacement' WHERE id=?", arguments: [item.id.uuidString])
        }
        #expect(try await service.searchCandidates(tokens: ["initial"], limit: 4).isEmpty)
        #expect(try await service.searchCandidates(tokens: ["replacement"], limit: 4, allowedItemIDs: [UUID()]).isEmpty)
        #expect(try await service.searchCandidates(tokens: ["replacement"], limit: 4).map(\.id) == [item.id])
        try await queue.write { db in
            try db.execute(sql: "DELETE FROM knowledge_items WHERE id=?", arguments: [item.id.uuidString])
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM knowledge_terms") == 0)
        }
    }

    @Test("Usage aggregation reads token counters and date buckets with large request metadata")
    func usageAggregation() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        try await queue.write { db in
            try db.execute(sql: """
                WITH RECURSIVE ids(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM ids WHERE n<1024)
                INSERT INTO provider_usage(id,model,source,startedAt,status,inputTokens,outputTokens,requestContextJSON)
                SELECT n,'model-' || (n%4),'chat','2025-11-02 05:30:00.000','succeeded',10,2,? FROM ids
                """, arguments: [String(repeating: "fixture ", count: 500)])
        }
        let service = UsageService(databaseQueue: queue)
        _ = try await service.getStats()
        var samples: [Double] = []
        for _ in 0..<9 {
            let start = ProcessInfo.processInfo.systemUptime
            let stats = try await service.getStats()
            samples.append((ProcessInfo.processInfo.systemUptime-start)*1000)
            #expect(stats.totalTurns == 1024 && stats.totalTokens == 12_288 && stats.byModel.count == 4)
        }
        print("Usage aggregation (1,024 in-memory receipts, warm median): \(samples.sorted()[samples.count/2]) ms")
    }

    @Test("Vector operations validate dimensions and handle large finite values")
    func vectors() throws {
        let unit = try #require(SIMDVectorMath.normalize([Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude]))
        #expect(abs(try #require(SIMDVectorMath.dot(unit, unit)) - 1) < 0.00001)
        #expect(SIMDVectorMath.normalize([0,0]) == nil && SIMDVectorMath.cosine([1], [.nan]) == nil)
        var sum: [Float] = [1, 2]
        #expect(!SIMDVectorMath.accumulateWeighted([3], into: &sum) && sum == [1,2])
        #expect(SIMDVectorMath.accumulateWeighted([3,4], weight: 2, into: &sum) && sum == [7,10])
    }

    @Test("Length, LSP and SSE parsers retain the suffix after compacting a large consumed prefix")
    func frames() throws {
        let data = Data(repeating: 97, count: 512)
        let lengthFrame = try LengthPrefixedFramer.encode(data)
        let lspFrame = try SourceKitLSPTransport.Framer.encode(["content": String(decoding: data, as: UTF8.self)])
        func drain<F: SubprocessWireFramer>(_ framer: inout F, _ bytes: Data, payload: Data) throws {
            var input = Data()
            for _ in 0..<64 { input += bytes }
            try input.dropLast(5).withUnsafeBytes { try framer.feed($0) }
            for _ in 0..<63 { #expect(try framer.nextFrame() == payload) }
            #expect(try framer.nextFrame() == nil)
            try input.suffix(5).withUnsafeBytes { try framer.feed($0) }
            #expect(try framer.nextFrame() == payload)
        }
        var lengths = LengthPrefixedFramer(limit: 1024), lsp = SourceKitLSPTransport.Framer()
        try drain(&lengths, lengthFrame, payload: data)
        try drain(&lsp, lspFrame, payload: Data(lspFrame.dropFirst(lspFrame.range(of: Data("\r\n\r\n".utf8))!.upperBound)))
        var sse = SSEFrameStream.Parser(maxEventBytes: 2048, maxTotalBytes: 100_000)
        let input = Data((0..<64).map { _ in "data: " + String(decoding: data, as: UTF8.self) + "\r\n\r\n" }.joined().utf8)
        try sse.feed(input.dropLast(2))
        for _ in 0..<63 { #expect(try sse.nextFrame() == .event(name: nil, data: data)) }
        try sse.feed(input.suffix(2))
        #expect(try sse.nextFrame() == .event(name: nil, data: data))
        #expect(try sse.nextFrame(eof: true) == nil)
    }

    @Test("Workbench evicts idle connections and file identity distinguishes replacement")
    func workbenchLRU() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = DatabaseWorkbench()
        let urls = try (0..<6).map { try DatabaseWorkbench.createDatabase(name: "db\($0)", space: .work, baseDirectory: root) }
        for url in urls { _ = try service.tables(at: url.path) }
        #expect(service.cachedQueueCount == 4)
        _ = try service.tables(at: urls[0].path)
        #expect(service.cachedQueueCount == 4)
        let before = try FileIdentityStamp.read(urls[0])
        let held = try FileHandle(forReadingFrom: urls[0])
        defer { try? held.close() }
        try service.deleteDatabase(at: urls[0], space: .work, baseDirectory: root)
        let replacement = try DatabaseWorkbench.createDatabase(name: "db0", space: .work, baseDirectory: root)
        let after = try FileIdentityStamp.read(replacement)
        #expect(before.identity != after.identity && before.fingerprint != after.fingerprint)
    }
}

private final class PressureProtocol: URLProtocol, @unchecked Sendable {
    /// Handed to the test only once the response headers and first chunk have been delivered.
    struct Pending: @unchecked Sendable {
        let source: PressureProtocol
        func finishLoading() { source.finishLoading() }
    }
    final class Listeners: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [URL: AsyncStream<PressureProtocol.Pending>.Continuation] = [:]
        func set(_ url: URL, _ continuation: AsyncStream<PressureProtocol.Pending>.Continuation) { lock.withLock { items[url] = continuation } }
        func clear(_ url: URL) { _ = lock.withLock { items.removeValue(forKey: url) } }
        func started(_ url: URL, _ source: PressureProtocol) { lock.withLock { items[url] }?.yield(Pending(source: source)) }
    }
    static let listeners = Listeners()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("first".utf8))
        Self.listeners.started(url, self)
    }
    func finishLoading() {
        client?.urlProtocol(self, didLoad: Data(" and last".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
