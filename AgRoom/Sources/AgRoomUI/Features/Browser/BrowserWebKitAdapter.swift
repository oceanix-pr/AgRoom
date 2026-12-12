import AgRoomCore
import Foundation
import WebKit

@MainActor
protocol BrowserPageAdapter {
    func evaluate(_ view: WKWebView, script: String, world: WKContentWorld) async throws -> String?
    func capture(_ view: WKWebView, rect: CGRect, scale: Double) async throws -> CGImage
}

@MainActor
struct BrowserWebKitAdapter: BrowserPageAdapter {
    func evaluate(_ view: WKWebView, script: String, world: WKContentWorld) async throws -> String? {
        try Task.checkCancellation()
        try ForegroundInteractions.current?.run.check()
        return try await InteractionDeadline.bridge { finish in
            view.evaluateJavaScript(script, in: nil, in: world) { result in
                switch result {
                case .success(let value): finish(.success(value as? String))
                case .failure(let error):
                    HubLogger.shared.warning("WebKit evaluate failed: \(HubLogger.safeErrorSummary(error))")
                    finish(.failure(InteractionError.unavailable))
                }
            }
        }
    }

    func capture(_ view: WKWebView, rect: CGRect, scale: Double) async throws -> CGImage {
        try Task.checkCancellation()
        try ForegroundInteractions.current?.run.check()
        guard rect.isUsable, scale.isFinite, scale > 0 else { throw InteractionError.unsafeCapture }
        let config = WKSnapshotConfiguration()
        config.rect = rect
        let factor = min(1, Double(InteractionLimits.longEdge) / (max(rect.width, rect.height) * scale))
        config.snapshotWidth = NSNumber(value: max(1, (rect.width * factor).rounded(.down)))
        return try await InteractionDeadline.bridge { finish in
            view.takeSnapshot(with: config) { image, error in
                if let error {
                    HubLogger.shared.warning("WebKit capture failed: \(HubLogger.safeErrorSummary(error))")
                    finish(.failure(InteractionError.unsafeCapture))
                    return
                }
                autoreleasepool {
                    guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        finish(.failure(InteractionError.unsafeCapture)); return
                    }
                    finish(.success(cg))
                }
            }
        }
    }
}

enum BrowserStability {
    struct Privacy: Codable, Equatable {
        let viewport: CGRect
        let masks: [CGRect]
        let revision: Int
    }
    @concurrent static func decode<T: Decodable & Sendable>(_ type: T.Type, from string: String, bytes: Int = 2 << 20) async throws -> T {
        try Task.checkCancellation()
        let data = Data(string.utf8)
        guard data.count <= bytes else { throw InteractionError.budgetExceeded }
        let value = try JSONDecoder().decode(type, from: data)
        try Task.checkCancellation()
        return value
    }
    @concurrent static func document(_ result: String, url: URL) async throws -> WebDocument {
        struct RenderedPage: Decodable { let html: String; let truncated: Bool }
        let page = try await decode(RenderedPage.self, from: result, bytes: 12_000_000)
        let document = WebDocument.extract(page.html, url: url, truncated: page.truncated, retrieval: "browser")
        try Task.checkCancellation()
        return document
    }
}
