import Darwin
import Foundation

/// One bounded, explicitly approved host query. All process and pipe state belongs to
/// its detached task; cancellation uses the same process-tree terminator as builds.
public enum SourceKitLSPTransport {
    struct Request: Sendable {
        let root: URL
        let file: URL
        let text: String
        let method: String
        let line: Int
        let character: Int
        let space: AppSpace
        let cacheRoot: URL
        var timeout: TimeInterval = 30
    }

    struct Framer: SubprocessWireFramer {
        private var buffer = Data()
        private static let delimiter = Data("\r\n\r\n".utf8)
        mutating func feed(_ bytes: UnsafeRawBufferPointer) throws {
            guard bytes.count <= 2 * 1024 * 1024 + 8196 + 65_536 - buffer.count else { throw failure("lsp_frame_limit") }
            buffer.append(contentsOf: bytes)
        }
        mutating func nextFrame() throws -> Data? {
            guard let split = buffer.range(of: Self.delimiter) else {
                guard buffer.count <= 8192 else { throw failure("lsp_header_limit") }
                return nil
            }
            guard split.lowerBound - buffer.startIndex <= 8192,
                  let header = String(data: buffer[..<split.lowerBound], encoding: .ascii) else { throw failure("lsp_header") }
            let lengths = header.components(separatedBy: "\r\n").compactMap { line -> String? in
                let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                return pair.count == 2 && pair[0].lowercased() == "content-length" ? pair[1].trimmingCharacters(in: .whitespaces) : nil
            }
            guard lengths.count == 1, let size = Int(lengths[0]), (1...2 * 1024 * 1024).contains(size) else { throw failure("lsp_length") }
            let end = split.upperBound + size
            guard buffer.endIndex >= end else { return nil }
            let data = Data(buffer[split.upperBound..<end])
            buffer.removeFirst(end - buffer.startIndex)
            compactBuffer(&buffer)
            return data
        }
        static func encode(_ object: [String: Any]) throws -> Data {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            var result = Data("Content-Length: \(data.count)\r\n\r\n".utf8)
            result.append(data)
            return result
        }
    }

    private static let work = SessionOwner()
    private static let personal = SessionOwner()
    private static func owner(_ space: AppSpace) -> SessionOwner { space == .work ? work : personal }
    public static func invalidateAll() { work.shutdown(); personal.shutdown() }
    static func invalidate(_ space: AppSpace) { owner(space).invalidate() }
    static func query(_ request: Request) async throws -> Data { try await owner(request.space).query(request) }

    /// Each space has its own serial I/O executor. Changing roots retires the previous server.
    private final class SessionOwner: ManagedSubprocessOwner, @unchecked Sendable {
        private let lifetime = ManagedSubprocessLifetime(label: "com.agroom.sourcekit")
        private let lock = NSLock()
        private var generation = CancellationGate()
        private var session: Session?
        init() { lifetime.register(self) }
        deinit { lifetime.dispose { close() } }
        func shutdown() {
            let previous = replaceGeneration()
            previous.markCancelled()
            lifetime.sync { if session?.generation === previous { close() } }
        }
        private func replaceGeneration() -> CancellationGate {
            lock.withLock {
                let old = generation
                generation = CancellationGate()
                return old
            }
        }

        func invalidate() {
            let old = replaceGeneration()
            old.markCancelled()
            lifetime.queue.async { [self] in if session?.generation === old { close() } }
        }

        private func close() {
            lifetime.cancelTimer()
            session?.shutdown()
            session = nil
        }

