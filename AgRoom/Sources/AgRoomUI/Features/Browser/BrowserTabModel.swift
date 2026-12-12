import Foundation
import WebKit
import AppKit
import SwiftUI
import AgRoomCore

// MARK: - Browser Tab Model

enum BrowserPageError: Equatable {
    case processTerminated, navigationFailed, blocked

    @MainActor var message: String {
        switch self {
        case .processTerminated: L.string("browser.error.terminated")
        case .navigationFailed: L.string("browser.error.navigation")
        case .blocked: L.string("browser.error.blocked")
        }
    }
}

/// 单个浏览器标签：持有独立 WKWebView，通过 KVO 同步导航状态。
/// 由 BrowserService 统一管理（UI 与调度 Agent 工具共用同一批标签）
@MainActor
final class BrowserTabModel: NSObject, ObservableObject, Identifiable, WKNavigationDelegate {
    let id: UUID
    /// 归属空间：标签、登录态（WKWebsiteDataStore）与兼容模式记忆都按空间隔离
    let space: AppSpace
    let webView: WKWebView
    let adapter: any BrowserPageAdapter
    private(set) weak var agentRun: InteractionRun?
    private weak var controlContext: ForegroundInteractions?
    var controlledByAgent: Bool { agentRun?.active == true && agentRun?.isPaused == false }

    func assignAgent(_ run: InteractionRun?) {
        guard let run, run.active, run.owner.space == space, agentRun == nil, !closed else { return }
        objectWillChange.send()
        agentRun = run
        controlContext = ForegroundInteractions.current
        run.register(id) { [weak self] in
            Task { @MainActor in self?.releaseAgent() }
        }
    }

    private func releaseAgent() {
        guard let run = agentRun else { return }
        run.unregister(id)
        agentRun = nil
        controlContext = nil
        invalidateSnapshot(revokeTaskAuthorization: true)
        objectWillChange.send()
    }

    func takeOver() {
        guard let run = agentRun else { return }
        if let controlContext { controlContext.pauseControl() } else { run.pauseControl() }
        invalidateSnapshot(revokeTaskAuthorization: true)
        objectWillChange.send()
    }

    func requireAgentOwner() throws {
        guard let run = ForegroundInteractions.current?.run else { return }
        try run.checkDesktop()
        guard agentRun === run, !closed, run.owner.space == space else {
            throw ToolExecutionFailure(message: "This tab is user-controlled or belongs to another run. Do not modify it. Use browser_open for a dedicated tab and read again.")
        }
    }

    @Published var urlText = ""
    @Published var title = ""
    @Published var blockedDialog = false
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentScheme = "https"
    /// 兼容模式（IE11 UA 伪装）：老系统（鼎捷 EFGP 等）按 UA 嗅探走 IE 分支需要开启；
    /// 现代网站检测到 IE UA 会封锁/降级导致白屏，故默认关闭，按域名记忆自动恢复
    @Published var isLegacyMode = false

    /// 最近一次活动时间（页面导航或工具操作）：标签回收按此排序，优先回收最久未用的
    private(set) var lastActiveAt = Date()

    func markActive() {
        lastActiveAt = Date()
    }

    private var fitTask: Task<Void, Never>?
    private(set) var closed = false
    private weak var observationCache: BrowserInteractionSnapshotCache?
    private var navigationFence: (origin: String, submit: Bool)?
    func endSubmissionPermission() { navigationFence?.submit = false }
    func restrictAgentNavigation(to url: URL?, submit: Bool = false) {
        guard let run = ForegroundInteractions.current?.run, agentRun === run, let origin = url.flatMap(BrowserInteractionSnapshot.origin) else { return }
        navigationFence = (origin, submit)
    }
    private var observations: [NSKeyValueObservation] = []
    /// 弹窗/对话框桥接（WKUIDelegate）
    private var uiDelegate: TabUIDelegate?
    func installUIDelegate(_ delegate: TabUIDelegate) {
        uiDelegate = delegate
        webView.uiDelegate = delegate
    }

    func dismissDialog() { uiDelegate?.dismiss() }

    func close() {
        guard !closed else { return }
        releaseAgent()
        closed = true
        fitTask?.cancel()
        fitTask = nil
        dismissDialog()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        invalidateSnapshot(revokeTaskAuthorization: true)
        activeNavigation = nil
        navigationPending = false
        activeFillPlan = nil
        navigationFence = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.uiDelegate = nil
        uiDelegate = nil
        contentController.removeAllUserScripts()
        contentController.removeAllScriptMessageHandlers()
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
    }

