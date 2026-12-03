import AppKit
import Markdown
import SwiftUI
import AgRoomCore

struct NativeAppDocumentEditor: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    @State private var command: NativeAppTextCommand?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SwiftUI.Text(node.textKey.map(model.text) ?? "").font(.headline)
                Spacer()
                if node.type == .richTextEditor {
                    Menu(L.string("apps.editor.format")) {
                        ForEach(["bold", "italic", "underline", "strike", "leading", "center", "trailing"], id: \.self) { name in
                            Button(L.string("apps.font." + name)) { command = .init(kind: name) }.disabled(node.configuration?.advanced?.editor?.readOnly == true)
                        }
                    }.menuStyle(.borderlessButton).fixedSize()
                }
                Button(L.string("apps.editor.find")) { command = .init(kind: "find") }.buttonStyle(.borderless)
            }
            if node.type == .markdownEditor, node.configuration?.advanced?.editor?.showsPreview == true {
                HStack(alignment: .top, spacing: 8) {
                    NativeAppEditableText(node: node, model: model, row: row, command: command)
                    NativeAppMarkdownPreview(source: model.inputValue(node)?.string ?? "")
                }.frame(height: node.configuration?.height ?? 320)
            } else {
                NativeAppEditableText(node: node, model: model, row: row, command: command).frame(height: node.configuration?.height ?? 280)
            }
        }
    }
}

private struct NativeAppTextCommand: Equatable {
    let id = UUID()
    let kind: String
}

