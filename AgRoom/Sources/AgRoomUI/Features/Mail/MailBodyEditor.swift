import AppKit
import ImageIO
import SwiftUI
import AgRoomCore

@MainActor @Observable
final class MailBodyFormatControls {
    @ObservationIgnored weak var editor: NSTextView?
    private(set) var active = MailTextStyle()

    func update() {
        guard let editor else { active = []; return }
        let selection = editor.selectedRange()
        guard selection.length > 0 else { active = MailBodyEditor.style(editor.typingAttributes); return }
        var common: MailTextStyle = [.bold, .italic, .underline, .strikethrough]
        editor.textStorage?.enumerateAttributes(in: selection) { attributes, _, stop in
            common.formIntersection(MailBodyEditor.style(attributes))
            if common.isEmpty { stop.pointee = true }
        }
        active = common
    }

    func toggle(_ mark: MailTextStyle) {
        guard let editor, editor.isEditable, let storage = editor.textStorage else { return }
        editor.window?.makeFirstResponder(editor)
        let selection = editor.selectedRange()
        update()
        let remove = active.contains(mark)
        func changed(_ attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
            var style = MailBodyEditor.style(attributes)
            if remove { style.remove(mark) } else { style.insert(mark) }
            var result = attributes
            let changed = MailBodyEditor.attributes(style)
            result[.font] = changed[.font]
            result[.underlineStyle] = changed[.underlineStyle]
            result[.strikethroughStyle] = changed[.strikethroughStyle]
            return result
        }
        if selection.length == 0 {
            editor.typingAttributes = changed(editor.typingAttributes)
        } else {
            guard editor.shouldChangeText(in: selection, replacementString: nil) else { return }
            let original = storage.attributedSubstring(from: selection)
            storage.beginEditing()
            original.enumerateAttributes(in: NSRange(location: 0, length: original.length)) { value, range, _ in
                storage.setAttributes(changed(value), range: NSRange(location: selection.location + range.location, length: range.length))
            }
            storage.endEditing()
            editor.didChangeText()
        }
        update()
    }

    func setLink(_ value: String?) {
        guard let editor, editor.isEditable, let storage = editor.textStorage,
              value == nil || MailStyleSpan.isValidLink(value!) else { return }
        let range = editor.selectedRange()
        if range.length == 0 {
            guard let value else { return }
            var attributes = MailBodyEditor.attributes(MailBodyEditor.style(editor.typingAttributes))
            attributes[.link] = value
            editor.insertText(NSAttributedString(string: value, attributes: attributes), replacementRange: range)
            editor.typingAttributes = MailBodyEditor.attributes([])
            return
        }
        guard editor.shouldChangeText(in: range, replacementString: nil) else { return }
        if let value { storage.addAttribute(.link, value: value, range: range) }
        else { storage.removeAttribute(.link, range: range) }
        editor.didChangeText(); editor.window?.makeFirstResponder(editor)
    }

    func insertImages(_ files: [MailDraftAttachment]) {
        guard let editor, editor.isEditable else { return }
        let content = NSMutableAttributedString(string: "")
        for file in files {
            guard let id = file.contentID else { continue }
            var attributes = MailBodyEditor.attributes([])
            attributes[MailBodyEditor.imageKey] = id
            attributes[.attachment] = MailBodyEditor.imageAttachment(file)
            content.append(NSAttributedString(string: "\u{FFFC}", attributes: attributes))
        }
        editor.insertText(content, replacementRange: editor.selectedRange())
        editor.typingAttributes = MailBodyEditor.attributes([])
    }
}

struct MailBodyEditor: NSViewRepresentable {
    let text: String
    let styles: [MailStyleSpan]
    let attachments: [MailDraftAttachment]
    let editable: Bool
    let onChange: (String, [MailStyleSpan]) -> Void
    let addImages: ([MailDraftAttachment]) throws -> Void
    let controls: MailBodyFormatControls
    static let imageKey = NSAttributedString.Key("AgRoomMailInlineImageID")

    init(model: MailComposeViewModel, controls: MailBodyFormatControls) {
        self.init(text: model.bodyText, styles: model.bodyStyles, attachments: model.attachments,
            editable: !model.isBusy && !model.isSendLocked, controls: controls,
            onChange: model.setStyledBody, addImages: model.addInlineImages)
    }

    init(text: String, styles: [MailStyleSpan], attachments: [MailDraftAttachment], editable: Bool,
         controls: MailBodyFormatControls, onChange: @escaping (String, [MailStyleSpan]) -> Void,
         addImages: @escaping ([MailDraftAttachment]) throws -> Void) {
        self.text = text; self.styles = styles; self.attachments = attachments; self.editable = editable
        self.controls = controls; self.onChange = onChange; self.addImages = addImages
    }

