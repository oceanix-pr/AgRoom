import SwiftUI
import AgRoomCore

struct MarkdownRichBlock: View {
    let resource: MarkdownRenderedResource?
    let failed: Bool
    let source: String
    let language: String
    var alternative = ""
    var isImage = false
    var failure: MarkdownResourceError?
    var typography = ReadingTypography()
    @State private var showingImage = false
    @State private var showingSource = false
    @State private var copiedSource = false

    private var isDiagram: Bool { language.lowercased() == "mermaid" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let resource {
                HStack(spacing: 8) {
                    if !isImage {
                        Button { copySource() } label: {
                            Label(
                                L.string(copiedSource ? "common.copied" : "common.copy"),
                                systemImage: copiedSource ? "checkmark" : "doc.on.doc"
                            )
                            .foregroundStyle(copiedSource ? Color.green : NavigationAppearance.supportingText)
                        }
                        .buttonStyle(HoverHighlightButtonStyle())
                        Button(L.string("md.resource.source")) { showingSource.toggle() }
                            .buttonStyle(HoverHighlightButtonStyle())
                    }
                    Spacer(minLength: 0)
                    Button { showingImage = true } label: {
                        Label(L.string("md.resource.expand"), systemImage: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(HoverHighlightButtonStyle())
                }
                .font(MeetTypography.secondary)

                Button { showingImage = true } label: {
                    MarkdownResourceImage(image: resource.displayImage, fillsWidth: isDiagram)
                        .allowsHitTesting(false)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(isImage ? (alternative.isEmpty ? L.string("md.image") : alternative) : language)
                .help(L.string("md.resource.expand"))
                if showingSource { CodeBlockView(code: source, language: language, typography: typography) }
            } else {
                HStack(spacing: 6) {
                    if !failed { ProgressView().controlSize(.mini) }
                    Label(L.string(failed ? (failure?.messageKey ?? "md.resource.failed") : "md.resource.loading"), systemImage: failed ? "exclamationmark.triangle" : "photo")
                    if isImage, !alternative.isEmpty { Text(alternative).textSelection(.enabled) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !isImage { CodeBlockView(code: source, language: language, typography: typography) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: source) { _, _ in showingImage = false; showingSource = false }
        .sheet(isPresented: $showingImage) {
            if let resource {
                MarkdownResourcePreview(resource: resource, name: isImage ? alternative : language, initiallyFitsWidth: isDiagram)
            }
        }
    }

    private func copySource() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(source, forType: .string)
        copiedSource = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            copiedSource = false
        }
    }
}

/// 图表使用容器的全部宽度；高度只由比例决定，不额外压缩长图。
struct MarkdownResourceImage: NSViewRepresentable {
    let image: NSImage
    var fillsWidth = false

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.imageAlignment = .alignLeft
        view.image = image
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) { view.image = image }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        let size = image.size
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? size.width
        let width = max(1, fillsWidth ? proposedWidth : min(proposedWidth, size.width))
        return CGSize(width: width, height: width * max(1, size.height) / max(1, size.width))
    }
}

/// 预览复用已校验的内存资源，图表优先用 PDF 矢量表示，缩放时不重新运行脚本。
struct MarkdownResourcePreview: View {
    let resource: MarkdownRenderedResource
    let name: String
    @Environment(\.dismiss) private var dismiss
    var initiallyFitsWidth = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(name.isEmpty ? L.string("md.image") : name).lineLimit(1)
                Spacer()
                Button(L.string("chat.imageviewer.copy"), action: copyImage)
                Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ZoomableImagePreview(image: resource.displayImage, initialZoom: initiallyFitsWidth ? .fitWidth : .fitWindow,
                                showsDocumentScales: true)
        }
        .padding(16)
        .resizableSheet(minWidth: 480, idealWidth: 1_000, minHeight: 320, idealHeight: 720)
    }

    private func copyImage() {
        let board = NSPasteboard.general
        board.clearContents()
        if let pdf = resource.vectorPDF {
            board.declareTypes([.pdf, .tiff], owner: nil)
            board.setData(pdf, forType: .pdf)
            if let tiff = resource.image.tiffRepresentation { board.setData(tiff, forType: .tiff) }
        } else { board.writeObjects([resource.image]) }
    }
}
