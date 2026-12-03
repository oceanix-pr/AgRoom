import Foundation

/// Shares only transport state. Credentials belong to an individual request.
public final class ScopedHTTPTransportPool: @unchecked Sendable {
    enum TLSPolicy: Hashable { case cloud, mcp(timeout: TimeInterval), publicWeb(timeout: TimeInterval) }
    struct Key: Hashable {
        let space: AppSpace?
        let scheme: String
        let host: String
        let port: Int
        let loopback: Bool
        let tlsPolicy: TLSPolicy
        init(space: AppSpace?, url: URL, policy: TLSPolicy) {
            self.space = space
            scheme = url.scheme?.lowercased() ?? ""
            host = url.host?.lowercased() ?? ""
            port = url.port ?? (scheme == "https" ? 443 : 80)
            loopback = EndpointSafety.isLoopback(url)
            tlsPolicy = policy
        }
    }
    public static let shared = ScopedHTTPTransportPool()
    private let lock = NSLock()
    private var sessions: [Key: URLSession] = [:]
    private struct Generation: Equatable {
        var rotation: UInt64 = 0
        var cancellation: UInt64 = 0
    }
    private var generations: [AppSpace?: Generation] = [:]
    private final class Draining {
        let space: AppSpace?
        weak var session: URLSession?
        init(_ key: Key, _ session: URLSession) { space = key.space; self.session = session }
    }
    private var draining: [Draining] = []
    private let makeSession: @Sendable (Key) -> URLSession
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))

    init(makeSession: @escaping @Sendable (Key) -> URLSession = { URLSession(configuration: ScopedHTTPTransportPool.configuration($0)) }) {
        self.makeSession = makeSession
        pressure.setEventHandler { [weak self] in self?.drainIdleSessions() }
        pressure.resume()
    }
    deinit { pressure.cancel(); invalidateAll() }

    static func configuration(_ key: Key, base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration {
        base.urlCache = nil
        base.httpCookieStorage = nil
        base.urlCredentialStorage = nil
        base.httpShouldSetCookies = false
        base.requestCachePolicy = .reloadIgnoringLocalCacheData
        if key.loopback {
            base.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                              "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        }
        switch key.tlsPolicy {
        case .cloud:
            base.timeoutIntervalForRequest = 3600
            base.timeoutIntervalForResource = 3600
        case .mcp(let timeout), .publicWeb(let timeout):
            base.timeoutIntervalForRequest = timeout
            base.timeoutIntervalForResource = timeout
        }
        return base
    }
    func session(for key: Key) throws -> URLSession {
        let (existing, initial) = lock.withLock { (sessions[key], generations[key.space, default: Generation()]) }
        if let existing { return existing }
        var observed = initial
        while true {
            let new = makeSession(key)
            let (live, current) = lock.withLock { () -> (URLSession?, Generation) in
                let generation = generations[key.space, default: Generation()]
                guard generation == observed else { return (nil, generation) }
                if let existing = sessions[key] { return (existing, generation) }
                sessions[key] = new
                return (new, generation)
            }
            if live !== new { new.invalidateAndCancel() }
            if let live { return live }
            guard current.cancellation == initial.cancellation else { throw CancellationError() }
            // Rotation during construction retires only the unused session, then retries.
            observed = current
        }
    }
    public func invalidate(space: AppSpace?) {
        cancelSessions(in: [space])
    }

    public func invalidateAll() {
        cancelSessions(in: [nil, .personal, .work])
    }

    private func cancelSessions(in spaces: Set<AppSpace?>) {
        let (live, finishing) = lock.withLock {
            for space in spaces { generations[space, default: Generation()].cancellation &+= 1 }
            let live = Array(sessions.keys).filter { spaces.contains($0.space) }.compactMap { sessions.removeValue(forKey: $0) }
            let finishing = draining.filter { spaces.contains($0.space) }.compactMap(\.session)
            draining.removeAll { $0.session == nil || spaces.contains($0.space) }
            return (live, finishing)
        }
        for session in live { session.invalidateAndCancel() }
        // A prior finishTasksAndInvalidate may already have marked the session invalid.
        for session in finishing {
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
            session.invalidateAndCancel()
        }
    }

    public func drainIdleSessions() {
        let old = lock.withLock {
            for space in [nil, AppSpace.personal, .work] { generations[space, default: Generation()].rotation &+= 1 }
            draining.removeAll { $0.session == nil }
            draining.append(contentsOf: sessions.map { Draining($0.key, $0.value) })
            let old = Array(sessions.values)
            sessions.removeAll()
            return old
        }
        for session in old { session.finishTasksAndInvalidate() }
    }
}

/// Foundation delivers whole Data blocks. The delegate is specific to one task,
/// including for URLProtocol-injected sessions. Its total buffer is byte bounded.
struct HTTPBodyChunks: Sendable {
    enum Redirect: Sendable {
        case sameOrigin(URL), httpsOrLoopback(scope: URL?), deny

        func allows(_ url: URL) -> Bool {
            switch self {
            case .deny: return false
            case .httpsOrLoopback(let scope):
                return WebDocumentURL.allowed(url) && (scope.map { WebDocumentURL.contains(url, in: $0) } ?? true)
            case .sameOrigin(let origin):
                func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
                return url.user == nil && url.password == nil && url.host != nil
                    && url.scheme?.lowercased() == origin.scheme?.lowercased()
                    && url.host?.lowercased() == origin.host?.lowercased() && port(url) == port(origin)
            }
        }
    }

    enum Overflow { case truncate, fail }
    struct Download {
        let data: Data
        let response: HTTPURLResponse
        let truncated: Bool
    }

    static func readableText(_ header: String?) -> Bool {
        let type = (header ?? "").components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces).lowercased()
        return type.isEmpty || type.hasPrefix("text/") || ["application/xhtml+xml", "application/xml", "application/json"].contains(type)
    }

    static func download(_ request: URLRequest, space: AppSpace?, scope: URL? = nil, limit: Int,
                         overflow: Overflow, pool: ScopedHTTPTransportPool = .shared) async throws -> Download {
        let policy = Redirect.httpsOrLoopback(scope: scope)
        guard let url = request.url, WebDocumentURL.allowed(url) else { throw WebDocumentError.invalidURL }
        guard policy.allows(url) else { throw WebDocumentError.outsideScope }
        let session = try pool.session(for: .init(space: space, url: url, policy: .publicWeb(timeout: 30)))
        let (stream, response) = try await open(request, session: session, limit: limit, redirect: policy,
                                               webText: true)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw WebDocumentError.unavailable }
        return try await withTaskCancellationHandler {
            var bytes = Data()
            do {
                for try await chunk in stream.chunks {
                    try Task.checkCancellation()
                    bytes.append(chunk)
                }
                try Task.checkCancellation()
                return Download(data: bytes, response: http, truncated: false)
            } catch LLMError.responseTooLarge {
                try Task.checkCancellation()
                guard overflow == .truncate else { throw WebDocumentError.tooLarge }
                return Download(data: bytes, response: http, truncated: true)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { stream.task.cancel() }
    }
    let task: URLSessionDataTask
    let chunks: AsyncThrowingStream<Data, Error>

    static func open(_ request: URLRequest, session: URLSession, limit: Int,
                     redirect: Redirect, webText: Bool = false) async throws -> (Self, URLResponse) {
        let delegate = BodyDelegate(limit: limit, redirect: redirect, webText: webText)
        let task = session.dataTask(with: request)
        task.delegate = delegate
        delegate.body.continuation.onTermination = { [weak task] reason in if case .cancelled = reason { task?.cancel() } }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                task.resume()
                var headers = delegate.headers.stream.makeAsyncIterator()
                guard let response = try await headers.next() else { throw URLError(.badServerResponse) }
                try Task.checkCancellation()
                return (Self(task: task, chunks: delegate.body.stream), response)
            } catch {
                task.cancel()
                try Task.checkCancellation()
                throw error
            }
        } onCancel: { task.cancel() }
    }
    func prefix(_ count: Int) async throws -> Data {
        var data = Data()
        for try await block in chunks {
            try Task.checkCancellation()
            data.append(block.prefix(count - data.count))
            if data.count == count { break }
        }
        return data
    }
    private final class BodyDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let headers = AsyncThrowingStream<URLResponse, Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let body = AsyncThrowingStream<Data, Error>.makeStream()
        let limit: Int
        let redirect: Redirect
        // Access is serialized by Foundation's per-session delegate queue.
        private var received = 0
        let webText: Bool
        init(limit: Int, redirect: Redirect, webText: Bool) {
            self.limit = limit; self.redirect = redirect; self.webText = webText
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            if webText {
                guard let http = response as? HTTPURLResponse, let url = http.url, redirect.allows(url),
                      (200..<300).contains(http.statusCode), HTTPBodyChunks.readableText(http.value(forHTTPHeaderField: "Content-Type")) else {
                    headers.continuation.finish(throwing: WebDocumentError.unavailable)
                    body.continuation.finish(throwing: WebDocumentError.unavailable)
                    completionHandler(.cancel)
                    return
                }
            }
            headers.continuation.yield(response)
            headers.continuation.finish()
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard data.count <= limit - received else {
                if webText, received < limit { body.continuation.yield(data.prefix(limit - received)) }
                received = limit
                body.continuation.finish(throwing: LLMError.responseTooLarge)
                dataTask.cancel()
                return
            }
            received += data.count
            body.continuation.yield(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            headers.continuation.finish(throwing: error)
            body.continuation.finish(throwing: error)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            if let url = request.url, redirect.allows(url) {
                completionHandler(request)
            } else { completionHandler(nil) }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(serverTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}
