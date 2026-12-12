import Foundation
import CryptoKit
import GRDB

/// A local, space-owned copy of the final inference request, with credentials removed.
/// This is deliberately separate from the portable, content-free usage ledger.
public struct ProviderRequestSnapshot: Sendable, Equatable {
    public let requestID: String
    public let method: String
    public let url: String
    public let headers: [String: String]
    public let body: Data
    public let originalBodyBytes: Int
    /// Marks body/URL redaction. Authentication headers are always omitted, independently.
    public let credentialsRedacted: Bool

    public var isJSON: Bool { headers["Content-Type"]?.lowercased().contains("application/json") == true }

    /// Both copy and export use this complete representation, including binary multipart bodies.
    public func exportJSON() throws -> Data {
        var value: [String: Any] = [
            "request_id": requestID, "method": method, "url": url, "headers": headers,
            "original_body_bytes": originalBodyBytes, "retained_body_bytes": body.count,
            "credentials_redacted": credentialsRedacted,
            "body_sha256": SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        ]
        if isJSON {
            value["body_encoding"] = "json"
            value["body"] = try JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
        } else {
            value["body_encoding"] = "base64"
            value["body_base64"] = body.base64EncodedString()
        }
        return try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    static func capture(id: UUID, request: URLRequest, credential: String) throws -> Self {
        guard let rawBody = request.httpBody, rawBody.count <= ProviderRequestStore.maximumBodyBytes,
              let destination = request.url, var components = URLComponents(url: destination, resolvingAgainstBaseURL: false) else {
            throw LLMError.requestRecordingFailed
        }
        var redacted = components.user != nil || components.password != nil || components.fragment != nil
        components.user = nil; components.password = nil; components.fragment = nil
        let sensitiveKeys: Set<String> = ["apikey", "authorization", "xapikey", "accesstoken", "refreshtoken", "clientsecret"]
        let querySecrets = sensitiveKeys.union(["key", "token", "password", "secret", "signature", "sig", "credential"])
        // Nested tool arguments may contain a JSON-escaped copy of the configured key.
        var credentialForms = Set<String>()
        if !credential.isEmpty {
            credentialForms.insert(credential)
            let encoded = try JSONSerialization.data(withJSONObject: [credential], options: [.withoutEscapingSlashes])
            credentialForms.insert(String(String(decoding: encoded, as: UTF8.self).dropFirst(2).dropLast(2)))
        }
        let needles = credentialForms.sorted { $0.utf8.count > $1.utf8.count }
        func scrub(_ text: String) -> String {
            var result = text
            for needle in needles where result.contains(needle) {
                redacted = true; result = result.replacingOccurrences(of: needle, with: "[REDACTED]")
            }
            return result
        }
        components.queryItems = components.queryItems?.map { item in
            let normalized = item.name.lowercased().filter { $0.isLetter || $0.isNumber }
            if querySecrets.contains(normalized), item.value != nil {
                redacted = true
                return URLQueryItem(name: scrub(item.name), value: "[REDACTED]")
            }
            return URLQueryItem(name: scrub(item.name), value: item.value.map(scrub))
        }
        var headers: [String: String] = [:]
        // An allowlist keeps Authorization, x-api-key, cookies and future auth headers out.
        for name in ["Content-Type", "anthropic-version"] {
            if let value = request.value(forHTTPHeaderField: name) { headers[name] = scrub(value) }
        }
        let isJSON = headers["Content-Type"]?.lowercased().contains("application/json") == true
        var body = rawBody
        if isJSON {
            let object = try JSONSerialization.jsonObject(with: rawBody, options: [.fragmentsAllowed])
            func sanitize(_ value: Any, depth: Int = 0) throws -> Any {
                guard depth < 128 else { throw LLMError.requestRecordingFailed }
                if let dictionary = value as? [String: Any] {
                    var result: [String: Any] = [:]
                    for (key, child) in dictionary {
                        let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
                        if sensitiveKeys.contains(normalized), let text = child as? String, !text.isEmpty {
                            redacted = true; result[scrub(key)] = "[REDACTED]"
                        } else { result[scrub(key)] = try sanitize(child, depth: depth + 1) }
                    }
                    return result
                }
                if let array = value as? [Any] { return try array.map { try sanitize($0, depth: depth + 1) } }
                if let text = value as? String { return scrub(text) }
                return value
            }
            let sanitized = try sanitize(object)
            if redacted { body = try JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]) }
        } else if !needles.isEmpty {
            // Multipart remains byte-for-byte intact except for occurrences of the credential.
            let replacement = Data("[REDACTED]".utf8)
            for text in needles {
                let needle = Data(text.utf8)
                var offset = body.startIndex
                while offset < body.endIndex, let range = body.range(of: needle, in: offset..<body.endIndex) {
                    body.replaceSubrange(range, with: replacement); redacted = true
                    offset = range.lowerBound + replacement.count
                }
            }
        }
        let url = scrub(components.string ?? "")
        guard body.count <= ProviderRequestStore.maximumBodyBytes else { throw LLMError.requestRecordingFailed }
        return Self(requestID: id.uuidString, method: scrub(request.httpMethod ?? "POST"), url: url,
            headers: headers, body: body, originalBodyBytes: rawBody.count, credentialsRedacted: redacted)
    }
}

