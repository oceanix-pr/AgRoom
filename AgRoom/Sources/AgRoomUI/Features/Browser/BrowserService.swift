import Foundation
import WebKit
import AppKit
import SwiftUI
import AgRoomCore

/// 浏览器服务：UI（BrowserView）与调度 Agent（BrowserTools）共用的标签注册表。
/// **按空间隔离**：每个空间拥有独立的标签池、WKWebsiteDataStore（Cookie/localStorage）
/// 与活动广播，切换空间不会看到他方标签，也不共用登录态。
/// - 持久化 WKWebsiteDataStore：用户手动登录 OA 后 Cookie 跨启动保留（各空间各自保留）
/// - Agent 工具通过 JS 桥操作同一批标签，页面变化用户肉眼可见
@MainActor
final class BrowserService: ObservableObject, BrowserPageInteractor {

    /// 按空间隔离的服务实例：标签池与登录态都不跨空间，实例在进程内常驻复用
    private static var services: [AppSpace: BrowserService] = [:]

    private static weak var foregroundStore: SpaceStore?
    static func isForeground(_ space: AppSpace) -> Bool { foregroundStore?.current == space }

    private static var idleCheck: Task<Void, Never>?
    private static var pressure: DispatchSourceMemoryPressure?

    static func observeSpace(_ store: SpaceStore) {
        foregroundStore = store
        idleCheck?.cancel()
        idleCheck = Task { [weak store] in
            while store != nil, !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(InteractionLimits.idleSeconds)) } catch { return }
                await sleepInactiveTabs()
            }
        }
        if pressure == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated {
                    let critical = pressure?.data.contains(.critical) == true
                    Task { await sleepInactiveTabs(critical: critical) }
                }
            }
            source.resume()
            pressure = source
        }
        if let current = services[store.current], let selected = current.sleepingSelection {
            current.sleepingSelection = nil
            _ = current.wake(selected)
        }
        for (space, service) in services where space != store.current {
            service.tabs.forEach { $0.dismissDialog() }
        }
    }

    static func sleepInactiveTabs(critical: Bool = false) async {
        for (space, service) in Array(services) where critical || !isForeground(space) {
            await service.sleepEligibleTabs(idleBefore: Date().addingTimeInterval(-InteractionLimits.idleSeconds),
                                            allowForeground: critical)
        }
    }

    static func refreshControls(for run: InteractionRun) {
        guard let service = services[run.owner.space] else { return }
        for tab in service.tabs where tab.agentRun === run { tab.objectWillChange.send() }
    }

    static func forSpace(_ space: AppSpace) -> BrowserService {
        if let existing = services[space] { return existing }
        let service = BrowserService(space: space)
        services[space] = service
        return service
    }

    /// 服务归属空间
    let space: AppSpace

    /// 标签页列表（UI 渲染与工具枚举共用，仅本空间）
    @Published public private(set) var tabs: [BrowserTabModel] = []
    @Published var followsAgent = false
    @Published var activeTabId: UUID? {
        didSet {
            guard oldValue != activeTabId else { return }
            if let oldValue { lookupTab(id: oldValue)?.dismissDialog() }
            activeTab?.markActive()
        }
    }
    /// 最近一次 Agent 工具操作的标签（聊天页浏览器面板据此自动弹出并跟随）。
    /// 按空间独立广播：另一空间的聊天模型不会因此弹出浏览器面板
    @Published public var agentActiveTabId: UUID?

    /// 持久化数据存储（命名隔离于 Safari；Cookie/localStorage 跨启动保留）。
    /// 每个空间一份，避免个人与工作登录态互相可见
    private let persistentStore: WKWebsiteDataStore

    /// 标签软上限：新建标签超过该数量时回收最久未活动的标签。
    /// 已加载页面由用户明确关闭；此软预算不会为了限制数量丢弃表单
    static let maxRetainedTabs = InteractionLimits.tabLimit

    let adapter: any BrowserPageAdapter
    init(space: AppSpace, dataStore: WKWebsiteDataStore? = nil, adapter: any BrowserPageAdapter = BrowserWebKitAdapter()) {
        self.adapter = adapter
        self.space = space
        persistentStore = dataStore ?? WKWebsiteDataStore(forIdentifier: Self.dataStoreIdentifier(for: space))
    }

    /// 空间专属持久化存储标识（固定 UUID：跨启动沿用同一登录态，两空间互不相同）
    private static func dataStoreIdentifier(for space: AppSpace) -> UUID {
        switch space {
        case .work:
            return UUID(uuidString: "7E8A2F3C-9B1D-4A5E-8C6F-2D7E4A9B1C05") ?? UUID()
        case .personal:
            return UUID(uuidString: "3B1C6D8E-4F2A-4C7B-9E1D-5A8F3C2B7D64") ?? UUID()
        }
    }

    // MARK: - Tab Registry

    var activeTab: BrowserTabModel? {
        tabs.first(where: { $0.id == activeTabId })
    }

    func addTab(activate: Bool = true) -> BrowserTabModel {
        addTab(with: persistentStore, activate: activate)
    }

    /// 指定 dataStore 建标签（弹窗桥接复用来源页的会话）
    func addTab(with dataStore: WKWebsiteDataStore, configuration: WKWebViewConfiguration? = nil, activate: Bool = true) -> BrowserTabModel {
        let previouslyActive = activeTabId
        let tab = makeTab(dataStore: dataStore, configuration: configuration)
        tabs.append(tab)
        if activate { activeTabId = tab.id }
        enforceTabBudget(keeping: tab.id, previouslyActive: previouslyActive)
        return tab
    }

    private func makeTab(dataStore: WKWebsiteDataStore, configuration: WKWebViewConfiguration? = nil,
                         id: UUID = UUID()) -> BrowserTabModel {
        let tab = BrowserTabModel(dataStore: dataStore, space: space, adapter: adapter, configuration: configuration, id: id)
        tab.installUIDelegate(TabUIDelegate(canPresent: { [weak self] view in
            guard let self else { return false }
            return Self.isForeground(space) && activeTab?.webView === view
        }, onBlocked: { [weak tab] in
            tab?.blockedDialog = true
        }, onCreatePopup: { [weak self, weak tab] config in
            guard let self, let tab, !tab.closed, lookupTab(id: tab.id) === tab else { return nil }
            let owner = tab.agentRun
            let popup = addTab(with: tab.webView.configuration.websiteDataStore, configuration: config,
                               activate: owner == nil || followsAgent)
            popup.assignAgent(owner)
            return popup.webView
        }, onClose: { [weak self, weak tab] in
            if let tab { self?.closeTab(tab) }
        }))
        return tab
    }

    /// 先关闭空白标签，再按活动时间检查能安全休眠的页面。
    private func enforceTabBudget(keeping newTabId: UUID, previouslyActive: UUID?) {
        guard tabs.count > Self.maxRetainedTabs else { return }
        let candidates = tabs
            .filter { tab in
                tab.id != newTabId
                    && tab.id != activeTabId
                    && tab.id != agentActiveTabId
                    && tab.id != previouslyActive
                    && tab.agentRun == nil && !tab.navigationPending && tab.pageError == nil
                    && tab.operationCount == 0
                    && !tab.isLoading && !tab.webView.isLoading
                    && tab.webView.url == nil
            }
            .sorted { $0.lastActiveAt < $1.lastActiveAt }
        for tab in candidates {
            guard tabs.count > Self.maxRetainedTabs else { break }
            closeTab(tab)
        }
        if tabs.count > Self.maxRetainedTabs {
            Task { await sleepEligibleTabs(keeping: [newTabId, previouslyActive].compactMap { $0 }) }
        }
    }

    static let maxSleepingTabs = 30
    private var isScanning = false
    private var pendingCriticalScan = false
    private var pendingBudgetProtection: [UUID]?

    func sleepEligibleTabs(keeping protected: [UUID] = [], idleBefore: Date? = nil,
                           allowForeground: Bool = false) async {
        guard !isScanning else {
            if allowForeground { pendingCriticalScan = true }
            if idleBefore == nil { pendingBudgetProtection = protected }
            return
        }
        isScanning = true
        defer { isScanning = false }
        await scanTabs(keeping: protected, idleBefore: idleBefore, allowForeground: allowForeground)
        // Coalesce requests arriving while WebKit is evaluating a candidate.
        while pendingCriticalScan || pendingBudgetProtection != nil {
            if pendingCriticalScan {
                pendingCriticalScan = false
                await scanTabs(keeping: [], idleBefore: Date().addingTimeInterval(-InteractionLimits.idleSeconds),
                               allowForeground: true)
            } else if let latest = pendingBudgetProtection {
                pendingBudgetProtection = nil
                await scanTabs(keeping: latest, idleBefore: nil, allowForeground: false)
            }
        }
    }

    private func scanTabs(keeping protected: [UUID], idleBefore: Date?, allowForeground: Bool) async {
        func eligible(_ tab: BrowserTabModel) -> Bool {
            guard !Task.isCancelled, !protected.contains(tab.id), tab.id != agentActiveTabId,
                  pendingBudgetProtection?.contains(tab.id) != true else { return false }
            if let idleBefore {
                return (allowForeground || !Self.isForeground(space)) && tab.lastActiveAt < idleBefore
            }
            return tabs.count > Self.maxRetainedTabs
        }
        // Do not retain the entire set of WebViews through every suspension.
        for id in tabs.sorted(by: { $0.lastActiveAt < $1.lastActiveAt }).map(\.id) {
            guard let tab = lookupTab(id: id), eligible(tab),
                  let request = sleepRequest(for: tab, inactive: idleBefore != nil) else { continue }
            let activity = tab.lastActiveAt
            let safe: Bool
            do {
                tab.operationCount += 1
                defer { tab.operationCount -= 1 }
                safe = try await InteractionDeadline.run(InteractionLimits.step) { @MainActor [weak self, weak tab] in
                    guard let self, let tab else { return false }
                    return try await self.evaluateString(tab, script: BrowserDOMScripts.sleepSafetyCheck) == "true"
                }
            } catch { continue } // Unknown editor state must keep the page resident.
            guard safe, eligible(tab), activity == tab.lastActiveAt, lookupTab(id: id) === tab else { continue }
            sleep(request)
        }
    }

    struct SleepRequest: Identifiable {
        let id: UUID
        let version: UUID
        let url: URL
        var inactive = false
    }

    struct SleepingTab: Identifiable {
        let id: UUID
        let title: String
        let url: URL
        fileprivate let dataStore: WKWebsiteDataStore
    }
    @Published private(set) var sleepingTabs: [SleepingTab] = []

    private var sleepingSelection: UUID?

    func sleepRequest(for tab: BrowserTabModel, inactive: Bool = false) -> SleepRequest? {
        guard tab.space == space, tab.id != activeTabId || (inactive && Self.foregroundStore != nil && !Self.isForeground(space)), lookupTab(id: tab.id) === tab,
              !tab.closed, tab.agentRun == nil, !tab.webView.isLoading, tab.operationCount == 0, tab.activeFillPlan == nil, !tab.isLoading, !tab.navigationPending,
              tab.navigationFailure == nil, tab.canReloadFromAddress, let url = tab.webView.url,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              !BrowserSecurityPatterns.hasCredentials(url), !BrowserNavigationPolicy.requiresActionApproval(url) else { return nil }
        return SleepRequest(id: tab.id, version: tab.documentVersion, url: url, inactive: inactive)
    }

    func sleep(_ request: SleepRequest) {
        guard !sleepingTabs.contains(where: { $0.id == request.id }),
              let tab = lookupTab(id: request.id), let current = sleepRequest(for: tab, inactive: request.inactive),
              current.version == request.version, current.url == request.url else { return }
        if activeTabId == tab.id, sleepingSelection == nil { sleepingSelection = tab.id }
        sleepingTabs.append(SleepingTab(id: tab.id, title: tab.title, url: current.url,
                                        dataStore: tab.webView.configuration.websiteDataStore))
        if sleepingTabs.count > Self.maxSleepingTabs,
           let oldest = sleepingTabs.firstIndex(where: { $0.id != sleepingSelection }) {
            sleepingTabs.remove(at: oldest)
        }
        closeTab(tab)
    }

    @discardableResult
    func wake(_ id: UUID) -> BrowserTabModel? {
        guard let index = sleepingTabs.firstIndex(where: { $0.id == id }) else { return nil }
        if sleepingSelection == id { sleepingSelection = nil }
        let saved = sleepingTabs.remove(at: index)
        let tab = makeTab(dataStore: saved.dataStore, id: id)
        let previous = activeTabId
        tab.title = saved.title
        tabs.append(tab)
        activeTabId = id
        enforceTabBudget(keeping: id, previouslyActive: previous)
        tab.navigate(to: saved.url)
        return tab
    }

    func closeSleepingTab(_ id: UUID) {
        if sleepingSelection == id { sleepingSelection = nil }
        sleepingTabs.removeAll { $0.id == id }
    }

    func closeTab(_ tab: BrowserTabModel) {
        guard lookupTab(id: tab.id) === tab else { return }
        if agentActiveTabId == tab.id { agentActiveTabId = nil }
        tab.close()
        tabs.removeAll { $0.id == tab.id }
        if activeTabId == tab.id {
            activeTabId = tabs.last?.id
        }
    }

    func lookupTab(id: UUID) -> BrowserTabModel? {
        tabs.first(where: { $0.id == id })
    }

    // MARK: - Agent Operations（主线程桥接入口）

    /// Agent 工具操作入口统一标记：浏览器窗体跟随调用变化——
    /// 激活该标签（独立浏览器页同步切换）并广播 agentActiveTabId（聊天页面板自动弹出跟随）
    func markAgentActivity(tabId: UUID) {
        guard !Task.isCancelled else { return }
        if let run = ForegroundInteractions.current?.run, !run.active || run.owner.space != space || !Self.isForeground(space) { return }
        if followsAgent, lookupTab(id: tabId)?.agentRun === ForegroundInteractions.current?.run {
            activeTabId = tabId
            agentActiveTabId = tabId
        }
        lookupTab(id: tabId)?.markActive()
    }

    static func samePage(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.absoluteURL == rhs.absoluteURL
    }

    func reusableTab(for url: URL, owner: InteractionRun?) -> BrowserTabModel? {
        tabs.first { tab in
            guard tab.agentRun === owner, !tab.closed, let current = tab.webView.url else { return false }
            return Self.samePage(current, url)
        }
    }

    /// 打开（或复用）标签页并导航：返回标签 id。
    /// 同一轮中只复用智体自己打开的完整同址标签。
    /// - Parameter legacy: IE11 兼容模式（老系统 UA 伪装），域名记忆持久化
    func open(url: URL, legacy: Bool = false) async throws -> UUID {
        try Task.checkCancellation()
        if let run = ForegroundInteractions.current?.run {
            try run.check()
            guard run.owner.space == space, Self.isForeground(space) else { throw InteractionError.expired }
        }
        // A matching URL alone must never transfer ownership of a user's live form.
        let owner = ForegroundInteractions.current?.run
        if let existing = reusableTab(for: url, owner: owner) {
            existing.operationCount += 1
            defer { existing.operationCount -= 1 }
            if legacy && !existing.isLegacyMode {
                existing.setLegacyMode(true)
                try await waitUntilLoaded(existing, timeout: InteractionLimits.stepSeconds)
            }
            markAgentActivity(tabId: existing.id)
            try await waitUntilLoaded(existing, timeout: InteractionLimits.settleSeconds)
            return existing.id
        }
        let tab = addTab(activate: followsAgent)
        tab.assignAgent(owner)
        tab.operationCount += 1
        defer { tab.operationCount -= 1 }
        if legacy, let host = url.host {
            // 先记忆域名再切换 UA，加载前生效（避免加载后重载闪烁）
            BrowserLegacyModeStore.set(true, host: host, space: space)
            tab.setLegacyMode(true)
        }
        markAgentActivity(tabId: tab.id)
        try ForegroundInteractions.current?.run.check()
        tab.restrictAgentNavigation(to: url)
        tab.navigate(to: url)
        try await waitUntilLoaded(tab, timeout: InteractionLimits.navigationSeconds)
        return tab.id
    }

    /// 用户交互式打开地址（聊天面板/轨迹入口）：完整 URL 相同 标签复用激活，
    /// 否则新建并导航。与 Agent 工具的 open() 共用复用逻辑，但不标记 agent 活动
    func openURLInteractive(_ rawInput: String) {
        guard let url = BrowserURLNormalizer.normalize(rawInput) else { return }
        if let existing = tabs.first(where: { tab in
            guard let current = tab.webView.url else { return false }
            return Self.samePage(current, url)
        }) {
            existing.takeOver()
            activeTabId = existing.id
            existing.markActive()
            // Activating the same page must preserve unsaved form values.
        } else {
            let tab = addTab()
            tab.navigate(to: url)
        }
    }


    /// 标签当前 host（授权检查用）
    func currentHost(tabId: UUID) -> String? {
        lookupTab(id: tabId)?.webView.url?.host
    }

    // MARK: - Helpers

    public enum BrowserToolError: LocalizedError {
        case tabNotFound
        case scriptError(String)

        public var errorDescription: String? {
            switch self {
            case .tabNotFound: return "Browser tab not found. Call browser_open first."
            case .scriptError(let reason): return reason
            }
        }
    }
}