private struct NativeAppEditableText: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    let command: NativeAppTextCommand?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let text = LocalTextView(frame: .zero)
        text.delegate = context.coordinator; text.isRichText = node.type == .richTextEditor
        text.importsGraphics = false; text.allowsImageEditing = false; text.allowsUndo = true
        text.usesFindBar = true; text.isIncrementalSearchingEnabled = true
        text.isAutomaticLinkDetectionEnabled = false; text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticQuoteSubstitutionEnabled = false; text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isVerticallyResizable = true; text.isHorizontallyResizable = node.configuration?.advanced?.editor?.wraps == false
        text.minSize = .zero; text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]; text.textContainerInset = NSSize(width: 8, height: 8)
        text.textContainer?.widthTracksTextView = !text.isHorizontallyResizable
        text.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.font = node.type == .richTextEditor ? .systemFont(ofSize: 14) : .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.textColor = .textColor
        scroll.documentView = text; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = text.isHorizontallyResizable
        scroll.autohidesScrollers = true; scroll.borderType = .bezelBorder
        if node.type == .codeEditor, node.configuration?.advanced?.editor?.showsLineNumbers != false {
            let ruler = LineRuler(scrollView: scroll, orientation: .verticalRuler)
            ruler.clientView = text; scroll.verticalRulerView = ruler; scroll.hasVerticalRuler = true; scroll.rulersVisible = true
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? LocalTextView else { return }
        let coordinator = context.coordinator; coordinator.parent = self
        text.placeholder = node.configuration?.advanced?.editor?.placeholderKey.map(model.text) ?? ""
        let paragraph = NSMutableParagraphStyle(); paragraph.defaultTabInterval = Double(node.configuration?.advanced?.editor?.tabWidth ?? 4) * 8
        text.defaultParagraphStyle = paragraph
        text.isEditable = enabled && model.isActive && !model.isBusy && node.configuration?.advanced?.editor?.readOnly != true
        text.setAccessibilityLabel(node.textKey.map(model.text) ?? "")
        let value = model.inputValue(node) ?? .string("")
        if value != coordinator.value && !text.hasMarkedText() {
            coordinator.replace(text, value: value); text.undoManager?.removeAllActions()
        }
        if model.interaction.focusID == node.id, coordinator.focusRequest != model.interaction.focusRequest, enabled {
            coordinator.focusRequest = model.interaction.focusRequest; text.window?.makeFirstResponder(text)
        }
        if let command, command.id != coordinator.commandID, enabled {
            coordinator.commandID = command.id; text.window?.makeFirstResponder(text)
            guard text.isEditable || command.kind == "find" else { return }
            switch command.kind {
            case "bold": coordinator.toggleTrait(.boldFontMask, in: text)
            case "italic": coordinator.toggleTrait(.italicFontMask, in: text)
            case "underline": text.underline(nil)
            case "leading": text.alignLeft(nil)
            case "center": text.alignCenter(nil)
            case "trailing": text.alignRight(nil)
            case "strike":
                let range = text.selectedRange()
                let old = text.typingAttributes[.strikethroughStyle] as? Int ?? 0
                if range.length > 0 {
                    text.textStorage?.addAttribute(.strikethroughStyle, value: old == 0 ? NSUnderlineStyle.single.rawValue : 0, range: range)
                    text.didChangeText()
                } else { text.typingAttributes[.strikethroughStyle] = old == 0 ? NSUnderlineStyle.single.rawValue : 0 }
            case "find":
                let item = NSMenuItem(); item.tag = NSTextFinder.Action.showFindInterface.rawValue; text.performFindPanelAction(item)
            default: break
            }
        }
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        coordinator.highlightTask?.cancel(); (view.documentView as? NSTextView)?.delegate = nil
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeAppEditableText
        var updating = false
        var value: NativeAppValue?
        var commandID: UUID?, focusRequest: UUID?
        var highlightTask: Task<Void, Never>?
        init(_ parent: NativeAppEditableText) { self.parent = parent }
        func replace(_ text: NSTextView, value: NativeAppValue) {
            updating = true; defer { updating = false }
            let selected = text.selectedRange()
            if parent.node.type == .richTextEditor, let document = try? NativeAppRichTextDocument.parse(value) { text.textStorage?.setAttributedString(document.attributed) }
            else { text.string = value.string }
            self.value = value
            let length = (text.string as NSString).length
            text.setSelectedRange(NSRange(location: min(selected.location, length), length: min(selected.length, max(0, length - min(selected.location, length)))))
            (text.enclosingScrollView?.verticalRulerView as? LineRuler)?.needsDisplay = true
            highlight(text)
        }
        func toggleTrait(_ trait: NSFontTraitMask, in text: NSTextView) {
            let range = text.selectedRange()
            let manager = NSFontManager.shared
            let initial = (text.typingAttributes[.font] as? NSFont) ?? text.font ?? .systemFont(ofSize: 14)
            let removing = manager.traits(of: initial).contains(trait)
            if range.length == 0 { text.typingAttributes[.font] = removing ? manager.convert(initial, toNotHaveTrait: trait) : manager.convert(initial, toHaveTrait: trait); return }
            guard text.shouldChangeText(in: range, replacementString: nil), let storage = text.textStorage else { return }
            let old = storage.attributedSubstring(from: NSRange(location: 0, length: storage.length))
            text.undoManager?.registerUndo(withTarget: text) { view in
                MainActor.assumeIsolated { view.textStorage?.setAttributedString(old); view.didChangeText() }
            }
            storage.beginEditing()
            storage.enumerateAttribute(.font, in: range) { value, run, _ in
                let font = value as? NSFont ?? initial
                storage.addAttribute(.font, value: removing ? manager.convert(font, toNotHaveTrait: trait) : manager.convert(font, toHaveTrait: trait), range: run)
            }
            storage.endEditing(); text.didChangeText()
        }
        func textDidChange(_ notification: Notification) {
            guard !updating, let text = notification.object as? NSTextView, !text.hasMarkedText(), parent.model.isActive, !parent.model.isBusy else { return }
            let previous = value
            do {
                let next: NativeAppValue = parent.node.type == .richTextEditor
                    ? try .encoding(NativeAppRichTextDocument.capturing(text.attributedString())) : .string(text.string)
                value = next; parent.model.userSetValue(next, node: parent.node, row: parent.row)
                if parent.model.inputValue(parent.node) != next, let previous { replace(text, value: previous) }
                else { highlight(text) }
            } catch {
                parent.model.error = L.errorDescription(error)
                if let previous { replace(text, value: previous) }
            }
            text.enclosingScrollView?.verticalRulerView?.needsDisplay = true
        }
        func textDidBeginEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onFocus, node: parent.node, row: parent.row) }
        func textDidEndEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onBlur, node: parent.node, row: parent.row) }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool { true }
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let action = parent.node.onEscape {
                parent.model.dispatchUserEvent(action, node: parent.node, row: parent.row); return true
            }
            if commandSelector == #selector(NSResponder.insertTab(_:)), parent.node.type == .codeEditor, textView.isEditable {
                textView.insertText(String(repeating: " ", count: parent.node.configuration?.advanced?.editor?.tabWidth ?? 4), replacementRange: textView.selectedRange()); return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)), NSEvent.modifierFlags.contains(.command), parent.node.onSubmit != nil {
                parent.model.submit(parent.node, row: parent.row); return true
            }
            return false
        }
        private func highlight(_ text: NSTextView) {
            guard parent.node.type == .codeEditor else { return }
            highlightTask?.cancel()
            let source = text.string, language = parent.node.configuration?.advanced?.editor?.language ?? "plain", generation = parent.model.generation
            highlightTask = Task { [weak self, weak text] in
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                let spans = await Task.detached(priority: .utility) { NativeAppSyntax.spans(source, language: language) }.value
                guard let self, let text, !Task.isCancelled, self.parent.model.isActive, self.parent.model.generation == generation, text.string == source else { return }
                self.updating = true; defer { self.updating = false }
                text.textStorage?.beginEditing()
                text.textStorage?.addAttribute(.foregroundColor, value: NSColor.textColor, range: NSRange(location: 0, length: (source as NSString).length))
                for span in spans {
                    let color: NSColor = switch span.kind { case 0: .systemPurple; case 1: .systemBlue; case 2: .systemRed; default: .secondaryLabelColor }
                    text.textStorage?.addAttribute(.foregroundColor, value: color, range: span.range)
                }
                text.textStorage?.endEditing()
            }
        }
    }
    private final class LocalTextView: NSTextView {
        var placeholder = "" { didSet { needsDisplay = true } }
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            if string.isEmpty, !placeholder.isEmpty { placeholder.draw(at: NSPoint(x: textContainerInset.width, y: textContainerInset.height), withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor]) }
        }
        override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            // User paste remains text; attachments and RTF objects cannot import external resources.
            guard let string = pboard.string(forType: .string), string.utf8.count <= 32 * 1024 else { return false }
            insertText(string, replacementRange: selectedRange()); return true
        }
        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            sender.draggingPasteboard.string(forType: .string) != nil && isEditable ? .copy : []
        }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { readSelection(from: sender.draggingPasteboard, type: .string) }
    }
    private final class LineRuler: NSRulerView {
        override var isFlipped: Bool { true }
        override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) { super.init(scrollView: scrollView, orientation: orientation); ruleThickness = 48 }
        required init(coder: NSCoder) { super.init(coder: coder) }
        override func drawHashMarksAndLabels(in rect: NSRect) {
            guard let text = clientView as? NSTextView, let manager = text.layoutManager, let container = text.textContainer else { return }
            NSColor.windowBackgroundColor.setFill(); bounds.fill()
            let string = text.string as NSString, visible = text.visibleRect
            var location = 0, number = 1
            while location < string.length {
                let line = string.lineRange(for: NSRange(location: location, length: 0))
                let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: location, length: min(1, line.length)), actualCharacterRange: nil)
                let box = manager.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: text.textContainerInset.width, dy: text.textContainerInset.height)
                if box.maxY >= visible.minY && box.minY <= visible.maxY {
                    let label = String(number) as NSString
                    label.draw(at: NSPoint(x: 6, y: box.minY - visible.minY), withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor])
                }
                if box.minY > visible.maxY { break }
                location = NSMaxRange(line); number += 1
            }
        }
    }
}

