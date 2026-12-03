import Foundation

struct MarkdownMath: Sendable, Equatable, Hashable {
    let source: String
    let display: Bool
}

/// 在 CommonMark 解析前保护公式和中文加粗边界，字节数和换行位置保持不变。
/// 单美元不跨行，开符后/闭符前不能有空白，闭符后不能紧邻数字。
struct MarkdownInlineProtection {
    struct Span {
        let range: Range<Int>
        let math: MarkdownMath?
    }
    let bytes: [UInt8]
    let spans: [Span]

    /// “字**「”与“。**字”会让 CommonMark 判错双星号的开闭方向。
    /// 只标记紧邻汉字和独立双星号的全角标点，配对、嵌套仍交给原解析器。
    static func strongPunctuation(in body: String, offset: Int) -> [Int] {
        let bytes = body.utf8
        let scalars = body.unicodeScalars
        var positions: [Int] = []
        var cursor = bytes.startIndex
        let star = UInt8(ascii: "*")
        while let first = bytes[cursor...].firstIndex(of: star) {
            cursor = bytes.index(after: first)
            while cursor < bytes.endIndex, bytes[cursor] == star { bytes.formIndex(after: &cursor) }
            guard bytes.distance(from: first, to: cursor) == 2,
                  first > bytes.startIndex, cursor < bytes.endIndex else { continue }
            let previous = scalars.index(before: first)
            let left = scalars[previous], right = scalars[cursor]
            if left.properties.isIdeographic, "“‘「『【《（〈〔".unicodeScalars.contains(right) {
                positions.append(offset + bytes.distance(from: bytes.startIndex, to: cursor))
            } else if right.properties.isIdeographic, "”’」』】》）〉〕，。！？：；、…".unicodeScalars.contains(left) {
                positions.append(offset + bytes.distance(from: bytes.startIndex, to: previous))
            }
        }
        return positions
    }

