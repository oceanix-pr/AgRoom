import Foundation
import WebKit
import AppKit
import SwiftUI
import AgRoomCore

/// WKUIDelegate 桥接：老系统弹窗三件套。
/// - createWebViewWith：window.open 弹窗 → 注册为 BrowserService 新标签（Agent 可见可操作）
/// - alert/confirm：NSAlert 桥接（未实现时内核静默吞掉，confirm 恒 false 导致流程中断）
@MainActor
final class TabUIDelegate: NSObject, WKUIDelegate {
    private let canPresent: (WKWebView) -> Bool
    private let onCreatePopup: (WKWebViewConfiguration) -> WKWebView?
    private let onClose: () -> Void
    private let onBlocked: () -> Void
    private var recentDialogs: [(host: String, time: TimeInterval)] = []
    private weak var dialogSheet: NSWindow?

    init(canPresent: @escaping (WKWebView) -> Bool, onBlocked: @escaping () -> Void,
         onCreatePopup: @escaping (WKWebViewConfiguration) -> WKWebView?, onClose: @escaping () -> Void) {
        self.canPresent = canPresent
        self.onBlocked = onBlocked
        self.onCreatePopup = onCreatePopup
        self.onClose = onClose
    }

    func dismiss() {
        if let sheet = dialogSheet { sheet.sheetParent?.endSheet(sheet, returnCode: .cancel) }
    }

    private func present(_ alert: NSAlert, for view: WKWebView, host: String,
                         completion: @escaping (Bool) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        recentDialogs.removeAll { now - $0.time > 10 }
        guard canPresent(view),
              !view.isHiddenOrHasHiddenAncestor, let window = view.window, window.isKeyWindow,
              window.isVisible, window.attachedSheet == nil, recentDialogs.count < 12,
              recentDialogs.filter({ $0.host == host }).count < 3 else {
            onBlocked()
            completion(false)
            return
        }
        recentDialogs.append((host, now))
        dialogSheet = alert.window
        alert.beginSheetModal(for: window) { [weak self] result in
            self?.dialogSheet = nil
            completion(result == .alertFirstButtonReturn)
        }
    }

    private var recentPopups: [URL: ContinuousClock.Instant] = [:]

    func acceptPopup(_ url: URL, now: ContinuousClock.Instant = .now) -> Bool {
        recentPopups = recentPopups.filter { now - $0.value < .seconds(2) }
        guard recentPopups[url] == nil else { return false }
        if recentPopups.count >= 20, let oldest = recentPopups.min(by: { $0.value < $1.value }) {
            recentPopups.removeValue(forKey: oldest.key)
        }
        recentPopups[url] = now
        return true
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url, acceptPopup(url) else { return nil }
        return onCreatePopup(configuration)
    }

    func webViewDidClose(_ webView: WKWebView) { onClose() }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        let alert = NSAlert()
        alert.informativeText = L.format("browser.dialog.origin", frame.securityOrigin.host)
        alert.messageText = message
        alert.addButton(withTitle: L.string("browser.dialog.ok"))
        present(alert, for: webView, host: frame.securityOrigin.host) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.informativeText = L.format("browser.dialog.origin", frame.securityOrigin.host)
        alert.messageText = message
        alert.addButton(withTitle: L.string("browser.dialog.ok"))
        alert.addButton(withTitle: L.string("browser.dialog.cancel"))
        present(alert, for: webView, host: frame.securityOrigin.host, completion: completionHandler)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.informativeText = L.format("browser.dialog.origin", frame.securityOrigin.host)
        alert.messageText = prompt
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.stringValue = defaultText ?? ""
        alert.accessoryView = input
        alert.addButton(withTitle: L.string("browser.dialog.ok"))
        alert.addButton(withTitle: L.string("browser.dialog.cancel"))
        present(alert, for: webView, host: frame.securityOrigin.host) { accepted in
            completionHandler(accepted ? input.stringValue : nil)
        }
    }
}