    /// 与 webView 共享的脚本控制器（初始化后追加脚本对后续页面加载生效）
    private let contentController: WKUserContentController
    private(set) var documentVersion = UUID()
    private(set) var readSnapshotVersion: UUID?
    private(set) var lastReadVersion: UUID?
    private(set) var lastReadURL: URL?
    private(set) var taskAuthorizationGeneration = UUID()
    private var authorizationOrigin: String?
    @Published private(set) var pageError: BrowserPageError?
    private var activeNavigation: WKNavigation?
    private var lastRequestedURL: URL?
    private var lastCommittedURL: URL?
    private var requestedGET = false
    private(set) var navigationFailure: String?
    private(set) var navigationPending = false
    var operationCount = 0
    var activeFillPlan: UUID?

    func invalidateSnapshot(revokeTaskAuthorization: Bool = false) {
        if revokeTaskAuthorization { taskAuthorizationGeneration = UUID() }
        documentVersion = UUID()
        readSnapshotVersion = nil
        lastReadVersion = nil
        lastReadURL = nil
        observationCache?.remove(id)
        observationCache = nil
        BrowserInteractionSnapshotCache.shared.remove(id)
    }

    func updateAuthorizationOrigin(_ url: URL?) {
        let origin = url.flatMap(BrowserInteractionSnapshot.origin)
        if authorizationOrigin != origin {
            taskAuthorizationGeneration = UUID()
            authorizationOrigin = origin
        }
    }

    @discardableResult
    func recordRead(elements: [BrowserElementSnapshot] = [], revision: Int? = nil) -> UUID {
        updateAuthorizationOrigin(webView.url)
        let snapshot = UUID()
        let cache = BrowserInteractionSnapshotCache.shared
        if agentRun == nil || agentRun === ForegroundInteractions.current?.run {
            readSnapshotVersion = snapshot
            lastReadVersion = documentVersion
            lastReadURL = webView.url
            if ForegroundInteractions.current != nil { BrowserInteractionSnapshotCache.removeUnmanaged(id) }
            observationCache = cache
        }
        cache.record(.init(
            space: space, tabID: id, documentVersion: documentVersion, readVersion: snapshot,
            taskGeneration: taskAuthorizationGeneration, url: webView.url, title: title,
            elements: Dictionary(grouping: elements, by: \.id).compactMapValues { $0.count == 1 ? $0.first : nil }, revision: revision,
            controlRevision: ForegroundInteractions.current?.run.controlRevision ?? 0
        ))
        return snapshot
    }

    func validateSnapshot(authorizationKey: String? = nil) throws {
        if let context = ForegroundInteractions.current {
            try context.run.checkDesktop()
            guard let snapshot = context.browser.snapshot(tabID: id, space: space),
                  snapshot.documentVersion == documentVersion, snapshot.url == webView.url, !navigationPending,
                  snapshot.controlRevision == context.run.controlRevision,
                  authorizationKey == nil || authorizationKey == snapshot.pageKey else {
                throw InteractionError.staleObservation
            }
            return
        }
        if let authorizationKey, authorizationKey != "browser-page#\(id.uuidString)#\(readSnapshotVersion?.uuidString ?? "unread")" {
            throw BrowserService.BrowserToolError.scriptError("Approved page changed. Read again and request fresh approval.")
        }
        guard lastReadVersion == documentVersion, lastReadURL == webView.url, !navigationPending else {
            throw BrowserService.BrowserToolError.scriptError("Page changed. Read the page again before acting.")
        }
    }

