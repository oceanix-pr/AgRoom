import Foundation

enum StructuredModelOutput {
    /// Remove only a paired outer fence. Backticks inside JSON strings are data.
    static func cleaned(_ raw: String, stripReasoning: Bool = true) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripReasoning {
            while let tag = ["think", "thinking", "reasoning"].first(where: { text.hasPrefix("<" + $0 + ">") }) {
                guard let end = text.range(of: "</" + tag + ">") else { return "" }
                text = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !text.hasPrefix("{") && !text.hasPrefix("[") && !text.hasPrefix("```") {
                text = stripReasoningBlocks(text).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard let newline = text.firstIndex(where: \.isNewline),
              ["```", "```json"].contains(text[..<newline].lowercased()),
              let last = text.lastIndex(where: \.isNewline), last > newline, text[text.index(after: last)...] == "```"
        else { return text }
        return text[text.index(after: newline)..<last].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strict consumers require the entire response to be a single value.
    static func decode<T: Decodable>(_ type: T.Type, from text: String, stripReasoning: Bool = true) throws -> T {
        try JSONDecoder().decode(type, from: Data(cleaned(text, stripReasoning: stripReasoning).utf8))
    }

    /// 剥离推理模型混入 content 的思考块（think / thinking / reasoning 标签对）。
    /// 未闭合的开标签（截断发生在思考中）→ 丢弃标签起点之后的全部内容。
    /// 标签字面量用拼接构造，避免被工具链的思考标记语法吞掉
    static func stripReasoningBlocks(_ text: String) -> String {
        var result = text
        let thinkOpen = "<" + "think" + ">"
        let thinkClose = "</" + "think" + ">"
        let tagPairs = [
            (thinkOpen, thinkClose),
            ("<" + "thinking" + ">", "</" + "thinking" + ">"),
            ("<" + "reasoning" + ">", "</" + "reasoning" + ">")
        ]
        for (open, close) in tagPairs {
            while let openRange = result.range(of: open) {
                if let closeRange = result.range(of: close, range: openRange.upperBound..<result.endIndex) {
                    result.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
                } else {
                    result.removeSubrange(openRange.lowerBound..<result.endIndex)
                    break
                }
            }
        }
        return result
    }

    /// 提取文本中所有顶层平衡 JSON 对象候选（按出现顺序）。
    /// 字符串感知：字符串字面量内的花括号不参与配对；括号深度防御性钳制。
    /// 未闭合的尾段（多为输出被截断）作为最后一个候选保留，供截断抢救
    static func extractTopLevelJSONCandidates(from text: String) -> [String] {
        var candidates: [String] = []
        var depth = 0
        var inString = false
        var escaped = false
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if escaped {
                escaped = false
            } else if ch == "\\" && inString {
                escaped = true
            } else if ch == "\"", depth > 0 {
                inString.toggle()
            } else if !inString {
                if ch == "{" || ch == "[" {
                    if depth == 0 { start = index }
                    depth += 1
                }
                if ch == "}" || ch == "]" {
                    depth -= 1
                    if depth <= 0 {
                        if depth == 0, let objectStart = start {
                            candidates.append(String(text[objectStart...index]))
                        }
                        start = nil
                        depth = 0
                    }
                }
            }
            index = text.index(after: index)
        }
        // 未闭合尾段（输出被截断）：从首个未闭合 { 到文本末尾
        if let objectStart = start, depth > 0 {
            candidates.append(String(text[objectStart...]))
        }
        return candidates
    }

}