        func query(_ request: Request) async throws -> Data {
            let gate = lock.withLock { generation }, cancel = CancellationGate()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    lifetime.queue.async { [self] in
                        do {
                            let cancelled = { gate.isCancelled || cancel.isCancelled }
                            guard !cancelled() else { throw CancellationError() }
                            if session?.root != request.root || session?.generation !== gate || session?.isLive != true {
                                close()
                                session = try Session(request, generation: gate)
                            }
                            guard let session else { throw failure("lsp_exited") }
                            let result = try session.query(request, cancelled: cancelled)
                            lifetime.arm(seconds: 180) { [weak self] in self?.close() }
                            continuation.resume(returning: result)
                        } catch {
                            close()
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: { cancel.markCancelled() }
        }
    }

    private final class Session {
        let root: URL
        let generation: CancellationGate
        private let temporary: URL
        private let channel: ManagedSubprocessChannel<Framer>
        private let storage: SafeDirectoryHandle
        private let directoryLease: SafeDirectoryHandle
        private let rootDirectory: SafeDirectoryHandle
        private var sequence = 0
        var isLive: Bool { channel.isLive && (try? rootDirectory.verifyIdentity(at: root)) != nil }

        init(_ request: Request, generation: CancellationGate) throws {
            self.generation = generation
            root = request.root
            rootDirectory = try SafeDirectoryHandle(url: root, create: false)
            let storage = try SafeDirectoryHandle(url: request.cacheRoot, create: true)
            self.storage = storage
            _ = try storage.child("clang-modules", create: true)
            // Serialize creation and scavenging across the app and daemon; keep the
            // child's directory locked until shutdown, including while its server is idle.
            guard flock(storage.fd, LOCK_EX) == 0 else { throw failure("lsp_directory") }
            defer { flock(storage.fd, LOCK_UN) }
            Self.sweep(storage)
            let name = "lsp-" + UUID().uuidString
            let temp = try storage.child(name, create: true, exclusive: true)
            var launched = false
            defer { if !launched { try? storage.removeTree(name) } }
            guard flock(temp.fd, LOCK_EX | LOCK_NB) == 0 else { throw failure("lsp_directory") }
            directoryLease = temp
            temporary = try temp.kernelURL()
            _ = try temp.child("home", create: true)
            _ = try temp.child("tmp", create: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["sourcekit-lsp", "--generated-files-path", temporary.appendingPathComponent("generated").path]
            process.currentDirectoryURL = request.root
            var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": temporary.appendingPathComponent("home").path,
                "TMPDIR": temporary.appendingPathComponent("tmp").path,
                "CLANG_MODULE_CACHE_PATH": request.cacheRoot.appendingPathComponent("clang-modules").path, "LANG": "en_US.UTF-8"]
            if let developer = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], developer.hasPrefix("/"), !developer.contains("\0") {
                environment["DEVELOPER_DIR"] = developer
            }
            process.environment = environment
            channel = try ManagedSubprocessChannel(process: process, framer: Framer(), label: "sourcekit_lsp",
                                                   outgoingLimit: 2 * 1024 * 1024, drainErrors: true)
            launched = true
        }

        private static func sweep(_ storage: SafeDirectoryHandle) {
            for name in (try? storage.names(limit: 100_000)) ?? [] where name.hasPrefix("lsp-") {
                guard UUID(uuidString: String(name.dropFirst(4))) != nil,
                      let candidate = try? storage.child(name, create: false),
                      flock(candidate.fd, LOCK_EX | LOCK_NB) == 0 else { continue }
                try? storage.removeTree(name)
            }
        }

        func query(_ request: Request, cancelled: () -> Bool) throws -> Data {
            let deadline = ProcessInfo.processInfo.systemUptime + request.timeout
            if sequence == 0 {
                _ = try exchange([["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                    "processId": ProcessInfo.processInfo.processIdentifier, "rootUri": root.absoluteString,
                    "workspaceFolders": [["uri": root.absoluteString, "name": "Bound project"]],
                    "capabilities": ["textDocument": ["documentSymbol": ["hierarchicalDocumentSymbolSupport": true]],
                                     "general": ["positionEncodings": ["utf-16"]]],
                    "initializationOptions": ["backgroundIndexing": false, "swiftPM": ["skipPlugins": true, "forceResolvedVersions": true]]
                ]]], id: 1, deadline: deadline, cancelled: cancelled)
                sequence = 1
                _ = try exchange([["jsonrpc": "2.0", "method": "initialized", "params": [:] as [String: String]]],
                    id: nil, deadline: deadline, cancelled: cancelled)
            }
            sequence += 1
            let uri = request.file.absoluteString
            var params: [String: Any] = ["textDocument": ["uri": uri]]
            if request.method != "textDocument/documentSymbol" { params["position"] = ["line": request.line, "character": request.character] }
            if request.method == "textDocument/references" { params["context"] = ["includeDeclaration": true] }
            let result = try exchange([
                ["jsonrpc": "2.0", "method": "textDocument/didOpen", "params": ["textDocument": [
                    "uri": uri, "languageId": "swift", "version": sequence, "text": request.text]]],
                ["jsonrpc": "2.0", "id": sequence, "method": request.method, "params": params]
            ], id: sequence, deadline: deadline, cancelled: cancelled)
            _ = try exchange([["jsonrpc": "2.0", "method": "textDocument/didClose", "params": ["textDocument": ["uri": uri]]]],
                             id: nil, deadline: deadline, cancelled: cancelled)
            return result
        }

        func shutdown() {
            let deadline = ProcessInfo.processInfo.systemUptime + 0.4
            if channel.isLive, sequence > 0 {
                _ = try? exchange([["jsonrpc": "2.0", "id": sequence + 1, "method": "shutdown"]], id: sequence + 1,
                                  deadline: deadline, cancelled: { false })
                _ = try? exchange([["jsonrpc": "2.0", "method": "exit"]], id: nil, deadline: deadline, cancelled: { false })
            }
            channel.close()
            if (try? directoryLease.verifyIdentity(at: temporary)) != nil { try? storage.removeTree(temporary.lastPathComponent) }
        }

        private func exchange(_ messages: [[String: Any]], id: Int?, deadline: TimeInterval,
                              cancelled: () -> Bool) throws -> Data {
            try SourceKitLSPTransport.exchange(channel, messages, id: id, deadline: deadline, cancelled: cancelled)
        }
    }

    static func exchange(_ channel: ManagedSubprocessChannel<Framer>, _ messages: [[String: Any]],
                         id expectedID: Int?, deadline: TimeInterval, cancelled: () -> Bool) throws -> Data {
        var request = Data()
        for message in messages { request.append(try Framer.encode(message)) }
        do {
            return try channel.exchange(request, expectsReply: expectedID != nil, deadline: deadline, cancelled: cancelled) { frame in
                guard let object = try JSONSerialization.jsonObject(with: frame) as? [String: Any] else { throw failure("lsp_json") }
                if let method = object["method"] as? String, let id = object["id"] {
                    let result: Any
                    if method == "workspace/configuration" {
                        let items = (object["params"] as? [String: Any])?["items"] as? [Any] ?? []
                        result = Array(repeating: NSNull(), count: min(64, items.count))
                    } else if method == "workspace/applyEdit" { result = ["applied": false] }
                    else { result = NSNull() }
                    return .control(try Framer.encode(["jsonrpc": "2.0", "id": id, "result": result]))
                }
                guard expectedID != nil, object["id"] as? Int == expectedID else { return .ignore }
                guard object["error"] == nil else { throw failure("lsp_request_rejected") }
                return .result(try JSONSerialization.data(withJSONObject: object["result"] ?? NSNull(), options: [.fragmentsAllowed, .sortedKeys]))
            }
        } catch SubprocessChannelError.timeout { throw failure("lsp_timeout") }
        catch is SubprocessChannelError { throw failure("lsp_pipe") }
    }

    private static func failure(_ reason: String) -> ToolExecutionFailure { .init(message: reason) }
}
