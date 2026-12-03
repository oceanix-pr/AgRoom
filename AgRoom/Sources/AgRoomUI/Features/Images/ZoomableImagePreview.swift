import SwiftUI

struct ZoomableImagePreview: View {
    let image: NSImage
    let showsDocumentScales: Bool
    @State private var zoom: ImagePreviewZoom

    init(image: NSImage, initialZoom: ImagePreviewZoom = .fitWindow, showsDocumentScales: Bool = false) {
        self.image = image
        self.showsDocumentScales = showsDocumentScales
        _zoom = State(initialValue: initialZoom)
    }

    var body: some View {
        GeometryReader { geometry in
            let viewport = CGSize(width: geometry.size.width, height: max(1, geometry.size.height - 40))
            let scale = zoom.scale(content: image.size, viewport: viewport)
            VStack(spacing: 8) {
                ImageZoomCanvas(image: image, scale: scale, anchorsTop: zoom == .fitWidth) { value in zoom = .actual(value) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 12) {
                    Button { zoom = .actual(max(0.02, scale / 1.25)) } label: { Image(systemName: "minus.magnifyingglass") }
                        .help(L.string("chat.imageviewer.zoom.out"))
                        .accessibilityLabel(L.string("chat.imageviewer.zoom.out"))
                        .disabled(scale <= 0.02)
                    Text("\(Int((scale * 100).rounded()))%")
                        .monospacedDigit().frame(minWidth: 52)
                    Button { zoom = .actual(min(16, scale * 1.25)) } label: { Image(systemName: "plus.magnifyingglass") }
                        .help(L.string("chat.imageviewer.zoom.in"))
                        .accessibilityLabel(L.string("chat.imageviewer.zoom.in"))
                        .disabled(scale >= 16)
                    Divider().frame(height: 16)
                    if showsDocumentScales {
                        Button(L.string("md.resource.fit_width")) { zoom = .fitWidth }
                        Button(L.string("md.resource.fit_window")) { zoom = .fitWindow }
                        Button("100%") { zoom = .actual(1) }
                    } else {
                        Button(L.string("chat.imageviewer.zoom.reset"), systemImage: "arrow.counterclockwise") { zoom = .fitWindow }
                            .labelStyle(.iconOnly)
                            .help(L.string("chat.imageviewer.zoom.reset"))
                    }
                    Spacer(minLength: 0)
                }
                .buttonStyle(.borderless)
                .frame(height: 32)
            }
        }
    }
}

enum ImagePreviewZoom: Equatable {
    case fitWidth
    case fitWindow
    case actual(CGFloat)

    func scale(content: CGSize, viewport: CGSize) -> CGFloat {
        guard content.width > 0, content.height > 0, viewport.width > 0, viewport.height > 0 else { return 1 }
        let scale: CGFloat
        switch self {
        case .fitWidth: scale = viewport.width / content.width
        case .fitWindow: return min(viewport.width / content.width, viewport.height / content.height, 1)
        case .actual(let value): scale = value
        }
        return min(16, max(0.02, scale))
    }
}

struct ImageZoomCanvas: NSViewRepresentable {
    let image: NSImage
    let scale: CGFloat
    var anchorsTop = false
    let onZoom: (CGFloat) -> Void

    func makeNSView(context: Context) -> ImageZoomScrollView {
        let view = ImageZoomScrollView()
        view.hasHorizontalScroller = true
        view.hasVerticalScroller = true
        view.autohidesScrollers = true
        view.scrollerStyle = .overlay
        view.drawsBackground = false
        view.borderType = .noBorder
        view.documentView = view.canvas
        return view
    }

    func updateNSView(_ view: ImageZoomScrollView, context: Context) {
        view.onZoom = onZoom
        view.update(image: image, scale: scale, anchorsTop: anchorsTop)
    }
}

@MainActor
final class ImageZoomScrollView: NSScrollView {
    fileprivate let canvas = ImageCanvasDocument()
    private var scale: CGFloat = 1
    private var hasLaidOutImage = false
    var onZoom: ((CGFloat) -> Void)?

    func update(image: NSImage, scale: CGFloat, anchorsTop: Bool) {
        let previous = self.scale
        let preserveFocus = hasLaidOutImage
        let oldOrigin = canvas.imageView.frame.origin
        let focus = CGPoint(x: (contentView.bounds.midX - oldOrigin.x) / previous,
                            y: ((anchorsTop ? contentView.bounds.minY : contentView.bounds.midY) - oldOrigin.y) / previous)
        let changed = abs(previous - scale) > 0.0001
        self.scale = scale
        canvas.imageView.image = image
        layoutCanvas()
        if changed, preserveFocus {
            // 宽度适配时保留当前阅读位置的顶部，手动缩放则保留视口中心。
            let origin = CGPoint(x: anchorsTop ? 0 : canvas.imageView.frame.minX + focus.x * scale - contentView.bounds.width / 2,
                                 y: canvas.imageView.frame.minY + focus.y * scale - (anchorsTop ? 0 : contentView.bounds.height / 2))
            scroll(to: origin)
        }
    }

    override func layout() {
        super.layout()
        layoutCanvas()
    }

    override func magnify(with event: NSEvent) {
        onZoom?(min(16, max(0.02, scale * (1 + event.magnification))))
    }

    private func layoutCanvas() {
        guard let image = canvas.imageView.image, contentView.bounds.width > 0, contentView.bounds.height > 0 else { return }
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let viewport = contentView.bounds.size
        let documentSize = CGSize(width: max(viewport.width, size.width), height: max(viewport.height, size.height))
        canvas.setFrameSize(documentSize)
        canvas.imageView.frame = NSRect(x: (documentSize.width - size.width) / 2, y: (documentSize.height - size.height) / 2,
                                        width: size.width, height: size.height)
        hasLaidOutImage = true
    }

    fileprivate func scroll(to origin: CGPoint) {
        let rect = contentView.constrainBoundsRect(NSRect(origin: origin, size: contentView.bounds.size))
        contentView.scroll(to: rect.origin)
        reflectScrolledClipView(contentView)
    }
}

@MainActor
fileprivate final class ImageCanvasDocument: NSView {
    let imageView = PannableImageView()
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
fileprivate final class PannableImageView: NSImageView {
    private var dragOrigin: CGPoint?
    private var scrollOrigin = CGPoint.zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = event.locationInWindow
        scrollOrigin = enclosingScrollView?.contentView.bounds.origin ?? .zero
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOrigin, let scroll = enclosingScrollView as? ImageZoomScrollView else { return }
        scroll.scroll(to: CGPoint(x: scrollOrigin.x - (event.locationInWindow.x - dragOrigin.x),
                                  y: scrollOrigin.y + (event.locationInWindow.y - dragOrigin.y)))
    }

    override func mouseUp(with event: NSEvent) {
        if dragOrigin != nil { NSCursor.pop() }
        dragOrigin = nil
    }
}
