import Foundation

/// A bounded, inert representation shared by the editor, presets and MIME import.
/// HTML is tokenized here; importing content never starts a WebView or loads resources.
public struct MailRichText: Sendable, Equatable {
    public let text: String
    public let styles: [MailStyleSpan]
    public init(text: String, styles: [MailStyleSpan] = []) { self.text = text; self.styles = styles }

    public func selection(_ range: NSRange) throws -> Self {
        let string = text as NSString
        guard range.location >= 0, range.length >= 0, range.location <= string.length,
              range.length <= string.length - range.location,
              Range(range, in: text) != nil else { throw MailFormattingError.invalid }
        let spans = styles.compactMap { span -> MailStyleSpan? in
            let overlap = NSIntersectionRange(range, span.range)
            return overlap.length > 0 ? span.relocated(to: .init(location: overlap.location - range.location, length: overlap.length)) : nil
        }
        return .init(text: string.substring(with: range), styles: spans)
    }

    public func validateImages(_ attachments: [MailDraftAttachment]) throws {
        for id in Set(styles.compactMap(\.inlineImageID)) {
            guard attachments.filter({ $0.contentID == id }).count == 1 else { throw MailFormattingError.invalid }
        }
    }

    public func replacing(_ range: NSRange, with value: Self) throws -> Self {
        let length = text.utf16.count
        guard range.location >= 0, range.length >= 0, range.location <= length, range.length <= length - range.location else { throw MailFormattingError.invalid }
        let before = try selection(NSRange(location: 0, length: range.location))
        let after = try selection(NSRange(location: NSMaxRange(range), length: length - NSMaxRange(range)))
        let inserted = value.styles.map { $0.relocated(to: NSRange(location: $0.range.location + before.text.utf16.count, length: $0.range.length)) }
        let tail = after.styles.map { $0.relocated(to: NSRange(location: $0.range.location + before.text.utf16.count + value.text.utf16.count, length: $0.range.length)) }
        return .init(text: before.text + value.text + after.text, styles: before.styles + inserted + tail)
    }

    public func plainText(attachments: [MailDraftAttachment] = [], includeLinkTargets: Bool = false) -> String {
        guard (try? MailStyleSpan.validate(styles, text: text)) != nil else { return text }
        let string = text as NSString
        var result = "", end = 0
        for span in styles {
            result += string.substring(with: .init(location: end, length: span.range.location - end))
            let label = string.substring(with: span.range)
            if let id = span.inlineImageID { result += "[" + (attachments.first { $0.contentID == id }?.filename ?? "image") + "]" }
            else { result += label }
            if includeLinkTargets, let link = span.link, label != link { result += " (" + link + ")" }
            end = NSMaxRange(span.range)
        }
        return result + string.substring(from: end)
    }