private enum NativeAppSyntax {
    struct Span: Sendable { let range: NSRange; let kind: Int }
    static func spans(_ string: String, language: String) -> [Span] {
        guard language != "plain", string.utf8.count <= 32 * 1024 else { return [] }
        let keywords = #"\b(?:if|else|for|while|def|class|return|import|from|let|var|func|struct|enum|public|private|throw|try|await|async|guard|SELECT|FROM|WHERE|UPDATE|INSERT|DELETE|true|false|null|None|True|False)\b"#
        var patterns = [(keywords, 0), (#"\b\d+(?:\.\d+)?\b"#, 1), (#""(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'"#, 2)]
        patterns.append((language == "python" || language == "markdown" ? #"(?m)#.*$"# : #"(?m)//.*$|/\*[\s\S]*?\*/"#, 3))
        var spans: [Span] = []
        for (pattern, kind) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: language == "sql" ? .caseInsensitive : []) else { continue }
            for match in regex.matches(in: string, range: NSRange(location: 0, length: (string as NSString).length)).prefix(2048) { spans.append(Span(range: match.range, kind: kind)) }
        }
        return spans
    }
}

@MainActor extension NativeAppRichTextDocument {
    var attributed: NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.textColor])
        for run in runs {
            var attributes: [NSAttributedString.Key: Any] = [:]
            if let font = run.font {
                attributes[.font] = font.nativeFont
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = font.alignment == "center" ? .center : font.alignment == "trailing" ? .right : font.alignment == "justified" ? .justified : .left
                paragraph.lineSpacing = font.lineSpacing ?? 0; attributes[.paragraphStyle] = paragraph
            }
            if let color = run.foreground ?? run.font?.color { attributes[.foregroundColor] = NSColor(NativeAppInputControl.color(color)) }
            if let color = run.background { attributes[.backgroundColor] = NSColor(NativeAppInputControl.color(color)) }
            if run.underline == true || run.font?.underline == true { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.strikethrough == true || run.font?.strikethrough == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            result.addAttributes(attributes, range: NSRange(location: run.location, length: run.length))
        }
        return result
    }
    static func capturing(_ text: NSAttributedString) throws -> Self {
        var runs: [Run] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            var run = Run(location: range.location, length: range.length)
            if let font = attributes[.font] as? NSFont { run.font = .capturing(font) }
            if let color = attributes[.foregroundColor] as? NSColor, color != .textColor && color != .labelColor { run.foreground = NativeAppFontEditor.hex(color) }
            if let color = attributes[.backgroundColor] as? NSColor { run.background = NativeAppFontEditor.hex(color) }
            run.underline = (attributes[.underlineStyle] as? Int ?? 0) != 0
            run.strikethrough = (attributes[.strikethroughStyle] as? Int ?? 0) != 0
            if let paragraph = attributes[.paragraphStyle] as? NSParagraphStyle {
                if run.font == nil { run.font = .init() }
                run.font?.alignment = paragraph.alignment == .center ? "center" : paragraph.alignment == .right ? "trailing" : paragraph.alignment == .justified ? "justified" : "leading"
                run.font?.lineSpacing = paragraph.lineSpacing
            }
            if range.length > 0 { runs.append(run) }
        }
        let document = Self(text: text.string, runs: runs)
        try document.validate(); return document
    }
}

