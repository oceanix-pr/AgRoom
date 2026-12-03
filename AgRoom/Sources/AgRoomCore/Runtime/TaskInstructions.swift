import Foundation

/// The original input goes to the model intact. Local capability and permission decisions use
/// the user's instructions outside quoted examples, code fences and explicitly introduced documents.
enum TaskInstructions {
    static func text(in request: String) -> String {
        var lines: [String] = []
        var fence: (Character, Int)?
        var inMaterial = false
        var awaitingMaterial = false
        var closingQuote: Character?
        let quotePairs: [Character: Character] = ["“":"”", "‘":"’", "「":"」", "『":"』", "«":"»", "\"":"\""]
        for raw in request.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let first = line.first, first == "`" || first == "~" {
                let count = line.prefix(while: { $0 == first }).count
                if count >= 3 {
                    if let open = fence {
                        if open.0 == first, count >= open.1, line.dropFirst(count).allSatisfy(\.isWhitespace) { fence = nil }
                    } else {
                        fence = (first, count)
                        if awaitingMaterial { awaitingMaterial = false; inMaterial = false }
                    }
                    continue
                }
            }
            guard fence == nil else { continue }
            if line.hasPrefix(">") {
                if awaitingMaterial { awaitingMaterial = false; inMaterial = false }
                continue
            }
            guard !line.isEmpty else { continue }
            if line == "[Attached files]" { break }
            // Multi-line quotations can contain entire imperative sentences.
            let inline = line.replacingOccurrences(of: #"`[^`]*`|(?<!\w)'[^'\s][^']*'(?=\s|[.,;:]|$)"#,
                with: " ", options: .regularExpression)
            if awaitingMaterial, inline.first.flatMap({ quotePairs[$0] }) != nil { inMaterial = false }
            awaitingMaterial = false
            var visible = ""
            for char in inline {
                if let end = closingQuote {
                    if char == end { closingQuote = nil }
                } else if let end = quotePairs[char] { closingQuote = end; visible.append(" ") }
                else { visible.append(char) }
            }
            if inMaterial {
                // A separate, labelled request after pasted material is still authoritative.
                guard let end = visible.range(of: #"(?i)^(?:end (?:of )?(?:source|quote|material)|引用结束|引用結束|材料结束|材料結束)\s*[:：]?"#, options: .regularExpression) else { continue }
                inMaterial = false
                lines.append(String(visible[end.upperBound...]))
                continue
            }
            if let intro = visible.range(of: #"(?i)(?:(?:以下|下列|下面|下方)(?:的)?(?:内容|內容|材料|资料|資料|原文|报告|報告|文本|文章|摘录|摘錄|审查|審查)[^：:\n]{0,100}|(?:^|[\s。；])(?:以下是(?:材料|报告|原文)|参考材料|參考材料|引用材料|原文|材料|source (?:text|material)|reference material|(?:the )?following (?:text|material|report|content|passage)[^:\n]{0,80}))\s*(?:[:：]|$)"#, options: .regularExpression) {
                lines.append(String(visible[..<intro.upperBound]))
                // A quoted or fenced document supplies its own end boundary.
                let rawTail = line.range(of: String(visible[..<intro.upperBound])).map { line[$0.upperBound...].trimmingCharacters(in: .whitespaces) }
                awaitingMaterial = rawTail?.isEmpty == true
                if let tail = rawTail, let first = tail.first, quotePairs[first] != nil {
                    lines.append(String(visible[intro.upperBound...]))
                } else { inMaterial = true }
            } else {
                lines.append(visible)
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
