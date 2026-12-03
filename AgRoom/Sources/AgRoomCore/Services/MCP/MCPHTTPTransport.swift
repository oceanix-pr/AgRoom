import Foundation

internal struct MCPHTTPResponse: Sendable {
    let status: Int
    let sessionID: String?
    let body: Data
}

internal protocol MCPHTTPTransporting: Sendable {
    func send(_ request: URLRequest, responseID: String?) async throws -> MCPHTTPResponse
}

/// Per-request credentials and MCP session IDs, carried over a space-owned stateless transport.
internal struct MCPHTTPTransport: MCPHTTPTransporting {
    static let maximumResponseBytes = 2 * 1_024 * 1_024
    private let space: AppSpace?
    private let configuration: (@Sendable () -> URLSessionConfiguration)?
    init(space: AppSpace? = nil, configuration: (@Sendable () -> URLSessionConfiguration)? = nil) {
        self.space = space
        self.configuration = configuration
    }

    func send(_ request: URLRequest, responseID: String?) async throws -> MCPHTTPResponse {
        guard let url = request.url else { throw MCPError(.invalidResponse) }
        let tier: TimeInterval = request.timeoutInterval <= 2 ? 2 : max(30, request.timeoutInterval.rounded(.up))
        let key = ScopedHTTPTransportPool.Key(space: space, url: url, policy: .mcp(timeout: tier))
        let custom = configuration.map { URLSession(configuration: ScopedHTTPTransportPool.configuration(key, base: $0())) }
        let session = try custom ?? ScopedHTTPTransportPool.shared.session(for: key)
        defer { custom?.invalidateAndCancel() }
        do {
            return try await withThrowingTaskGroup(of: MCPHTTPResponse.self) { group in
                group.addTask { try await Self.receive(request, responseID: responseID, session: session) }
                group.addTask {
                    try await Task.sleep(for: .seconds(request.timeoutInterval))
                    throw MCPError(.timeout)
                }
                defer { group.cancelAll() }
                guard let response = try await group.next() else { throw MCPError(.transport) }
                return response
            }
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let error = error as? MCPError { throw error }
            if case LLMError.responseTooLarge = error { throw MCPError(.responseTooLarge) }
            if error is SSEFrameStream.ParseError { throw MCPError(.invalidResponse) }
            if (error as? URLError)?.code == .timedOut { throw MCPError(.timeout) }
            // Foundation errors may contain the credential-bearing request. Never forward them.
            throw MCPError(.transport)
        }
    }

    private static func receive(_ request: URLRequest, responseID: String?,
                                session: URLSession) async throws -> MCPHTTPResponse {
        try Task.checkCancellation()
        let (bytes, response) = try await HTTPBodyChunks.open(request, session: session, limit: maximumResponseBytes, redirect: .deny)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw MCPError(.invalidResponse) }
        if (300...399).contains(http.statusCode) { throw MCPError(.redirectBlocked) }
        let sessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
        if let sessionID {
            guard !sessionID.isEmpty, sessionID.utf8.count <= 1_024,
                  sessionID.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
                throw MCPError(.invalidResponse)
            }
        }
        guard http.expectedContentLength <= Int64(maximumResponseBytes) else { throw MCPError(.responseTooLarge) }
        if responseID == nil, http.statusCode == 202 {
            return MCPHTTPResponse(status: 202, sessionID: sessionID, body: Data())
        }
        let mime = http.mimeType?.lowercased()
        let streaming = http.statusCode == 200 && mime == "text/event-stream"
        if http.statusCode == 200, mime != "application/json", !streaming {
            throw MCPError(.unsupportedProtocol)
        }
        var body = Data()
        if streaming {
            for try await frame in SSEFrameStream(chunks: bytes.chunks, maxEventBytes: maximumResponseBytes, maxTotalBytes: maximumResponseBytes) {
                if let data = try matching(frame, id: responseID) {
                    return MCPHTTPResponse(status: http.statusCode, sessionID: sessionID, body: data)
                }
            }
            throw MCPError(.invalidResponse)
        }
        for try await block in bytes.chunks {
            try Task.checkCancellation()
            guard block.count <= maximumResponseBytes - body.count else { throw MCPError(.responseTooLarge) }
            body.append(block)
        }
        try Task.checkCancellation()
        return MCPHTTPResponse(status: http.statusCode, sessionID: sessionID, body: body)
    }

    static func matching(_ frame: SSEFrameStream.Frame, id: String?) throws -> Data? {
        guard case .event(_, let data) = frame, !data.isEmpty else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["jsonrpc"] as? String == "2.0" else { throw MCPError(.invalidResponse) }
        if json["method"] != nil {
            if json["id"] != nil { throw MCPError(.interactionUnsupported) }
            return nil
        }
        return json["id"] as? String == id ? data : nil
    }
}
