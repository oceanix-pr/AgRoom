import Foundation

/// Data.removeFirst can retain the entire previous allocation. Copy only after
/// consuming at least half of a substantial buffer, keeping framing amortized linear.
func compactBuffer(_ buffer: inout Data) {
    if buffer.isEmpty { buffer = Data() }
    else if buffer.startIndex > 16_384, buffer.startIndex >= buffer.count {
        buffer = buffer.withUnsafeBytes { Data($0) }
    }
}

/// A single parser for SSE on all provider and MCP transports. UTF-8 is decoded
/// only after joining split lines. The final event may omit its blank separator.
struct SSEFrameStream: AsyncSequence {
    enum Frame: Equatable { case event(name: String?, data: Data), comment }
    typealias Element = Frame
    enum ParseError: Error { case invalidUTF8 }
    let chunks: AsyncThrowingStream<Data, Error>
    var maxEventBytes = LLMResponseLimits.eventBytes
    var maxTotalBytes = LLMResponseLimits.responseBytes
    var onActivity: @Sendable () -> Void = {}

    struct Parser {
        let maxEventBytes: Int
        let maxTotalBytes: Int
        private var total = 0
        private var eventBytes = 0
        private var buffer = Data()
        private var scanned = 0
        private var skipLF = false
        private var first = true
        private var name: String?
        private var payload = Data()
        private var hasData = false
        init(maxEventBytes: Int, maxTotalBytes: Int) {
            self.maxEventBytes = maxEventBytes
            self.maxTotalBytes = maxTotalBytes
        }
        mutating func feed(_ chunk: Data) throws {
            guard chunk.count <= maxTotalBytes - total else { throw LLMError.responseTooLarge }
            total += chunk.count
            buffer.append(chunk)
        }
        private mutating func event() -> Frame? {
            defer { name = nil; payload = Data(); hasData = false; eventBytes = 0 }
            return hasData ? .event(name: name, data: payload) : nil
        }
        mutating func nextFrame(eof: Bool = false) throws -> Frame? {
            while !buffer.isEmpty {
                if skipLF {
                    skipLF = false
                    if buffer.first == 10 {
                        buffer.removeFirst()
                        compactBuffer(&buffer)
                        continue
                    }
                }
                let searchStart = buffer.startIndex + scanned
                let end = buffer[searchStart...].firstIndex { $0 == 10 || $0 == 13 }
                let length = (end ?? buffer.endIndex) - buffer.startIndex
                guard length <= maxEventBytes else { throw LLMError.responseTooLarge }
                guard end != nil || eof else { scanned = length; return nil }
                let raw = buffer.prefix(length)
                guard var line = String(data: raw, encoding: .utf8) else { throw ParseError.invalidUTF8 }
                skipLF = end.map { buffer[$0] == 13 } ?? false
                buffer.removeFirst(length + (end == nil ? 0 : 1))
                compactBuffer(&buffer)
                scanned = 0
                if first { first = false; if line.first == "\u{feff}" { line.removeFirst() } }
                if line.isEmpty {
                    if let frame = event() { return frame }
                    continue
                }
                if line.first == ":" { return .comment }
                guard length <= maxEventBytes - eventBytes else { throw LLMError.responseTooLarge }
                eventBytes += length
                let separator = line.firstIndex(of: ":") ?? line.endIndex
                let field = line[..<separator]
                var value = separator == line.endIndex ? line[line.endIndex...] : line[line.index(after: separator)...]
                if value.first == " " { value = value.dropFirst() }
                switch field {
                case "event": name = String(value)
                case "data":
                    if hasData { payload.append(10) }
                    payload.append(contentsOf: value.utf8)
                    hasData = true
                default: break
                }
            }
            return eof ? event() : nil
        }
    }
    struct Iterator: AsyncIteratorProtocol {
        var chunks: AsyncThrowingStream<Data, Error>.Iterator
        var parser: Parser
        let activity: @Sendable () -> Void
        var eof = false
        mutating func next() async throws -> Frame? {
            while true {
                try Task.checkCancellation()
                if let frame = try parser.nextFrame(eof: eof) { return frame }
                if eof { return nil }
                if let chunk = try await chunks.next() { try parser.feed(chunk); activity() }
                else { eof = true }
            }
        }
    }
    func makeAsyncIterator() -> Iterator {
        Iterator(chunks: chunks.makeAsyncIterator(), parser: Parser(maxEventBytes: maxEventBytes, maxTotalBytes: maxTotalBytes),
                 activity: onActivity)
    }
}