    /// 标记按源码顺序排列且互不重叠，长文档中的每个文本节点只访问相交部分。
    func spans(overlapping range: Range<Int>) -> ArraySlice<Span> {
        var lower = 0, upper = spans.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if spans[mid].range.upperBound <= range.lowerBound { lower = mid + 1 }
            else { upper = mid }
        }
        return spans[lower...].prefix { $0.range.lowerBound < range.upperBound }
    }

    init(source: String, startingAt offset: Int, excluded: [Range<Int>], punctuation: [Int], hasMath: Bool) {
        let original = Array(source.utf8)
        var masked = original
        var found: [Span] = []
        // 选择原文中不存在的私用字符，避免普通正文与占位符混淆。
        let scalars = Set(source.unicodeScalars)
        guard let sentinel = (0xE000...0xF8FF).lazy.compactMap(UnicodeScalar.init).first(where: { !scalars.contains($0) }),
              let shortSentinel = (0xA1...0x7FF).lazy.compactMap(UnicodeScalar.init).first(where: { !scalars.contains($0) }) else {
            bytes = original; spans = []; return
        }
        let marker = Array(String(sentinel).utf8)
        let shortMarker = Array(String(shortSentinel).utf8)
        func escaped(_ index: Int) -> Bool {
            var cursor = index
            while cursor > offset && original[cursor - 1] == 92 { cursor -= 1 }
            return (index - cursor) % 2 == 1
        }
        func matches(_ token: [UInt8], at index: Int) -> Bool {
            index + token.count <= original.count && original[index..<(index + token.count)].elementsEqual(token)
        }
        func whitespace(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }
        var index = offset
        let exclusions = excluded.sorted { $0.lowerBound < $1.lowerBound }
        var exclusionIndex = 0
        while hasMath, index < original.count, found.count < 128 {
            while exclusionIndex < exclusions.count && exclusions[exclusionIndex].upperBound <= index { exclusionIndex += 1 }
            if exclusionIndex < exclusions.count, exclusions[exclusionIndex].contains(index) {
                index = exclusions[exclusionIndex].upperBound; continue
            }
            let open: [UInt8], close: [UInt8], display: Bool
            if !escaped(index), matches([36, 36], at: index) { open = [36, 36]; close = open; display = true }
            else if !escaped(index), matches([92, 91], at: index) { open = [92, 91]; close = [92, 93]; display = true }
            else if !escaped(index), matches([92, 40], at: index) { open = [92, 40]; close = [92, 41]; display = false }
            else if original[index] == 36, !escaped(index), index + 1 < original.count,
                    !whitespace(original[index + 1]), original[index + 1] != 36 {
                open = [36]; close = open; display = false
            } else { index += 1; continue }
            let start = index + open.count
            var cursor = start
            var end: Int?
            while cursor < min(original.count, start + 16_384) {
                if !display, [10, 13].contains(original[cursor]) { break }
                if matches(close, at: cursor), !escaped(cursor), cursor > start {
                    let after = cursor + close.count
                    if open.count != 1 || (!whitespace(original[cursor - 1]) && (after == original.count || !(48...57).contains(original[after]))) {
                        end = cursor; break
                    }
                }
                cursor += 1
            }
            guard let end else {
                if open.first == 92 {
                    let range = index..<(index + open.count)
                    masked.replaceSubrange(range, with: shortMarker)
                    found.append(Span(range: range, math: nil))
                }
                index += open.count; continue
            }
            let range = index..<(end + close.count)
            // 多行引用中的容器前缀不属于 LaTeX，也不能在保护时抹掉。
            let lineStart = (original[..<index].lastIndex(of: 10).map { $0 + 1 }) ?? offset
            let prefix = Array(original[lineStart..<index])
            // 列表首行标记在续行上变为同宽缩进，引用符保留。
            let isContainerPrefix = prefix.allSatisfy { [9, 32, 62, 45, 42, 43, 46, 41].contains($0) || (48...57).contains($0) }
            let containerPrefix: [UInt8] = isContainerPrefix ? prefix.map { [9, 32, 62].contains($0) ? $0 : 32 } : []
            var removedPrefixes: [Range<Int>] = []
            if !containerPrefix.isEmpty {
                let quoteDepth = containerPrefix.filter { $0 == 62 }.count
                for position in range where original[position] == 10 {
                    let next = position + 1
                    var cursor = next
                    func skipSpaces() { while cursor < range.upperBound && [9, 32].contains(original[cursor]) { cursor += 1 } }
                    skipSpaces()
                    for _ in 0..<quoteDepth {
                        guard cursor < range.upperBound, original[cursor] == 62 else { break }
                        cursor += 1
                        skipSpaces()
                    }
                    if cursor > next { removedPrefixes.append(next..<cursor) }
                }
            }
            var formulaBytes = Array(original[start..<end])
            for prefixRange in removedPrefixes.reversed() {
                let lower = max(start, prefixRange.lowerBound), upper = min(end, prefixRange.upperBound)
                if lower < upper { formulaBytes.removeSubrange((lower - start)..<(upper - start)) }
            }
            let formula = String(decoding: formulaBytes, as: UTF8.self)
            for position in range where ![10, 13].contains(original[position]) { masked[position] = 81 }
            for prefixRange in removedPrefixes { masked.replaceSubrange(prefixRange, with: original[prefixRange]) }
            if !original[index..<(index + 3)].contains(where: { [10, 13].contains($0) }) {
                masked.replaceSubrange(index..<(index + 3), with: marker)
            } else {
                masked.replaceSubrange(index..<(index + 2), with: shortMarker)
            }
            found.append(Span(range: range, math: MarkdownMath(source: formula.trimmingCharacters(in: .whitespacesAndNewlines), display: display)))
            index = range.upperBound
        }
        // 先识别公式，避免标点占用公式额度或改动 LaTeX 内部的星号。
        var formulas = found[...]
        for position in punctuation {
            while let span = formulas.first, span.range.upperBound <= position { formulas.removeFirst() }
            guard formulas.first?.range.contains(position) != true else { continue }
            let range = position..<(position + marker.count)
            masked.replaceSubrange(range, with: marker)
            found.append(Span(range: range, math: nil))
        }
        if hasMath, !punctuation.isEmpty { found.sort { $0.range.lowerBound < $1.range.lowerBound } }
        bytes = masked
        spans = found
    }
}
