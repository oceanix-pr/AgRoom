import AgRoomCore
import AVKit
import PDFKit
import SwiftUI
import WebKit

struct NativeAppMediaView: View {
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    @State private var image: NSImage?
    @State private var document: PDFDocument?
    @State private var player: AVPlayer?
    @State private var localMedia: URL?
    @State private var failed = false
    @State private var loadID = UUID()
    private var reference: String { model.resolve(node.binding, row: row).string }
    private var signature: String {
        reference + ":" + model.mediaSignature(reference: reference) + ":" + model.generation.uuidString
    }
    var body: some View {
        Group {
            if node.type == .webPreview {
                NativeAppWebPreview(content: reference, html: node.configuration?.format == "html")
            } else if let image {
                ZoomableImagePreview(image: image)
            } else if let document {
                NativeAppPDFPreview(document: document)
            } else if let player {
                VideoPlayer(player: player)
            } else if failed || reference.isEmpty {
                Label(L.string("apps.control.previewUnavailable"), systemImage: "doc.questionmark")
                    .foregroundStyle(.secondary)
            } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity, minHeight: node.configuration?.height ?? 280, maxHeight: node.configuration?.height ?? 280)
        .task(id: signature) {
            guard node.type != .webPreview else { return }
            let request = UUID()
            loadID = request
            stop()
            image = nil; document = nil; failed = false
            let generation = model.generation
            do {
                let data = try await model.mediaBytes(reference: reference)
                try Task.checkCancellation()
                guard model.isActive, model.generation == generation, loadID == request else { return }
                switch node.type {
                case .image:
                    let pixels = try await NativeAppImageDecoder.shared.thumbnail(data)
                    try Task.checkCancellation()
                    guard model.isActive, model.generation == generation, loadID == request else { return }
                    image = NativeAppInputImage(name: reference, thumbnail: pixels).image
                case .pdf:
                    guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount <= 512 else { throw NativeAppError(.corruptData) }
                    document = pdf
                case .media:
                    let name = (reference.hasPrefix("artifact:") ? String(reference.dropFirst(9)) : nil)
                        ?? model.availableFiles.first { $0.id == UUID(uuidString: reference) }?.name
                        ?? model.previewFiles.first { $0.id == UUID(uuidString: reference) }?.name ?? "media"
                    let file = try await NativeAppMediaFiles.shared.materialize(data, name: name)
                    if Task.isCancelled || !model.isActive || model.generation != generation || loadID != request {
                        await NativeAppMediaFiles.shared.remove(file); return
                    }
                    localMedia = file
                    let asset = AVURLAsset(url: file, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
                    guard try await asset.load(.isPlayable) else { throw NativeAppError(.corruptData) }
                    try Task.checkCancellation()
                    guard model.isActive, model.generation == generation, loadID == request else { stop(); return }
                    let previewPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    previewPlayer.allowsExternalPlayback = false
                    player = previewPlayer
                default: break
                }
            } catch {
                guard loadID == request else { return }
                if !Task.isCancelled { failed = true }
                stop()
            }
        }
        .onChange(of: model.isActive) { _, active in if !active { loadID = UUID(); stop(); image = nil; document = nil } }
        .onDisappear { loadID = UUID(); stop() }
    }
    private func stop() {
        player?.pause(); player?.replaceCurrentItem(with: nil); player = nil
        if let url = localMedia {
            localMedia = nil
            Task { await NativeAppMediaFiles.shared.remove(url) }
        }
    }
}

private actor NativeAppMediaFiles {
    static let shared = NativeAppMediaFiles()
    func materialize(_ data: Data, name: String) throws -> URL {
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgRoom-AppPreview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let path = folder.appendingPathComponent(name)
        do {
            try data.write(to: path, options: .atomic)
            return path
        } catch {
            do { try FileManager.default.removeItem(at: folder) }
            catch { HubLogger.shared.warning("App media preview cleanup failed.") }
            throw error
        }
    }
    func remove(_ file: URL) {
        do { try FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        catch { HubLogger.shared.warning("App media preview cleanup failed.") }
    }
}

private struct NativeAppPDFPreview: NSViewRepresentable {
    let document: PDFDocument
    func makeNSView(context: Context) -> NativeAppReadOnlyPDFView {
        let view = NativeAppReadOnlyPDFView()
        view.autoScales = true; view.displayMode = .singlePageContinuous
        return view
    }
    func updateNSView(_ view: NativeAppReadOnlyPDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeAppReadOnlyPDFView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 320, height: proposal.height ?? 240)
    }
}

private final class NativeAppReadOnlyPDFView: PDFView {
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func perform(_ action: PDFAction) {
        // Document navigation stays local. Imported PDF actions cannot open URLs, files or print dialogs.
        if action is PDFActionGoTo { super.perform(action) }
    }
}

struct NativeAppWebPreview: NSViewRepresentable {
    let content: String
    let html: Bool
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        let signature = (html ? "html:" : "text:") + content
        guard context.coordinator.signature != signature else { return }
        context.coordinator.signature = signature
        let body = html ? content : "<pre>" + content.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;") + "</pre>"
        let policy = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'"
        view.loadHTMLString("<!doctype html><html><head><meta http-equiv=\"Content-Security-Policy\" content=\""
            + policy + "\"><meta charset=\"utf-8\"><style>body{font:14px system-ui;padding:12px}pre{white-space:pre-wrap;overflow-wrap:anywhere}</style></head><body>"
            + body + "</body></html>", baseURL: nil)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading(); view.navigationDelegate = nil
    }
    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var signature: String?
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.navigationType == .other && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
        }
    }
}
