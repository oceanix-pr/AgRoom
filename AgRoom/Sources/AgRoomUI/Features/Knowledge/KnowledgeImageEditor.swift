import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AgRoomCore

enum KnowledgeImageInput: Sendable {
    case file(URL)
    case bytes(Data, String)
}

/// 暴露 NSTextView 插入能力给知识库图片插入等外部操作。
@MainActor
final class MarkdownEditorHandle {
    weak var textView: NSTextView?

    func insert(_ snippet: String) {
        guard let textView else { return }
        textView.insertText(snippet, replacementRange: textView.selectedRange())
    }
}

/// Native text editing keeps the caret/undo stack and intercepts image paste and
/// drops. Ordinary text, links and Markdown retain NSTextView's standard behavior.
struct KnowledgeImageTextEditor: NSViewRepresentable {
    @Binding var text: String
    let handle: MarkdownEditorHandle
    let pointSize: CGFloat
    let onImages: ([KnowledgeImageInput]) -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let editor = KnowledgeImageTextView()
        editor.isRichText = false; editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false; editor.isAutomaticDashSubstitutionEnabled = false
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]; editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.drawsBackground = false; editor.textColor = .labelColor
        editor.registerForDraggedTypes([.fileURL, .png, .tiff])
        editor.delegate = context.coordinator; editor.onImages = onImages
        editor.string = text; handle.textView = editor
        scroll.documentView = editor; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? KnowledgeImageTextView else { return }
        context.coordinator.text = $text
        editor.onImages = onImages
        editor.isEditable = context.environment.isEnabled
        if editor.string != text { editor.string = text }
        editor.font = .monospacedSystemFont(ofSize: pointSize, weight: .regular)
        handle.textView = editor
    }
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        (view.documentView as? KnowledgeImageTextView)?.onImages = nil
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text.wrappedValue = editor.string }
        }
    }
}

@MainActor
private final class KnowledgeImageTextView: NSTextView {
    var onImages: (([KnowledgeImageInput]) -> Void)?
    override func paste(_ sender: Any?) {
        let images = Self.images(from: .general)
        if !images.isEmpty, let onImages { onImages(images) } else { super.paste(sender) }
    }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.hasImages(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.hasImages(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let images = Self.images(from: sender.draggingPasteboard)
        guard !images.isEmpty, let onImages else { return super.performDragOperation(sender) }
        onImages(images); return true
    }
    private static func hasImages(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.png, .tiff]) != nil || !imageFiles(pasteboard).isEmpty
    }
    private static func imageFiles(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter { OCRService.supportedExtensions.contains($0.pathExtension.lowercased()) }
    }
    private static func images(from pasteboard: NSPasteboard) -> [KnowledgeImageInput] {
        let files = imageFiles(pasteboard)
        if !files.isEmpty { return files.map(KnowledgeImageInput.file) }
        for (type, name) in [(NSPasteboard.PasteboardType.png, "pasted.png"), (.tiff, "pasted.tiff")] {
            if let data = pasteboard.data(forType: type) { return [.bytes(data, name)] }
        }
        return []
    }
}
