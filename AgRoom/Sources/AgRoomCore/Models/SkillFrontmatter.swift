import Foundation

/// Bounded YAML subset used by SKILL.md. Unknown top-level fields remain opaque.
/// It never resolves tags, aliases or merge keys into executable configuration.
enum SkillFrontmatter {
    struct Field {
        let key: String
        let raw: String
        let continuation: [String]
        var preserved: String { ([raw] + continuation).joined(separator: "\n") }
    }

    static let known: Set<String> = ["name", "alias", "description", "allowed-tools", "variables",
        "workspace-folder", "outputs", "output-required-fields", "input-schema", "output-schemas"]

    static func fields(_ lines: [String]) throws -> [Field] {
        var result: [Field] = []
        var seen = Set<String>()
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") { index += 1; continue }
            guard line.first?.isWhitespace != true, let colon = line.firstIndex(of: ":") else { throw invalid("frontmatter") }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard key.range(of: "^[A-Za-z][A-Za-z0-9_-]*$", options: .regularExpression) != nil,
                  seen.insert(key).inserted,
                  !known.contains(key.lowercased()) || known.contains(key) else { throw invalid(key) }
            var next = index + 1
            while next < lines.count {
                let value = lines[next]
                if value.first?.isWhitespace == true || value.trimmingCharacters(in: .whitespaces).isEmpty || value.hasPrefix("#") {
                    next += 1
                } else { break }
            }
            result.append(Field(key: key, raw: String(line[line.index(after: colon)...]),
                continuation: Array(lines[(index + 1)..<next])))
            index = next
        }
        return result
    }

    static func scalar(_ field: Field) throws -> String {
        let raw = uncomment(field.raw).trimmingCharacters(in: .whitespaces)
        if ["input-schema", "output-schemas"].contains(field.key), raw.hasPrefix("{"),
           field.continuation.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.hasPrefix("#") }) {
            guard let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) else { throw invalid(field.key) }
            return try SkillJSONContract.encode(value)
        }
        if ["|", "|-", "|+", ">", ">-", ">+"].contains(raw) {
            let continuation = field.continuation.filter { !$0.hasPrefix("#") }
            let nonempty = continuation.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let indent = nonempty.map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
            guard nonempty.isEmpty || indent > 0 else { throw invalid(field.key) }
            let parts = continuation.map { line in
                line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : String(line.dropFirst(indent))
            }
            var value = ""
            if raw.hasPrefix("|") { value = parts.joined(separator: "\n") }
            else {
                for (index, part) in parts.enumerated() {
                    if index > 0 {
                        let previous = parts[index - 1]
                        if part.isEmpty { value += "\n" }
                        else if previous.isEmpty {} // A blank line already supplied the paragraph break.
                        else if part.hasPrefix(" ") || previous.hasPrefix(" ") { value += "\n" }
                        else { value += " " }
                    }
                    value += part
                }
            }
            if !raw.hasSuffix("+") {
                while value.hasSuffix("\n") { value.removeLast() }
            }
            if !raw.hasSuffix("-"), !value.isEmpty { value += "\n" }
            return value
        }
        guard field.continuation.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }) else {
            throw invalid(field.key)
        }
        return try atom(raw, field: field.key)
    }

    static func list(_ field: Field) throws -> [String] {
        let raw = uncomment(field.raw).trimmingCharacters(in: .whitespaces)
        if raw.isEmpty {
            return try field.continuation.compactMap { line in
                let value = uncomment(line).trimmingCharacters(in: .whitespaces)
                if value.isEmpty { return nil }
                guard value.hasPrefix("- ") else { throw invalid(field.key) }
                return try atom(String(value.dropFirst(2)), field: field.key)
            }
        }
        guard field.continuation.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty || $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }) else {
            throw invalid(field.key)
        }
        if raw.hasPrefix("[") {
            guard raw.hasSuffix("]") else { throw invalid(field.key) }
            let inner = String(raw.dropFirst().dropLast())
            if inner.trimmingCharacters(in: .whitespaces).isEmpty { return [] }
            var tokens: [String] = [], current = ""
            var quote: Character?, escaped = false
            for character in inner {
                if escaped { current.append(character); escaped = false; continue }
                if character == "\\", quote == "\"" { current.append(character); escaped = true; continue }
                if let active = quote {
                    current.append(character)
                    if character == active { quote = nil }
                } else if character == "\"" || character == "'" { quote = character; current.append(character) }
                else if character == "," { tokens.append(current); current = "" }
                else { current.append(character) }
            }
            guard quote == nil else { throw invalid(field.key) }
            tokens.append(current)
            guard tokens.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { throw invalid(field.key) }
            return try tokens.map { try atom($0, field: field.key) }
        }
        return try scalar(field).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func atom(_ raw: String, field: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("\"") {
            guard let data = value.data(using: .utf8), let decoded = try? JSONDecoder().decode(String.self, from: data) else { throw invalid(field) }
            return decoded
        }
        if value.hasPrefix("'") {
            guard value.count >= 2, value.hasSuffix("'") else { throw invalid(field) }
            let inner = String(value.dropFirst().dropLast())
            guard !inner.replacingOccurrences(of: "''", with: "").contains("'") else { throw invalid(field) }
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        guard !value.hasPrefix("&"), !value.hasPrefix("*"), !value.hasPrefix("!"),
              !value.hasPrefix("["), !value.hasPrefix("{"), !value.contains("\t") else { throw invalid(field) }
        return value
    }

    private static func uncomment(_ raw: String) -> String {
        var quote: Character?, escaped = false, previous: Character?
        for index in raw.indices {
            let char = raw[index]
            defer { previous = char }
            if escaped { escaped = false; continue }
            if char == "\\", quote == "\"" { escaped = true; continue }
            if let active = quote { if char == active { quote = nil } }
            else if char == "'" || char == "\"" { quote = char }
            else if char == "#", previous == nil || previous?.isWhitespace == true { return String(raw[..<index]) }
        }
        return raw
    }

    static func quote(_ value: String) -> String {
        let data = try? JSONEncoder().encode(value)
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    static func preservedLine(key: String, raw: String) -> String? {
        guard !known.contains(key), let fields = try? fields((key + ":" + raw).components(separatedBy: "\n")),
              fields.count == 1, fields.first?.key == key else { return nil }
        return key + ":" + raw
    }

    private static func invalid(_ field: String) -> SkillDocument.DocumentError { .invalidField(field) }
}
