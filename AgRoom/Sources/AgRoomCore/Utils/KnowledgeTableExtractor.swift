import Foundation

/// Quoted delimiters, escaped quotes and multiline fields stay within their
/// original cells. CSV formulas are retained as text and are never evaluated.
enum KnowledgeTableExtractor {
    static func extract(_ text: String, title: String, separator: Character) throws -> KnowledgeExtraction {
        guard text.utf8.count <= KnowledgeDocumentExtractor.maximumContentBytes else { throw KnowledgeImportError.tooLarge }
        let rows = try parse(text, separator: separator)
        guard let header = rows.first else { throw KnowledgeImportError.empty }
        var blocks: [KnowledgeBlock] = []
        var bytes = 0
        for (rowIndex, row) in rows.enumerated() {
            try Task.checkCancellation()
            let cells = row.enumerated().map { column, value in
                KnowledgeCell(reference: columnName(column) + String(rowIndex + 1), value: value, type: "text")
            }
            let body = row.enumerated().map { column, value in
                let label = column < header.count && !header[column].isEmpty ? " [" + escaped(header[column]) + "]" : ""
                return columnName(column) + String(rowIndex + 1) + label + ": " + escaped(value)
            }.joined(separator: " · ")
            bytes += body.utf8.count + 2
            guard bytes <= KnowledgeDocumentExtractor.maximumContentBytes else { throw KnowledgeImportError.tooLarge }
            blocks.append(.init(kind: "tableRow", text: body,
                location: .init(sheet: title, cellRange: "A\(rowIndex + 1):\(columnName(row.count - 1))\(rowIndex + 1)"), cells: cells))
        }
        return .init(title: title, blocks: blocks, parser: "delimited-table-v1",
            metadata: ["rowCount": String(rows.count), "columnCount": String(rows.map(\.count).max() ?? 0)])
    }

    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\r\n", with: " / ")
            .replacingOccurrences(of: "\n", with: " / ").replacingOccurrences(of: "\r", with: " / ")
            .replacingOccurrences(of: "*", with: "\\*").replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]").replacingOccurrences(of: "<", with: "&lt;")
    }

    private static func columnName(_ index: Int) -> String {
        var value = index + 1, output = ""
        while value > 0 { value -= 1; output = String(UnicodeScalar(65 + value % 26)!) + output; value /= 26 }
        return output
    }

    private static func parse(_ text: String, separator: Character) throws -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false, afterQuote = false, atStart = true, fieldBytes = 0
        var iterator = text.makeIterator(), next = iterator.next()
        func appendField() throws {
            guard row.count < 128 else { throw KnowledgeImportError.tooLarge }
            row.append(field); field = ""; fieldBytes = 0; atStart = true; afterQuote = false
        }
        func appendRow() throws {
            try appendField()
            guard rows.count < 10_000 else { throw KnowledgeImportError.tooLarge }
            rows.append(row); row = []
        }
        while let character = next {
            try Task.checkCancellation()
            next = iterator.next()
            if quoted {
                if character == "\"" {
                    if next == "\"" { field.append("\""); fieldBytes += 1; next = iterator.next() }
                    else { quoted = false; afterQuote = true }
                } else { field.append(character); fieldBytes += character.utf8.count }
            } else if character == separator { try appendField() }
            else if character == "\n" || character == "\r" || character == "\r\n" {
                if character == "\r", next == "\n" { next = iterator.next() }
                try appendRow()
            } else if character == "\"", atStart { quoted = true; atStart = false }
            else {
                guard !afterQuote, character != "\"" else { throw KnowledgeImportError.corrupt }
                field.append(character); fieldBytes += character.utf8.count; atStart = false
            }
            guard fieldBytes <= 128 * 1024 else { throw KnowledgeImportError.tooLarge }
        }
        guard !quoted else { throw KnowledgeImportError.corrupt }
        if !field.isEmpty || !row.isEmpty || afterQuote { try appendRow() }
        while rows.last?.allSatisfy({ $0.isEmpty }) == true { rows.removeLast() }
        return rows
    }
}
