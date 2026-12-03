import Foundation

enum LLMResponseLimits {
    static let responseBytes = 16 * 1024 * 1024
    static let eventBytes = 1024 * 1024
    static let textBytes = 8 * 1024 * 1024
    static let argumentBytes = 256 * 1024
    static let toolCalls = 64
    static func check(_ text: String, limit: Int = textBytes) throws {
        guard text.utf8.count <= limit else { throw LLMError.responseTooLarge }
    }
    static func validate(_ reply: ChatReply) throws {
        try check(reply.text)
        try check(reply.reasoning ?? "")
        guard reply.toolCalls.count <= toolCalls else { throw LLMError.responseTooLarge }
        for call in reply.toolCalls { try check(call.argumentsJSON, limit: argumentBytes) }
    }
}

extension CloudProvider {
    func boundedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await responseBytes(for: request)
        defer { bytes.task.cancel() }
        var data = Data()
        for try await block in bytes.chunks {
            try Task.checkCancellation()
            data.append(block)
        }
        try Task.checkCancellation()
        return (data, response)
    }
}