    public static func html(_ html: String, includeImages: Bool = false) throws -> Self {
        guard html.utf8.count <= 4 * 1024 * 1024 else { throw MailFormattingError.invalid }
        let token = try NSRegularExpression(pattern: #"<!--[\s\S]*?(?:-->|$)|<(?:\"[^\"]*\"|'[^']*'|[^'\">])*?>|[^<]+|<"#)
        let attribute = try NSRegularExpression(pattern: #"([A-Za-z_:][A-Za-z0-9_:.-]*)\s*=\s*(?:\"([^\"]*)\"|'([^']*)'|([^\s>]+))"#)
        let input = html as NSString
        struct Frame { let tag: String; let style: MailTextStyle; let link: String? }
        var stack: [Frame] = [], hidden: [String] = []
        var text = "", spans: [MailStyleSpan] = []
        let blocks: Set<String> = ["p", "div", "section", "article", "blockquote", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "pre"]
        func append(_ value: String, image: String? = nil) {
            guard !value.isEmpty else { return }
            let style = stack.reduce(MailTextStyle()) { $0.union($1.style) }, link = stack.last(where: { $0.link != nil })?.link
            let span = MailStyleSpan(range: NSRange(location: (text as NSString).length, length: (value as NSString).length), style: style, link: link, inlineImageID: image)
            text += value
            guard !style.isEmpty || link != nil || image != nil else { return }
            if let last = spans.last, last.style == style, last.link == link, image == nil, last.inlineImageID == nil, NSMaxRange(last.range) == span.range.location {
                spans[spans.count - 1] = last.relocated(to: NSUnionRange(last.range, span.range))
            } else { spans.append(span) }
        }
        func newline() { if !text.isEmpty, !text.hasSuffix("\n") { append("\n") } }
        var tokenCount = 0
        var invalid = false
        token.enumerateMatches(in: html, range: NSRange(location: 0, length: input.length)) { match, _, stop in
            guard let match else { return }
            tokenCount += 1
            if tokenCount > 100_000 || spans.count > 16_384 { invalid = true; stop.pointee = true; return }
            let raw = input.substring(with: match.range)
            if raw.hasPrefix("<!--") { return }
            guard raw.hasPrefix("<"), raw.hasSuffix(">"), raw.count > 2 else {
                guard hidden.isEmpty else { return }
                var value = MailFoundationAdapter.decodeHTMLTextEntities(raw)
                if !stack.contains(where: { $0.tag == "pre" }) { value = value.replacingOccurrences(of: #"[\t\r\n ]+"#, with: " ", options: .regularExpression) }
                if text.isEmpty || text.hasSuffix("\n") || text.hasSuffix(" ") { value = String(value.drop(while: { $0 == " " })) }
                append(value); return
            }
            let closing = raw.hasPrefix("</")
            let name = raw.dropFirst(closing ? 2 : 1).prefix(while: { $0.isASCII && ($0.isLetter || $0.isNumber) }).lowercased()
            guard !name.isEmpty else { return }
            if !hidden.isEmpty {
                if closing, hidden.last == name { hidden.removeLast() }
                return
            }
            if ["script", "style", "head", "title", "iframe", "object", "svg"].contains(name), !closing { hidden.append(name); return }
            if closing {
                if let index = stack.lastIndex(where: { $0.tag == name }) { stack.removeSubrange(index...) }
                if blocks.contains(name) || name == "li" { newline() }
                if name == "td" || name == "th" { append("\t") }
                return
            }
            var attributes: [String: String] = [:]
            let rawString = raw as NSString
            for item in attribute.matches(in: raw, range: NSRange(location: 0, length: rawString.length)) {
                let value = (2...4).first { item.range(at: $0).location != NSNotFound }.map { rawString.substring(with: item.range(at: $0)) } ?? ""
                attributes[rawString.substring(with: item.range(at: 1)).lowercased()] = MailFoundationAdapter.decodeHTMLTextEntities(value)
            }
            if name == "br" { append("\n"); return }
            if blocks.contains(name) || name == "li" { newline() }
            if name == "li" { append("- ") }
            if name == "img" {
                let source = attributes["src"] ?? ""
                let id = source.lowercased().hasPrefix("cid:") ? String(source.dropFirst(4)).removingPercentEncoding : nil
                if includeImages, let id, MailDraftAttachment.isValidContentID(id) { append("\u{FFFC}", image: id) }
                else if let alt = attributes["alt"], !alt.isEmpty { append("[" + alt + "]") }
                return
            }
            if ["meta", "link", "input", "hr", "wbr", "source", "embed", "area", "base"].contains(name) { return }
            var style = MailTextStyle()
            if ["b", "strong"].contains(name) { style.insert(.bold) }
            if ["i", "em"].contains(name) { style.insert(.italic) }
            if name == "u" { style.insert(.underline) }
            if ["s", "strike", "del"].contains(name) { style.insert(.strikethrough) }
            let css = (attributes["style"] ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            if css.contains("font-weight:bold") || css.contains("font-weight:700") { style.insert(.bold) }
            if css.contains("font-style:italic") { style.insert(.italic) }
            if css.contains("text-decoration:underline") { style.insert(.underline) }
            if css.contains("line-through") { style.insert(.strikethrough) }
            let href = name == "a" ? attributes["href"].flatMap { MailStyleSpan.isValidLink($0) ? $0 : nil } : nil
            guard stack.count < 64 else { invalid = true; stop.pointee = true; return }
            if !raw.hasSuffix("/>") { stack.append(.init(tag: name, style: style, link: href)) }
        }
        guard !invalid else { throw MailFormattingError.invalid }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = text.prefix(while: { $0.isWhitespace }).utf16.count
        let result = try MailRichText(text: text, styles: spans).selection(NSRange(location: offset, length: trimmed.utf16.count))
        try MailStyleSpan.validate(result.styles, text: result.text)
        return result
    }
}

public struct MailDraftSignature: Codable, Sendable, Equatable {
    public let presetID: UUID
    public let text: String
    public let inlineImageIDs: [String]
    public init(presetID: UUID, text: String, inlineImageIDs: [String] = []) {
        self.presetID = presetID; self.text = text; self.inlineImageIDs = inlineImageIDs
    }
    func validate(body: String) throws {
        guard !text.isEmpty, text.utf8.count <= 40 * 1024, body.hasSuffix(text),
              inlineImageIDs.count <= MailDraftAttachment.maximumCount,
              inlineImageIDs.allSatisfy(MailDraftAttachment.isValidContentID) else { throw MailFormattingError.invalid }
    }
}