    static func style(_ attributes: [NSAttributedString.Key: Any]) -> MailTextStyle {
        let traits = (attributes[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        var style = MailTextStyle()
        if traits.contains(.bold) { style.insert(.bold) }
        if traits.contains(.italic) { style.insert(.italic) }
        if (attributes[.underlineStyle] as? NSNumber)?.intValue != 0, attributes[.underlineStyle] != nil { style.insert(.underline) }
        if (attributes[.strikethroughStyle] as? NSNumber)?.intValue != 0, attributes[.strikethroughStyle] != nil { style.insert(.strikethrough) }
        return style
    }

    static func attributes(_ style: MailTextStyle) -> [NSAttributedString.Key: Any] {
        var traits = NSFontDescriptor.SymbolicTraits()
        if style.contains(.bold) { traits.insert(.bold) }
        if style.contains(.italic) { traits.insert(.italic) }
        let font = NSFont.systemFont(ofSize: 14)
        var value: [NSAttributedString.Key: Any] = [
            .font: NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: 14) ?? font,
            .foregroundColor: NSColor.textColor
        ]
        if style.contains(.underline) { value[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if style.contains(.strikethrough) { value[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        return value
    }

    static func attributed(_ rich: MailRichText, attachments: [MailDraftAttachment] = []) -> NSAttributedString {
        let value = NSMutableAttributedString(string: rich.text, attributes: attributes([]))
        for span in rich.styles {
            var attrs = attributes(span.style)
            if let link = span.link { attrs[.link] = link }
            if let id = span.inlineImageID {
                attrs[imageKey] = id
                if let file = attachments.first(where: { $0.contentID == id }) { attrs[.attachment] = imageAttachment(file) }
            }
            value.setAttributes(attrs, range: span.range)
        }
        return value
    }

    static func imageAttachment(_ file: MailDraftAttachment) -> NSTextAttachment {
        let attachment = NSTextAttachment()
        // ImageIO creates a bounded thumbnail without decoding the full bitmap.
        if file.data.count <= MailDraftAttachment.maximumFileBytes,
           let source = CGImageSourceCreateWithData(file.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 480] as CFDictionary) {
            let size = NSSize(width: CGFloat(min(320, image.width)), height: CGFloat(image.height) * min(1, 320.0 / CGFloat(image.width)))
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: NSImage(cgImage: image, size: size))
        } else { attachment.attachmentCell = NSTextAttachmentCell(textCell: file.filename) }
        return attachment
    }

    // Programmatic signature, template and AI edits preserve styles in the unchanged prefix and suffix.
    static func retainedStyles(_ styles: [MailStyleSpan], from old: String, to new: String) -> [MailStyleSpan] {
        guard !styles.isEmpty else { return [] }
        let a = old as NSString, b = new as NSString, length = min(a.length, b.length)
        var prefix = 0, suffix = 0
        while prefix < length, a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        if prefix < a.length, (0xDC00...0xDFFF).contains(a.character(at: prefix)) { prefix -= 1 }
        while suffix < length - prefix, a.character(at: a.length - suffix - 1) == b.character(at: b.length - suffix - 1) { suffix += 1 }
        if suffix > 0, (0xDC00...0xDFFF).contains(a.character(at: a.length - suffix)) { suffix -= 1 }
        var result: [MailStyleSpan] = []
        for span in styles {
            let head = NSIntersectionRange(span.range, NSRange(location: 0, length: prefix))
            if head.length > 0 { result.append(span.relocated(to: head)) }
            let tail = NSIntersectionRange(span.range, NSRange(location: a.length - suffix, length: suffix))
            if tail.length > 0 {
                result.append(span.relocated(to: NSRange(location: tail.location + b.length - a.length, length: tail.length)))
            }
        }
        return result
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let editor = MailTextView()
        editor.isRichText = true; editor.importsGraphics = false; editor.allowsUndo = true
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]; editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainerInset = NSSize(width: 10, height: 12)
        editor.typingAttributes = Self.attributes([])
        editor.setAccessibilityLabel(L.string("mail.compose.body"))
        editor.delegate = context.coordinator
        editor.onPasteImage = { [weak coordinator = context.coordinator] data, type in coordinator?.pasteImage(data, type: type) }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.documentView = editor
        controls.editor = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isEditable = editable
        let coordinator = context.coordinator
        coordinator.parent = self
        guard coordinator.text != text || coordinator.styles != styles || coordinator.attachments != attachments else { return }
        coordinator.updating = true
        defer { coordinator.updating = false }
        let value = Self.attributed(.init(text: text, styles: styles), attachments: attachments)
        let caret = min(editor.selectedRange().location, value.length)
        editor.textStorage?.setAttributedString(value)
        editor.setSelectedRange(NSRange(location: caret, length: 0))
        editor.typingAttributes = caret > 0 ? value.attributes(at: caret - 1, effectiveRange: nil) : Self.attributes([])
        coordinator.text = text; coordinator.styles = styles; coordinator.attachments = attachments
        // Native undo entries refer to the text that existed before the model replacement.
        editor.breakUndoCoalescing()
        editor.undoManager?.removeAllActions(withTarget: editor)
        controls.update()
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MailBodyEditor
        var text = ""
        var styles: [MailStyleSpan] = []
        var attachments: [MailDraftAttachment] = []
        var updating = false
        init(parent: MailBodyEditor) { self.parent = parent }
        @MainActor func pasteImage(_ data: Data, type: String) {
            guard parent.editable, data.count <= 5 * 1024 * 1024 else { return }
            let item = MailDraftAttachment(filename: type == "image/png" ? "image.png" : "image.tiff", mimeType: type,
                data: data, contentID: UUID().uuidString.lowercased() + "@agroom.local")
            do { try parent.addImages([item]); parent.controls.insertImages([item]) }
            catch { NSSound.beep() }
        }
        func textDidChange(_ notification: Notification) {
            guard !updating, let editor = notification.object as? NSTextView, let storage = editor.textStorage else { return }
            var spans: [MailStyleSpan] = []
            storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                let style = MailBodyEditor.style(value)
                let link = (value[.link] as? String) ?? (value[.link] as? URL)?.absoluteString
                let safeLink = link.flatMap { MailStyleSpan.isValidLink($0) ? $0 : nil }
                let image = value[MailBodyEditor.imageKey] as? String
                guard !style.isEmpty || safeLink != nil || image != nil else { return }
                if let last = spans.last, last.style == style, last.link == safeLink, last.inlineImageID == nil, image == nil, NSMaxRange(last.range) == range.location {
                    spans[spans.count - 1] = last.relocated(to: NSUnionRange(last.range, range))
                } else { spans.append(.init(range: range, style: style, link: safeLink, inlineImageID: image)) }
            }
            text = editor.string; styles = spans
            parent.onChange(text, spans)
            parent.controls.update()
        }
        func textViewDidChangeSelection(_ notification: Notification) { if !updating { parent.controls.update() } }
    }
}

private final class MailTextView: NSTextView {
    var onPasteImage: ((Data, String) -> Void)?
    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        if let html = board.string(forType: .html), let rich = try? MailRichText.html(html), !rich.text.isEmpty {
            insertText(MailBodyEditor.attributed(rich), replacementRange: selectedRange()); return
        }
        if let data = board.data(forType: .rtf), data.count <= 1024 * 1024 {
            let source = String(decoding: data, as: UTF8.self).lowercased()
            if !source.contains("\\pict"), !source.contains("\\object"), !source.contains("\\nextgraphic"),
               !source.contains("\\file"), !source.contains("includepicture"),
               let attributed = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil) {
                let clean = NSMutableAttributedString(string: attributed.string, attributes: MailBodyEditor.attributes([]))
                attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
                    var attributes = MailBodyEditor.attributes(MailBodyEditor.style(value))
                    let link = (value[.link] as? String) ?? (value[.link] as? URL)?.absoluteString
                    if let link, MailStyleSpan.isValidLink(link) { attributes[.link] = link }
                    clean.setAttributes(attributes, range: range)
                }
                insertText(clean, replacementRange: selectedRange()); return
            }
        }
        if board.string(forType: .string)?.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            for (type, mime) in [(NSPasteboard.PasteboardType.png, "image/png"), (.tiff, "image/tiff")] {
                if let data = board.data(forType: type) { onPasteImage?(data, mime); return }
            }
        }
        pasteAsPlainText(sender)
    }
}