    private(set) var canReloadFromAddress = false

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if let fence = navigationFence,
           action.targetFrame?.isMainFrame != false || action.request.httpMethod != "GET" {
            if operationCount == 0 && [.linkActivated, .formSubmitted, .backForward, .reload].contains(action.navigationType) {
                navigationFence = nil
            } else {
                guard action.request.url.flatMap(BrowserInteractionSnapshot.origin) == fence.origin,
                      action.request.httpMethod == "GET" || (action.request.httpMethod == "POST" && fence.submit) else {
                    blockNavigation("Unapproved redirect or submission blocked. Request separate approval.")
                    decisionHandler(.cancel)
                    return
                }
                navigationFence?.submit = false
            }
        }
        if action.targetFrame?.isMainFrame == true {
            requestedGET = action.request.httpMethod == "GET"
            lastRequestedURL = requestedGET ? action.request.url : nil
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame, let fence = navigationFence,
           response.response.url.flatMap(BrowserInteractionSnapshot.origin) != fence.origin {
            blockNavigation("Unapproved cross-origin response blocked. Request fresh approval.")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    private func blockNavigation(_ reason: String) {
        activeNavigation = nil
        navigationPending = false
        navigationFailure = reason
        pageError = .blocked
        invalidateSnapshot(revokeTaskAuthorization: true)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !closed else { return }
        activeNavigation = navigation
        updateAuthorizationOrigin(webView.url)
        blockedDialog = false
        navigationPending = true
        navigationFailure = nil
        pageError = nil
        invalidateSnapshot()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !closed, navigationPending, navigation === activeNavigation else { return }
        lastCommittedURL = webView.url
        canReloadFromAddress = requestedGET
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !closed, navigationPending, navigation === activeNavigation else { return }
        navigationPending = false
        activeNavigation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !closed, navigationPending, navigation === activeNavigation else { return }
        activeNavigation = nil
        navigationPending = false
        let failure = error as NSError
        if failure.domain == NSURLErrorDomain && failure.code == NSURLErrorCancelled { return }
        navigationFailure = "Navigation failed. Check the address and connection, then retry explicitly."
        pageError = .navigationFailed
        invalidateSnapshot(revokeTaskAuthorization: true)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }

    func stopLoading() {
        activeNavigation = nil
        navigationPending = false
        invalidateSnapshot()
        webView.stopLoading()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !closed else { return }
        activeNavigation = nil
        navigationPending = false
        activeFillPlan = nil
        navigationFence = nil
        dismissDialog()
        webView.stopLoading()
        navigationFailure = "Page process ended. Reload the page before continuing."
        pageError = .processTerminated
        invalidateSnapshot(revokeTaskAuthorization: true)
    }

    // Recovery is an explicit GET. Never replay a form submission or a blocked redirect.
    var recoveryURL: URL? {
        let committed = canReloadFromAddress ? lastCommittedURL : nil
        let candidate = switch pageError {
        case .blocked: committed
        case .processTerminated: committed ?? lastRequestedURL
        default: lastRequestedURL ?? committed
        }
        guard let candidate, ["http", "https"].contains(candidate.scheme?.lowercased() ?? ""),
              candidate.host != nil, candidate.user == nil, candidate.password == nil else { return nil }
        return candidate
    }

    func reloadOrRecover() {
        guard !closed, !controlledByAgent else { return }
        if pageError == nil, webView.url != nil, let navigation = webView.reload() {
            activeNavigation = navigation
            navigationPending = true
            invalidateSnapshot()
        } else if let target = recoveryURL {
            navigate(to: target)
        } else if pageError == nil, webView.url == nil {
            load(urlText)
        }
    }

    init(dataStore: WKWebsiteDataStore, space: AppSpace, adapter: any BrowserPageAdapter,
         configuration supplied: WKWebViewConfiguration? = nil, id: UUID = UUID()) {
        self.id = id
        self.adapter = adapter
        self.space = space
        let configuration = supplied ?? WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        // Popup configurations may share the opener's controller. Each tab owns its scripts.
        if supplied != nil {
            let inherited = configuration.userContentController.userScripts
            configuration.userContentController = WKUserContentController()
            inherited.forEach { configuration.userContentController.addUserScript($0) }
        }
        contentController = configuration.userContentController
        for (source, world) in [(BrowserStability.networkListener, WKContentWorld.defaultClient),
                                (BrowserStability.networkReporter, .page)] {
            if !contentController.userScripts.contains(where: { $0.source == source }) {
                contentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart,
                    forMainFrameOnly: false, in: world))
            }
        }
        if !contentController.userScripts.contains(where: { $0.source == Self.elementTaggingScript.source }) {
            contentController.addUserScript(Self.elementTaggingScript)
        }
        // Supply a logical viewport even when Follow AI is off and SwiftUI has not mounted this tab.
        webView = WKWebView(frame: CGRect(origin: .zero, size: InteractionLimits.initialBrowserViewport), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        // 默认现代 UA（不伪装）；兼容模式按域名记忆恢复（记忆按空间隔离）

        observations = [
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                // WKWebView 的 KVO 通知在主线程派发，assumeIsolated 同步桥接
                MainActor.assumeIsolated {
                    self?.title = view.title ?? ""
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.isLoading = view.isLoading
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.canGoBack = view.canGoBack
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    self?.canGoForward = view.canGoForward
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated {
                    guard let self, !self.closed, let url = view.url else { return }
                    self.markActive()
                    self.updateAuthorizationOrigin(url)
                    self.invalidateSnapshot()
                    self.urlText = url.absoluteString
                    self.currentScheme = url.scheme ?? "https"
                    if let host = url.host, host != self.lastAppliedLegacyHost {
                        self.applyLegacyPreference(host: host)
                    }
                }
            }
        ]
    }

    // MARK: - Legacy Mode（按域名记忆的 IE11 UA 伪装）

    private var lastAppliedLegacyHost: String?

    private func applyLegacyPreference(host: String?) {
        lastAppliedLegacyHost = host
        let legacy = host.map { BrowserLegacyModeStore.hosts(for: space).contains($0) } ?? false
        guard legacy != isLegacyMode else { return }
        isLegacyMode = legacy
        webView.customUserAgent = legacy ? Self.ie11UserAgent : nil
    }

    func setLegacyMode(_ enabled: Bool) {
        guard enabled != isLegacyMode else { return }
        isLegacyMode = enabled
        webView.customUserAgent = enabled ? Self.ie11UserAgent : nil
        if let host = webView.url?.host {
            BrowserLegacyModeStore.set(enabled, host: host, space: space)
            if canReloadFromAddress { webView.reload() }
        }
    }

    /// 用户手动切换兼容模式（工具栏按钮）
    func toggleLegacyMode() {
        setLegacyMode(!isLegacyMode)
    }

    /// 自适应缩放：重置页面缩放后测量内容真实宽度，按视口/内容比缩放整页。
    /// 老系统（EFGP 等）为固定像素宽表格页面，小面板下横向滚动，一键缩到可视。
    /// 通过 documentElement 的 CSS zoom 实现（页面导航后自动还原）。
    /// 独立浏览器页与聊天右侧面板的导航栏共用
    func fitToWidth() {
        fitTask?.cancel()
        let version = documentVersion
        fitTask = Task { @MainActor [weak self] in
            guard let self, !closed, !Task.isCancelled else { return }
            operationCount += 1
            defer { operationCount -= 1 }
            _ = try? await InteractionDeadline.run(InteractionLimits.step) { @MainActor [weak self] in
                guard let self, !closed, self.documentVersion == version else { throw InteractionError.changedTarget }
                let script = BrowserDOMScripts.fitToWidth
                return try await adapter.evaluate(webView, script: script, world: .defaultClient)
            }
        }
    }

    /// 加载地址（缺协议时补 https://）
    func load(_ rawInput: String) {
        navigationFence = nil
        guard let url = BrowserURLNormalizer.normalize(rawInput) else { return }
        urlText = url.absoluteString
        currentScheme = url.scheme ?? "https"
        navigate(to: url)
    }

    func navigate(to url: URL) {
        guard !closed else { return }
        if ForegroundInteractions.current == nil { navigationFence = nil }
        var destination = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var current = webView.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        destination?.fragment = nil
        current?.fragment = nil
        let fragmentNavigation = webView.url != url && current != nil && current == destination
        updateAuthorizationOrigin(url)
        invalidateSnapshot()
        navigationFailure = nil
        pageError = nil
        lastRequestedURL = url
        requestedGET = true
        urlText = url.absoluteString
        // WebKit does not deliver a full navigation completion for a same-document fragment.
        navigationPending = !fragmentNavigation
        applyLegacyPreference(host: url.host)
        activeNavigation = webView.load(URLRequest(url: url))
        if fragmentNavigation { activeNavigation = nil }
        if activeNavigation == nil && navigationPending {
            navigationPending = false
            navigationFailure = "Could not start navigation. Check the address."
            pageError = .navigationFailed
        }
    }

    /// 元素编号脚本：文档就绪时给可交互元素打 data-ah-id（全局唯一计数器）。
    /// 老系统（鼎捷 EFGP 等）表单页是 frameset/iframe 结构，故从主文档递归穿透
    /// 同源 frame 给内层元素统一编号；子 frame 晚于主文档加载，在 load 和页面可见时补扫。
    /// SPA 路由切换后 DOM 变化，MutationObserver 触发防抖重打（frame 文档同样挂观察器）
    static let elementTaggingScript: WKUserScript = {
        let source = BrowserDOMScripts.elementTagging
        return WKUserScript(
            source: source,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        )
    }()

    // MARK: - Legacy IE Compatibility

    /// IE11 UA：老系统（鼎捷 EFGP 等）按 UA 嗅探走 IE 分支，
    /// 现代内核会被降级甚至不渲染表单
    static let ie11UserAgent =
        "Mozilla/5.0 (Windows NT 10.0; WOW64; Trident/7.0; rv:11.0) like Gecko"
}