enum ProviderRequestStore {
    // Exceeding the bound fails before sending, rather than silently retaining an excerpt.
    static let maximumBodyBytes = 128 * 1024 * 1024

    static func createSchema(_ db: Database) throws {
        try db.create(table: "provider_request_payloads", ifNotExists: true) { t in
            t.column("requestId", .text).primaryKey().references("provider_usage", onDelete: .cascade)
            t.column("method", .text).notNull()
            t.column("url", .text).notNull()
            t.column("headersJSON", .text).notNull()
            t.column("body", .blob).notNull()
            t.column("bodyBytes", .integer).notNull()
            t.column("originalBodyBytes", .integer).notNull()
            t.column("credentialsRedacted", .boolean).notNull()
        }
        try createDeletionSchema(db)
    }

    static func createDeletionSchema(_ db: Database) throws {
        try db.create(table: "provider_request_deleted_sessions", ifNotExists: true) { t in
            t.column("sessionId", .text).primaryKey()
        }
    }

    struct Prepared: Sendable {
        let snapshot: ProviderRequestSnapshot
        let headersJSON: String
        let compressedBody: Data
        init(_ snapshot: ProviderRequestSnapshot) throws {
            self.snapshot = snapshot
            headersJSON = String(decoding: try JSONEncoder().encode(snapshot.headers), as: UTF8.self)
            compressedBody = try (snapshot.body as NSData).compressed(using: .zlib) as Data
        }
    }

    static func insert(_ value: Prepared, sessionID: UUID?, in db: Database) throws {
        if let sessionID {
            // A delayed auxiliary request cannot recreate content after its chat was deleted.
            let deleted = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM provider_request_deleted_sessions WHERE sessionId = ?)
                AND NOT EXISTS(SELECT 1 FROM chat_sessions WHERE id = ?)
                """, arguments: [sessionID.uuidString, sessionID.uuidString]) ?? false
            guard !deleted else {
                throw LLMError.requestRecordingFailed
            }
        }
        let s = value.snapshot
        try db.execute(sql: """
            INSERT INTO provider_request_payloads
            (requestId, method, url, headersJSON, body, bodyBytes, originalBodyBytes, credentialsRedacted)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, arguments: [s.requestID, s.method, s.url, value.headersJSON, value.compressedBody,
                s.body.count, s.originalBodyBytes, s.credentialsRedacted])
    }

    static func read(id: String, in db: Database) throws -> ProviderRequestSnapshot? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM provider_request_payloads WHERE requestId = ?", arguments: [id]) else { return nil }
        let size: Int = row["bodyBytes"], originalSize: Int = row["originalBodyBytes"]
        guard (0...maximumBodyBytes).contains(size), (0...maximumBodyBytes).contains(originalSize) else { throw LLMError.requestRecordingFailed }
        let compressed: Data = row["body"]
        let body = try (compressed as NSData).decompressed(using: .zlib) as Data
        guard body.count == size else { throw LLMError.requestRecordingFailed }
        let json: String = row["headersJSON"]
        return ProviderRequestSnapshot(requestID: id, method: row["method"], url: row["url"],
            headers: try JSONDecoder().decode([String: String].self, from: Data(json.utf8)),
            body: body, originalBodyBytes: originalSize, credentialsRedacted: row["credentialsRedacted"])
    }
}