struct NativeAppMarkdownPreview: View {
    let source: String
    var body: some View { NativeAppWebPreview(content: Self.html(Document(parsing: source)), html: true) }
    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func html(_ markup: any Markup, depth: Int = 0) -> String {
        guard depth <= 24 else { return "" }
        if let text = markup as? Markdown.Text { return escaped(text.string) }
        if let code = markup as? InlineCode { return "<code>" + escaped(code.code) + "</code>" }
        if let code = markup as? CodeBlock { return "<pre><code>" + escaped(code.code) + "</code></pre>" }
        let children = markup.children.map { html($0, depth: depth + 1) }.joined()
        if let heading = markup as? Heading { return "<h\(heading.level)>" + children + "</h\(heading.level)>" }
        if markup is Paragraph { return "<p>" + children + "</p>" }
        if markup is Strong { return "<strong>" + children + "</strong>" }
        if markup is Emphasis { return "<em>" + children + "</em>" }
        if markup is Strikethrough { return "<s>" + children + "</s>" }
        if markup is UnorderedList { return "<ul>" + children + "</ul>" }
        if markup is OrderedList { return "<ol>" + children + "</ol>" }
        if markup is ListItem { return "<li>" + children + "</li>" }
        if markup is BlockQuote { return "<blockquote>" + children + "</blockquote>" }
        if markup is SoftBreak { return "\n" }
        if markup is LineBreak { return "<br>" }
        if markup is ThematicBreak { return "<hr>" }
        if markup is Markdown.Table { return "<table>" + children + "</table>" }
        if markup is Markdown.Table.Head { return "<thead><tr>" + children + "</tr></thead>" }
        if markup is Markdown.Table.Body { return "<tbody>" + children + "</tbody>" }
        if markup is Markdown.Table.Row { return "<tr>" + children + "</tr>" }
        if markup is Markdown.Table.Cell { return "<td>" + children + "</td>" }
        // Links, raw HTML and image URLs are never navigated or fetched by a local preview.
        return children
    }
}
