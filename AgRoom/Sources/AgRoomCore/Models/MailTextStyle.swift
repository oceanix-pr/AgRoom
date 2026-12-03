import Foundation

public struct MailTextStyle: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let bold = Self(rawValue: 1)
    public static let italic = Self(rawValue: 2)
    public static let underline = Self(rawValue: 4)
    public static let strikethrough = Self(rawValue: 8)
}

/// Offsets are UTF-16, the same units as NSTextView selections.
public struct MailStyleSpan: Codable, Sendable, Equatable {
    public let range: NSRange
    public let style: MailTextStyle
    public let link: String?
    public let inlineImageID: String?
    public init(range: NSRange, style: MailTextStyle = [], link: String? = nil, inlineImageID: String? = nil) {
        self.range = range; self.style = style; self.link = link; self.inlineImageID = inlineImageID
    }

    public func relocated(to range: NSRange) -> Self {
        .init(range: range, style: style, link: link, inlineImageID: inlineImageID)
    }

    public static func isValidLink(_ value: String) -> Bool {
        guard value.utf8.count <= 4096, value.rangeOfCharacter(from: .controlCharacters) == nil,
              value.removingPercentEncoding?.rangeOfCharacter(from: .controlCharacters) == nil,
              let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              parts.user == nil, parts.password == nil else { return false }
        if scheme == "mailto" { return !parts.path.isEmpty && !parts.path.contains("\n") }
        return ["http", "https"].contains(scheme) && !(parts.host ?? "").isEmpty
    }

    static func validate(_ spans: [Self], text: String) throws {
        guard spans.count <= 16_384 else { throw MailFormattingError.invalid }
        let string = text as NSString
        func boundary(_ offset: Int) -> Bool {
            offset == string.length || !(0xDC00...0xDFFF).contains(string.character(at: offset))
        }
        var end = 0
        for span in spans {
            let range = span.range
            guard (!span.style.isEmpty || span.link != nil || span.inlineImageID != nil), span.style.rawValue <= 15,
                  range.location >= end, range.location <= string.length, range.length > 0,
                  range.length <= string.length - range.location,
                  boundary(range.location), boundary(NSMaxRange(range)) else { throw MailFormattingError.invalid }
            end = NSMaxRange(range)
            if let link = span.link, !isValidLink(link) { throw MailFormattingError.invalid }
            if let id = span.inlineImageID {
                guard MailDraftAttachment.isValidContentID(id), range.length == 1,
                      string.substring(with: range) == "\u{FFFC}" else { throw MailFormattingError.invalid }
            }
        }
    }

    static func decode(_ data: Data?, text: String) throws -> [Self] {
        guard let data else { return [] }
        guard data.count <= 2 * 1024 * 1024 else { throw MailFormattingError.invalid }
        let spans = try JSONDecoder().decode([Self].self, from: data)
        try validate(spans, text: text)
        return spans
    }
}

public enum MailFormattingError: Error { case invalid }

extension MailDraft {
    /// Build the alternative exclusively from escaped authored text and supported styles.
    func formattedHTML() throws -> String? {
        guard !bodyStyles.isEmpty else { return nil }
        try MailStyleSpan.validate(bodyStyles, text: bodyText)
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "<br>")
        }
        try MailRichText(text: bodyText, styles: bodyStyles).validateImages(attachments)
        let text = bodyText as NSString
        var end = 0, html = "<div style=\"white-space:pre-wrap\">"
        for span in bodyStyles {
            html += escaped(text.substring(with: NSRange(location: end, length: span.range.location - end)))
            var part = escaped(text.substring(with: span.range))
            if span.style.contains(.bold) { part = "<strong>" + part + "</strong>" }
            if span.style.contains(.italic) { part = "<em>" + part + "</em>" }
            if span.style.contains(.underline) { part = "<u>" + part + "</u>" }
            if span.style.contains(.strikethrough) { part = "<s>" + part + "</s>" }
            if let id = span.inlineImageID {
                let name = attachments.first { $0.contentID == id }?.filename ?? ""
                let encoded = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "@._-"))) ?? id
                part = "<img src=\"cid:" + Self.escapeHTMLAttribute(encoded) + "\" alt=\"" + Self.escapeHTMLAttribute(name) + "\" style=\"max-width:100%;height:auto\">"
            }
            if let link = span.link { part = "<a href=\"" + Self.escapeHTMLAttribute(link) + "\">" + part + "</a>" }
            html += part
            end = NSMaxRange(span.range)
        }
        html += escaped(text.substring(from: end))
        if !quotedText.isEmpty { html += "<br><br>" + escaped(quotedText) }
        return html + "</div>"
    }

    private static func escapeHTMLAttribute(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