struct MailRichFormattingButtons: View {
    let controls: MailBodyFormatControls
    let insertImages: () -> Void
    @State private var showLink = false
    @State private var link = ""
    var body: some View {
        Group {
            Button { controls.toggle(.strikethrough) } label: { Image(systemName: "strikethrough") }
                .help(L.string("mail.compose.format.strikethrough"))
                .accessibilityLabel(L.string("mail.compose.format.strikethrough"))
            Button { link = ""; showLink = true } label: { Image(systemName: "link") }
                .help(L.string("mail.compose.format.link")).accessibilityLabel(L.string("mail.compose.format.link"))
                .keyboardShortcut("k")
                .popover(isPresented: $showLink) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L.string("mail.compose.format.link"))
                        TextField("https://", text: $link).frame(width: 290)
                        HStack {
                            Button(L.string("common.delete")) { controls.setLink(nil); showLink = false }
                            Spacer()
                            Button(L.string("common.cancel")) { showLink = false }
                            Button(L.string("common.save")) { controls.setLink(link); showLink = false }
                                .disabled(!MailStyleSpan.isValidLink(link))
                        }
                    }.padding()
                }
            Button(action: insertImages) { Image(systemName: "photo.badge.plus") }
                .help(L.string("mail.compose.insertImages")).accessibilityLabel(L.string("mail.compose.insertImages"))
        }.buttonStyle(.borderless)
    }
}

struct MailPresetContentPreview: NSViewRepresentable {
    let preset: MailComposePreset
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false; text.isSelectable = true
            text.textContainerInset = NSSize(width: 8, height: 8)
            text.textStorage?.setAttributedString(MailBodyEditor.attributed(.init(text: preset.body, styles: preset.bodyStyles), attachments: preset.attachments))
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
