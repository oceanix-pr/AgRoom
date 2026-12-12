import SwiftUI
import AppKit
import AgRoomCore

// MARK: - Space Theme

/// 空间视觉标识（UI 层）：不同强调色防止"忘了在哪个空间"
extension AppSpace {
    public var tint: Color {
        switch self {
        case .personal: return .purple
        case .work: return .blue
        }
    }
}

// MARK: - Nav Item

/// 导航项；未实现的页面在侧栏标注「即将推出」，不做假交互
///
/// 对外公开：App 层（菜单栏）通过 `AppNavigation` 以页名寻址主窗口页面。
public enum HubNavItem: String, CaseIterable, Identifiable {
    case chat
    case mail
    case notes
    case apps
    case agents
    case team
    case scheduled
    case tools
    case files
    case knowledge
    case memory
    case database
    case usage
    case settings
    case help

    public var id: String { rawValue }

    var labelKey: String {
        switch self {
        case .tools: return "nav.skills"
        default: return "nav.\(rawValue)"
        }
    }

    var iconName: String {
        switch self {
        case .chat: return "bubble.left.and.bubble.right"
        case .notes: return "note.text"
        case .mail: return "envelope"
        case .apps: return "square.grid.3x3"
        case .agents: return "person.2"
        case .team: return "person.3"
        case .scheduled: return "calendar.badge.clock"
        case .files: return "folder"
        case .knowledge: return "books.vertical"
        case .memory: return "brain.head.profile"
        case .tools: return "wand.and.stars"
        case .database: return "cylinder.split.1x2"
        case .usage: return "chart.bar"
        case .settings: return "gearshape"
        case .help: return "questionmark.circle"
        }
    }

    /// 帮助页功能导览图标底色；主侧栏使用单色线条图标。
    var iconTint: Color {
        switch self {
        case .chat: return .blue
        case .notes: return .yellow
        case .mail: return .cyan
        case .apps: return .purple
        case .agents: return .purple
        case .team: return .indigo
        case .scheduled: return .orange
        case .files: return .accentColor
        case .knowledge: return .orange
        case .memory: return .pink
        case .tools: return .indigo
        case .database: return .teal
        case .usage: return .green
        case .settings: return .gray
        case .help: return .teal
        }
    }

    /// 尚未实现的页面（诚实标注，不做假交互）。当前全部导航项均已实现。
    var isComingSoon: Bool {
        false
    }

    /// 团队协作页从对话协作面板与任务中心进入；帮助、用量与设置固定在左侧栏底部。
    var isVisibleInSidebar: Bool {
        switch self {
        case .team:
            return false
        default:
            return true
        }
    }
}

/// Chinese section names and navigation labels remain two characters per row.
enum HubNavSection: String, CaseIterable {
    case common, resources, abilities, system
    var labelKey: String { "nav.group." + rawValue }
    var items: [HubNavItem] {
        switch self {
        case .common: [.chat, .mail, .notes, .apps]
        case .resources: [.files, .knowledge, .memory, .database]
        case .abilities: [.agents, .tools, .scheduled]
        case .system: [.help, .usage, .settings]
        }
    }
}

// MARK: - Navigation Appearance

/// 使用系统语义色，跟随外观、强调色与辅助功能设置。
enum NavigationAppearance {
    static let sidebarBackground = Color(nsColor: .windowBackgroundColor)
    static let supportingText = Color(nsColor: .labelColor).opacity(0.72)
}

// MARK: - Global Search Environment

/// 工具栏全局搜索词：RootView 工具栏搜索框产生，各功能页按自己的语义消费过滤
private struct GlobalSearchKey: EnvironmentKey {
    static let defaultValue: String = ""
}

extension EnvironmentValues {
    var globalSearchText: String {
        get { self[GlobalSearchKey.self] }
        set { self[GlobalSearchKey.self] = newValue }
    }
}

/// 清除工具栏全局搜索词的动作：功能页（如对话页「新建对话」）在需要让新建项可见时调用
private struct ClearGlobalSearchKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

private struct SetGlobalSearchKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (String) -> Void = { _ in }
}

extension EnvironmentValues {
    var setGlobalSearch: @MainActor @Sendable (String) -> Void {
        get { self[SetGlobalSearchKey.self] }
        set { self[SetGlobalSearchKey.self] = newValue }
    }
    var clearGlobalSearch: @MainActor @Sendable () -> Void {
        get { self[ClearGlobalSearchKey.self] }
        set { self[ClearGlobalSearchKey.self] = newValue }
    }
}

/// Switching between searchable and non-searchable pages replaces the inner view.
/// Keep the foreground lease on the stable parent so the outgoing page cannot revoke the new one.
struct WorkspacePageModifier: ViewModifier {
    @Binding var text: String
    let selection: HubNavItem
    let scope: SpaceScope
    let chatModelCache: ChatViewModelCache

    func body(content: Content) -> some View {
        pageContent(content)
            .onAppear { chatModelCache.showChat(in: scope, selected: selection == .chat) }
            .onChange(of: selection) { _, page in
                chatModelCache.showChat(in: scope, selected: page == .chat)
            }
            .onChange(of: scope.space) { _, _ in
                chatModelCache.showChat(in: scope, selected: selection == .chat)
            }
            .onDisappear { chatModelCache.dismissChat() }
    }

    @ViewBuilder
    private func pageContent(_ content: Content) -> some View {
        if let searchPlaceholderKey {
            content.searchable(text: $text, placement: .toolbar, prompt: Text(L.string(searchPlaceholderKey)))
        } else {
            content
        }
    }

    /// 当前页面搜索框的 placeholder 本地化键；nil 表示该页无搜索（不显示搜索框）
    /// 选中项就是当前内容页，避免侧栏高亮与实际页面分离。
    private var searchPlaceholderKey: String? {
        switch selection {
        case .chat: return "search.sessions"
        case .notes: return "notes.search"
        case .mail: return "search.mail"
        case .apps: return "apps.search"
        case .agents: return "search.agents"
        case .team: return "team.search"
        case .files: return "search.files"
        case .knowledge: return "knowledge.search"
        case .memory: return "search.memories"
        case .tools: return "search.skills"
        case .database: return "search.databases"
        default: return nil
        }
    }
}

// MARK: - Chat View Model Cache

/// 对话视图模型缓存：按空间持有 ChatViewModel，切换功能页签时对话状态不丢失。
/// （引用类型容器：body 内懒创建不触碰 @State 存储本身，避免渲染期状态突变）
@MainActor
final class ChatViewModelCache {
    private var models: [AppSpace: ChatViewModel] = [:]

    func suspend(_ space: AppSpace) { models[space]?.suspendInactiveSpaceMemory() }

    /// This route belongs to the owning window. Nested hosting views may be
    /// replaced during a split-view layout while the same conversation stays visible.
    func showChat(in scope: SpaceScope, selected: Bool) {
        for (space, model) in models where space != scope.space || !selected {
            model.setChatPresented(false)
        }
        if selected { model(scope: scope).setChatPresented(true) }
    }

    func dismissChat() {
        for model in models.values { model.setChatPresented(false) }
    }

    func model(scope: SpaceScope) -> ChatViewModel {
        let space = scope.space
        if let cached = models[space] { return cached }
        // 显式传入空间：模型归属不受创建时刻 current 变化影响
        let model = ChatViewModel(spaceScope: scope)
        models[space] = model
        return model
    }
}

@MainActor
private final class NotesModelCache {
    func restore(space: AppSpace) {
        guard let model = models[space] else { return }
        model.invalidateRestoredSettings()
        Task { await model.loadTranscriptionSettings() }
    }
    func deactivate(except space: AppSpace) { for (key, model) in models where key != space { model.deactivateSpaceResources() } }
    private var models: [AppSpace: NotesModel] = [:]
    func model(scope: SpaceScope) -> NotesModel {
        let space = scope.space
        if let model = models[space] { return model }
        let model = NotesLifecycle.retained(space: space,spaceScope: scope) ?? NotesModel(spaceScope: scope)
        models[space] = model
        return model
    }
}

// MARK: - Mail View Model Cache

/// 邮箱视图模型缓存：按空间持有 MailViewModel，切换功能页签时邮箱状态不丢失。
@MainActor
private final class MailViewModelCache {
    private var models: [AppSpace: MailViewModel] = [:]

    func model(scope: SpaceScope) -> MailViewModel {
        let space = scope.space
        if let cached = models[space] { return cached }
        let model = MailViewModel(spaceScope: scope)
        models[space] = model
        return model
    }

    /// 空间切走后取消其余空间模型的在途任务：仅重建视图不能证明旧异步任务已结束，
    /// 这些任务的迟到回调必须被作废（模型本身保留，切回时状态仍在）。
    func cancelPendingWork(except space: AppSpace) {
        for (key, model) in models where key != space {
            model.cancelPendingWork()
        }
    }
}

// MARK: - Root View

/// 应用主外壳：完整侧栏 / 图标窄栏与功能区。
public struct RootView: View {
    let hub: Hub
    @State private var selection: HubNavItem = .chat
    @State private var sourceRoute: ProductRoute?
    @State private var mailReferenceError: String?
    @State private var mailReferenceGeneration = UUID()
    @State private var spaceSearchPresentation: SpaceSearchPresentation?
    @State private var searchArtifactPresentation: SearchArtifactPresentation?
    @State private var searchTaskPresentation: SearchTaskPresentation?
    @State private var pendingSearchRoute: ProductRoute?
    @State private var pendingSearchCommand: (AppSpace, SpaceSearchAction)?
    @State private var languageManager = LanguageManager.shared
    @State private var interfaceTypography = InterfaceTypographyPreferences.shared
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// 首次启动引导标志（P5）
    @AppStorage("agroom.onboarding_completed") private var onboardingCompleted = false
    @State private var showingFirstTask = false
    @State private var preparingFirstTaskMail = false
    @State private var firstTaskGuidanceHidden: Bool?
    @State private var firstTaskGuidanceSpace: AppSpace?
    @State private var firstTaskGuidanceLoadID = UUID()
    @State private var firstTaskGuidanceError: String?
    /// 只保存全局布局偏好，不携带空间数据；重开窗口或切换语言后沿用上次状态。
    @AppStorage(SidebarVisibilityPreference.collapsedKey) private var sidebarCollapsed = false
    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        SidebarVisibilityPreference.binding($sidebarCollapsed)
    }
    /// 工具栏全局搜索词（各页面按自己的语义过滤）
    @State private var searchText = ""
    /// 团队写审批仍在原任务板处理；侧栏对话入口提示数量。
    @State private var pendingTeamApprovals = 0
    /// 对话视图模型缓存（按空间隔离）：切页签再回来时正在运行的对话不丢失
    @State private var chatModelCache = ChatViewModelCache()
    /// 邮箱视图模型缓存（按空间隔离）：切页签再回来时邮箱状态不丢失
    @State private var notesModelCache = NotesModelCache()
    @State private var mailModelCache = MailViewModelCache()
    /// 主侧栏初始宽度：中文短标签使用紧凑列宽，其他语言为较长标签保留空间。
    /// 拖拽宽度只保留在当前窗口；布局回调不写观察态或持久化偏好。
    private var sidebarWidths: (minimum: CGFloat, ideal: CGFloat, maximum: CGFloat) {
        languageManager.usesCompactLabels
            ? (140, 160, 220)
            : (190, 220, 280)
    }

    public init(hub: Hub) {
        self.hub = hub
    }

    @AppStorage(KnowledgeEmbeddingSettings.enabledKey) private var embeddingEnabled = true
    @AppStorage(KnowledgeEmbeddingSettings.modelPathKey) private var embeddingModelPath = KnowledgeEmbeddingSettings.defaultModelURL.path

    public var body: some View {
        Group {
            if let issue = hub.spaceStore.databaseIssue {
                DatabaseUnavailableOverlay(issue: issue, hub: hub)
                    .safeAreaInset(edge: .top) { SpaceSwitcher(spaceStore: hub.spaceStore).frame(width: 220) }
            } else if hub.spaceStore.currentQueue != nil {
                mountedWorkspace
            } else {
                ProgressView(L.string("db.mounting")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 980, minHeight: 640)
        .dynamicTypeSize(interfaceTypography.isLarge ? .xxLarge : .large)
        .task(id: hub.spaceStore.current) {
            let space = hub.spaceStore.current
            await hub.prepare(space)
            if !Task.isCancelled { ChatRunRegistry.shared.sweepStagingAfterMount(in: hub.scope(for: space)) }
        }
        .task { installJobCompletionNotifications() }
        .task { await runAutoBackupIfDue() }
        .onAppear { BrowserService.observeSpace(hub.spaceStore) }
        .onOpenURL { url in if url.scheme?.lowercased() == MailSourceReference.scheme { openMailReference(url) } }
        .environment(\.openURL, OpenURLAction { url in MailReferenceRoute.open(url) ? .handled : .systemAction })
        .onReceive(NotificationCenter.default.publisher(for: MailReferenceRoute.notification)) { notification in
            if let url = notification.object as? URL { openMailReference(url) }
        }
        .alert(L.string("mail.reference.title"), isPresented: Binding(get: { mailReferenceError != nil }, set: { if !$0 { mailReferenceError = nil } })) {
            Button(L.string("common.close"), role: .cancel) { mailReferenceError = nil }
        } message: { Text(mailReferenceError ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: .agroomSpaceRestored)) { notification in
            guard let name = notification.object as? String, let space = AppSpace(rawValue: name) else { return }
            notesModelCache.restore(space: space)
        }
        // 空间切换：取消其余空间邮箱模型的在途任务，作废其迟到回调
        // （视图已按空间重建，但旧异步任务不会自动结束）
        .onChange(of: hub.spaceStore.current) { oldValue, newValue in
            ChatRunRegistry.shared.revokeInteractions(in: oldValue)
            MarkdownRasterizerPool.shared.trimIdle()
            BrowserService.observeSpace(hub.spaceStore)
            mailReferenceGeneration = UUID(); mailReferenceError = nil
            sourceRoute = nil
            firstTaskGuidanceError = nil
            preparingFirstTaskMail = false
            showingFirstTask = false
            pendingSearchRoute = nil; pendingSearchCommand = nil
            spaceSearchPresentation = nil; searchArtifactPresentation = nil; searchTaskPresentation = nil
            TaskCenterWindowCoordinator.shared.close()
            WorkspaceRegistry.shared.releaseAccess(for: oldValue)
            chatModelCache.suspend(oldValue)
            mailModelCache.cancelPendingWork(except: newValue)
            notesModelCache.deactivate(except: newValue)
            NativeAppLifecycle.synchronize(space: newValue)
        }
    }

    private var mountedWorkspace: some View {
        SidebarNavigationLayout(columnVisibility: columnVisibility, sidebarWidths: sidebarWidths, reduceMotion: reduceMotion) {
            sidebar
        } compactSidebar: {
            CompactSidebar(
                spaceStore: hub.spaceStore,
                selection: selection,
                pendingTeamApprovals: totalPendingChatAttentionCount,
                onSelect: selectNavigationItem
            )
        } detail: {
            detail
                // 空间切换时整体重建，确保所有状态重新绑定新空间库
                .id(hub.spaceStore.current)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 工具栏搜索词下发：各功能页按自己的语义过滤列表
                .environment(\.globalSearchText, searchText)
                // 清除搜索词的动作下发：需要「新建后可见」的功能页调用
                .environment(\.clearGlobalSearch) { searchText = "" }
                .environment(\.setGlobalSearch) { searchText = $0 }
        }
        // 标题栏属于整个窗口，背景和底线不随主侧栏宽窄改变归属。
        .toolbarBackground(Color(nsColor: .windowBackgroundColor), for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor))
                    .frame(height: 1 / displayScale)
                Rectangle()
                    .fill(hub.spaceStore.current.tint.opacity(0.42))
                    .frame(height: 1.5)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        // 工具栏后台作业指示器（有作业时出现：进行中计数/完成勾 + 列表 popover）
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    pendingSearchRoute = nil; pendingSearchCommand = nil
                    spaceSearchPresentation = .init(space: hub.spaceStore.current)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                    .help(L.string("search.space.shortcut"))
                    .accessibilityLabel(L.string("search.space.title"))
                    .disabled(isFirstTaskPresented)
            }
            ToolbarItem(placement: .primaryAction) {
                ReadingTextSizeControl()
            }
            ToolbarItem(placement: .primaryAction) {
                JobIndicatorView(model: chatModelCache.model(scope: hub.scope(for: hub.spaceStore.current)))
                    .id(hub.spaceStore.current)
            }
        }
        .task(id: hub.spaceStore.current) { await observeTeamApprovals(space: hub.spaceStore.current) }
        .task(id: "\(hub.spaceStore.current.rawValue):\(embeddingEnabled):\(embeddingModelPath)") {
            await KnowledgeIndexJobs.monitor(spaceScope: hub.scope(for: hub.spaceStore.current))
        }
        .task(id: hub.spaceStore.current.rawValue) { await KnowledgeGraphJobs.monitor(scope: hub.scope(for: hub.spaceStore.current)) }
        .task(id: hub.spaceStore.current) {
            let model = mailModelCache.model(scope: hub.scope(for: hub.spaceStore.current))
            await model.autoSync.monitor()
        }
        // App 层隐藏可见窗口标题，保留窗口身份；此处只在支持列表搜索的页面显示搜索栏。
        // 标题栏底部分隔线由整个分栏视图顶边的水平细线常驻绘制。
        .modifier(WorkspacePageModifier(text: $searchText, selection: selection,
                                        scope: hub.scope(for: hub.spaceStore.current), chatModelCache: chatModelCache))
        // 切换页面清空搜索词：不同页面的搜索语义不同，残留词会造成困惑
        .onReceive(NotificationCenter.default.publisher(for: ProductRoute.notification)) { notification in
            guard let route = notification.object as? ProductRoute else { return }
            AppNavigation.shared.markDelivered(route)
            applyRoute(route)
        }
        .onReceive(NotificationCenter.default.publisher(for: AppNavigation.CommandRequest.notification)) { notification in
            guard let request = notification.object as? AppNavigation.CommandRequest else { return }
            AppNavigation.shared.consume(request)
            guard request.space == hub.spaceStore.current, !isFirstTaskPresented else { return }
            performMenuCommand(request.command)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("agroom.product.firstTask"))) { _ in
            Task { await openFirstTaskGuidance() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mailDataChanged)) { _ in
            Task { await loadFirstTaskGuidance() }
        }
        .task(id: hub.spaceStore.current) { await loadFirstTaskGuidance() }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task { await loadFirstTaskGuidance() }
            Task { await mailModelCache.model(scope: hub.scope(for: hub.spaceStore.current)).autoSync.load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductTaskRunStore.didChange)) { _ in
            Task { await loadFirstTaskGuidance() }
        }
        // 主窗口未挂载时（窗口已关闭）菜单发起的跳转在此补发，避免路由被丢弃
        .onAppear {
            AppNavigation.shared.registerSpaceProvider { hub.spaceStore.current }
            AppNavigation.shared.deliverPendingIfNeeded(space: hub.spaceStore.current)
            AppNavigation.shared.deliverCommandIfNeeded(space: hub.spaceStore.current)
        }
        // 最小宽度兼顾多栏可读性与 13"/14" 笔记本并排分屏，窄窗时右栏自动切换浮层。
        .frame(minWidth: 980, idealWidth: 1200, minHeight: 640, idealHeight: 760)
        // 守护进程后台执行横幅：有后台任务时悬于顶部（完成后自动消失并刷新会话）
        .overlay(alignment: .top) {
            if DaemonSupervisor.shared.isRunning {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L.string("banner.daemon.running"))
                        .font(MeetTypography.caption)
                        .foregroundStyle(NavigationAppearance.supportingText)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                        : AnyShapeStyle(.thinMaterial),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
                .padding(.top, 6)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: DaemonSupervisor.shared.isRunning)
        .tint(hub.spaceStore.current.tint)
        .environment(languageManager)
        .id(languageManager.version)
        .sheet(item: $spaceSearchPresentation, onDismiss: finishSpaceSearch) { context in
            spaceSearchSheet(context)
        }
        .sheet(item: $searchArtifactPresentation) { context in searchArtifactSheet(context) }
        .onChange(of: searchTaskPresentation?.id) { _, _ in
            guard let context = searchTaskPresentation else { return }
            searchTaskPresentation = nil
            guard context.space == hub.spaceStore.current else { return }
            TaskCenterWindowCoordinator.shared.open(
                presentation: context,
                model: chatModelCache.model(scope: hub.scope(for: context.space))
            )
        }
        .sheet(isPresented: Binding(
            get: { isFirstTaskPresented },
            set: { if !$0 && !preparingFirstTaskMail { finishFirstTaskPresentation(in: hub.spaceStore.current, skipped: true) } }
        )) {
            let presentedSpace = hub.spaceStore.current
            OnboardingView(scope: hub.scope(for: hub.spaceStore.current), onFinish: { request in
                finishFirstTaskPresentation(in: presentedSpace, skipped: request == nil)
                guard let request else { return }
                let space = request.space
                guard space == hub.spaceStore.current else { return }
                let model = chatModelCache.model(scope: hub.scope(for: space))
                selection = .chat
                Task { await model.startFirstTask(request) }
            }, onConfigureMail: {
                Task { await prepareFirstTaskMail(in: presentedSpace) }
            }).id(hub.spaceStore.current)
        }
        .alert(L.string("common.error"), isPresented: Binding(
            get: { firstTaskGuidanceError != nil }, set: { if !$0 { firstTaskGuidanceError = nil } }
        )) { Button(L.string("common.ok")) { firstTaskGuidanceError = nil } }
        message: { Text(firstTaskGuidanceError ?? "") }
    }

    private var isFirstTaskPresented: Bool {
        !preparingFirstTaskMail && (showingFirstTask || (!onboardingCompleted && firstTaskGuidanceSpace == hub.spaceStore.current && firstTaskGuidanceHidden == false))
    }

    private func loadFirstTaskGuidance() async {
        let space = hub.spaceStore.current, ticket = UUID()
        firstTaskGuidanceLoadID = ticket
        do {
            guard let preferences = hub.makeProductPreferencesService(for: space) else { return }
            let state = try await preferences.firstTaskGuidance()
            let pendingMail = try await preferences.load(Bool.self, key: "first-result.preparing-mail") == true
            let mailReady = pendingMail ? try await hub.makeMailService(for: space)?.localSourceSummary() : nil
            guard !Task.isCancelled, firstTaskGuidanceLoadID == ticket, hub.spaceStore.current == space else { return }
            preparingFirstTaskMail = pendingMail
            if pendingMail, (mailReady?.syncedMessages ?? 0) > 0, (mailReady?.enabledAccounts ?? 0) > 0 {
                preparingFirstTaskMail = false
                showingFirstTask = true
                try await preferences.save(false, key: "first-result.preparing-mail")
                guard firstTaskGuidanceLoadID == ticket, hub.spaceStore.current == space else { return }
            }
            if firstTaskGuidanceSpace != space { firstTaskGuidanceSpace = space }
            if firstTaskGuidanceHidden != !state.shouldOfferNewTask { firstTaskGuidanceHidden = !state.shouldOfferNewTask }
        } catch {
            guard !Task.isCancelled, firstTaskGuidanceLoadID == ticket, hub.spaceStore.current == space else { return }
            HubLogger.shared.warning("First task guidance load failed: \(HubLogger.safeErrorSummary(error))")
            firstTaskGuidanceError = L.actionableError(error, fallbackKey: "error.database")
        }
    }

    private func finishFirstTaskPresentation(in space: AppSpace, skipped: Bool) {
        guard space == hub.spaceStore.current else { return }
        onboardingCompleted = true
        showingFirstTask = false
        preparingFirstTaskMail = false
        guard skipped else { return }
        firstTaskGuidanceLoadID = UUID()
        firstTaskGuidanceSpace = space
        firstTaskGuidanceHidden = true
        // The preference service is captured before suspension; a later space
        // switch cannot dismiss the other space's guidance.
        let preferences = hub.makeProductPreferencesService(for: space)
        Task {
            do { try await preferences?.hideFirstTaskGuidance() }
            catch {
                guard hub.spaceStore.current == space else { return }
                firstTaskGuidanceError = L.string("error.database")
            }
        }
    }

    private func prepareFirstTaskMail(in space: AppSpace) async {
        guard space == hub.spaceStore.current, let preferences = hub.makeProductPreferencesService(for: space) else { return }
        firstTaskGuidanceLoadID = UUID()
        preparingFirstTaskMail = true
        showingFirstTask = false
        selection = .mail
        do {
            try await preferences.save(true, key: "first-result.preparing-mail")
        } catch {
            guard space == hub.spaceStore.current else { return }
            preparingFirstTaskMail = false
            showingFirstTask = true
            firstTaskGuidanceError = L.string("error.database")
        }
    }

    private func openFirstTaskGuidance() async {
        let space = hub.spaceStore.current
        do {
            if let preferences = hub.makeProductPreferencesService(for: space),
               try await preferences.load(Bool.self, key: "first-result.preparing-mail") == true {
                try await preferences.save(false, key: "first-result.preparing-mail")
            }
            guard hub.spaceStore.current == space else { return }
            preparingFirstTaskMail = false
            showingFirstTask = true
        } catch { firstTaskGuidanceError = L.string("error.database") }
    }

    /// 菜单 / ⌘⌥S 与显式工具栏按钮使用同一展开状态，收起后保留图标窄栏。
    private func toggleSidebar() {
        SidebarVisibilityAction.toggle(columnVisibility)
    }

    private func selectNavigationItem(_ item: HubNavItem) {
        mailReferenceGeneration = UUID()
        sourceRoute = nil
        searchText = ""
        selection = item
    }

    /// 应用页面跳转路由：校验空间 → 解析页名 → 切页（对话页额外处理会话与草稿）
    ///
    /// 路由来源有两处：UI 层内的 `ProductRoute.open`，以及 App 层菜单经
    /// `AppNavigation` 发起的跳转；两者语义一致，统一在此落地。
    private func applyRoute(_ route: ProductRoute) {
        guard route.space == hub.spaceStore.current else { return }
        if let transfer = route.quickCapture, !transfer.claim(for: route.space) { return }
        mailReferenceGeneration = UUID()
        if route.page == "search" {
            pendingSearchRoute = nil; pendingSearchCommand = nil
            spaceSearchPresentation = .init(space: route.space, initialQuery: route.searchQuery ?? "")
            return
        }
        if route.artifactVersionID != nil {
            sourceRoute = route
            selection = .files
            return
        }
        if route.showTasks {
            searchTaskPresentation = .init(space: route.space, jobID: route.runID, initialGroup: route.initialTaskGroup)
            return
        }
        if route.page == HubNavItem.team.rawValue || route.discussionDraft != nil {
            // 统一收口到非模态任务中心「协作」分页（支持直达协作任务或圆桌讨论），不再切到无侧栏孤岛页面。
            searchTaskPresentation = .init(
                space: route.space,
                initialTab: .collaboration,
                initialTeamTaskID: route.taskID,
                openDiscussions: route.discussionDraft != nil,
                initialDiscussionSeed: route.discussionDraft
            )
            return
        }
        guard let page = HubNavItem(rawValue: route.page) else { return }
        searchText = route.searchQuery ?? ""
        sourceRoute = route
        selection = page
        if page == .chat {
            let model = chatModelCache.model(scope: hub.scope(for: route.space))
            Task {
                defer { route.quickCapture?.reject() }
                await model.load()
                guard route.space == hub.spaceStore.current, sourceRoute?.id == route.id, selection == page else { return }
                if let id = route.sessionID {
                    await model.openTaskSource(sessionID: id, messageID: route.messageID)
                }
                guard route.space == hub.spaceStore.current, sourceRoute?.id == route.id, selection == page else { return }
                if let draft = route.draft {
                    let prepared: Bool
                    if route.appendToActiveSession {
                        prepared = await model.appendToActiveOrPrepareDraft(draft, workspaceID: route.workspaceID, mode: route.draftMode) {
                            route.space == hub.spaceStore.current && sourceRoute?.id == route.id && selection == page
                        }
                    } else {
                        prepared = await model.prepareProductDraft(draft, workspaceID: route.workspaceID, mode: route.draftMode) {
                            route.space == hub.spaceStore.current && sourceRoute?.id == route.id && selection == page
                        }
                    }
                    if let transfer = route.quickCapture {
                        guard prepared, route.space == hub.spaceStore.current, sourceRoute?.id == route.id, selection == page else { return }
                        transfer.accept(by: model, files: route.attachmentURLs)
                        return
                    }
                    if prepared, !route.attachmentURLs.isEmpty, route.space == hub.spaceStore.current,
                       sourceRoute?.id == route.id, selection == page {
                        model.addAttachments(route.attachmentURLs)
                    }
                    if prepared, !route.references.isEmpty, route.space == hub.spaceStore.current,
                       sourceRoute?.id == route.id, selection == page {
                        model.addReferences(route.references)
                    }
                    if prepared, (route.suggestedWorkflow != nil || route.openArrangementEditor), route.space == hub.spaceStore.current,
                       sourceRoute?.id == route.id, selection == page, let id = model.activeSessionId {
                        model.arrangementEditor = .init(owner: id, shortcutText: nil, suggestion: route.suggestedWorkflow.map { .workflow($0) })
                    }
                    if prepared, route.space == hub.spaceStore.current, sourceRoute?.id == route.id, selection == page {
                        applyPreselectedArrangement(from: route, to: model)
                    }
                } else if !route.attachmentURLs.isEmpty || !route.references.isEmpty || route.openArrangementEditor
                            || route.preselectedAgentID != nil || route.preselectedSkillSlug != nil {
                    if !route.appendToActiveSession && (!route.attachmentURLs.isEmpty || !route.references.isEmpty) {
                        _ = await model.prepareProductDraft("", workspaceID: route.workspaceID, mode: route.draftMode) {
                            route.space == hub.spaceStore.current && sourceRoute?.id == route.id && selection == page
                        }
                    } else if model.activeSessionId == nil {
                        model.newSession()
                    }
                    if route.space == hub.spaceStore.current, sourceRoute?.id == route.id, selection == page {
                        if !route.attachmentURLs.isEmpty { model.addAttachments(route.attachmentURLs) }
                        if !route.references.isEmpty { model.addReferences(route.references) }
                        if route.openArrangementEditor, let id = model.activeSessionId {
                            model.arrangementEditor = .init(owner: id, shortcutText: nil, suggestion: route.suggestedWorkflow.map { .workflow($0) })
                        }
                        applyPreselectedArrangement(from: route, to: model)
                    }
                }
            }
        } else if page == .mail, let id = route.contentID.flatMap(UUID.init(uuidString:)) {
            let model = mailModelCache.model(scope: hub.scope(for: route.space))
            Task {
                await model.openSearchSource(id, reference: route.mailReference) {
                    route.space == hub.spaceStore.current && sourceRoute?.id == route.id && selection == page
                }
            }
        }
    }

    private func applyPreselectedArrangement(from route: ProductRoute, to model: ChatViewModel) {
        if let agentID = route.preselectedAgentID {
            let names: [UUID: String] = route.preselectedAgentName.map { [agentID: $0] } ?? [:]
            let spec = TurnExecutionSpec.agent(.init(agentID: agentID))
            guard spec.isValid else { return }
            model.setArrangement(ComposerArrangement(spec: spec, names: names, pinned: false), for: model.activeSessionId)
        } else if let slug = route.preselectedSkillSlug, TurnExecutionSpec.skill(slug).isValid {
            model.setArrangement(ComposerArrangement(spec: .skill(slug), names: [:], pinned: false), for: model.activeSessionId)
        }
    }

    private func openMailReference(_ url: URL) {
        let token = UUID(); mailReferenceGeneration = token
        let space = hub.spaceStore.current
        Task {
            do {
                let reference = try MailSourceReference(url: url)
                guard reference.space == space else { throw MailSourceReferenceError.differentSpace }
                await hub.prepare(space)
                guard token == mailReferenceGeneration, space == hub.spaceStore.current, !Task.isCancelled else { return }
                guard let mail = hub.makeMailService(for: space) else { throw MailSourceReferenceError.missing }
                let message = try await mail.resolveSourceReference(reference, in: space)
                guard token == mailReferenceGeneration, space == hub.spaceStore.current, !Task.isCancelled else { return }
                applyRoute(.init(space: space, page: "mail", contentID: message.id.uuidString, mailReference: reference))
            } catch {
                if token == mailReferenceGeneration, space == hub.spaceStore.current, !Task.isCancelled { mailReferenceError = MailErrorText.message(for: error) }
            }
        }
    }

    @ViewBuilder private func spaceSearchSheet(_ context: SpaceSearchPresentation) -> some View {
        if let service = hub.makeSpaceSearchService(for: context.space) {
            let model = chatModelCache.model(scope: hub.scope(for: context.space))
            let canAppendCurrent = model.canAppendDraftToActiveSession
            let makeReference: @MainActor (SpaceSearchPreview) -> ChatMessageReference = { value in
                ChatMessageReference(
                    kind: value.hit.kind.rawValue,
                    title: value.hit.title.isEmpty ? L.string("search.space.untitled") : value.hit.title,
                    content: value.content,
                    truncated: value.truncated,
                    sourceID: value.hit.sourceID
                )
            }
            let quoteNewAction: (@MainActor (SpaceSearchPreview) throws -> Void)? = canAppendCurrent ? { @MainActor value in
                guard context.space == hub.spaceStore.current else { throw SpaceSearchError.invalidScope }
                pendingSearchRoute = ProductRoute(space: context.space, page: "chat",
                    references: [makeReference(value)], appendToActiveSession: false)
                spaceSearchPresentation = nil
            } : nil
            SpaceSearchView(
                model: SpaceSearchModel(service: service, includeHidden: model.showHiddenSessions,
                    initialQuery: context.initialQuery,
                    isCurrent: { hub.spaceStore.current == context.space }),
                quotePrimaryTitleKey: canAppendCurrent ? "search.space.quote_current" : "search.space.quote",
                onOpen: { value in
                    guard context.space == hub.spaceStore.current else { return }
                    pendingSearchRoute = SpaceSearchRoutes.source(value); spaceSearchPresentation = nil
                },
                onQuote: { value in
                    guard context.space == hub.spaceStore.current else { throw SpaceSearchError.invalidScope }
                    pendingSearchRoute = ProductRoute(space: context.space, page: "chat",
                        references: [makeReference(value)], appendToActiveSession: canAppendCurrent)
                    spaceSearchPresentation = nil
                },
                onQuoteNew: quoteNewAction,
                onAction: { action in
                    guard context.space == hub.spaceStore.current else { return }
                    pendingSearchCommand = (context.space, action); spaceSearchPresentation = nil
                }
            )
        } else { Text(L.string("error.database")).padding() }
    }

    private func finishSpaceSearch() {
        let route = pendingSearchRoute, command = pendingSearchCommand
        pendingSearchRoute = nil; pendingSearchCommand = nil
        if let route { applyRoute(route); return }
        guard let (space, action) = command, hub.spaceStore.current == space else { return }
        switch action {
        case .firstTask: Task { await openFirstTaskGuidance() }
        case .taskCenter: searchTaskPresentation = .init(space: space)
        case .team: searchTaskPresentation = .init(space: space, initialTab: .collaboration)
        case .artifactLibrary: applyRoute(.init(space: space, page: "files", contentID: "artifacts"))
        case .newChat:
            let model = chatModelCache.model(scope: hub.scope(for: space))
            applyRoute(.init(space: space, page: "chat", draft: "", workspaceID: model.workspace(forSession: model.activeSessionId)?.id))
        default: applyRoute(.init(space: space, page: action.rawValue))
        }
    }

    private func performMenuCommand(_ command: AppMenuCommand) {
        let space = hub.spaceStore.current
        switch command {
        case .newChat: applyRoute(.init(space: space, page: "chat", draft: ""))
        case .quickCapture:
            QuickCapturePanelController.shared.toggle(hub: hub, onOpenMainWindow: {})
        case .search:
            pendingSearchRoute = nil; pendingSearchCommand = nil
            spaceSearchPresentation = .init(space: space)
        case .taskCenter: searchTaskPresentation = .init(space: space)
        case .artifactLibrary: applyRoute(.init(space: space, page: "files", contentID: "artifacts"))
        case .toggleSidebar: toggleSidebar()
        case .noteRecording, .notePaste:
            applyRoute(.init(space: space,page: "notes"))
            let model = notesModelCache.model(scope: hub.scope(for: space))
            guard !model.busy else { model.error = L.string("notes.capture.busy"); return }
            Task {
                await model.loadTranscriptionSettings()
                guard hub.spaceStore.current == space else { return }
                if command == .notePaste { model.pasteNote() }
                else if model.recording { model.toggleRecording() }
                else { await model.startMeeting(model.captureMode) }
            }
        case .noteScreenshot:
            applyRoute(.init(space: space, page: "notes"))
            let model = notesModelCache.model(scope: hub.scope(for: space))
            guard !model.busy, !model.recording else { model.error = L.string("notes.capture.busy"); return }
            Task {
                guard hub.spaceStore.current == space else { return }
                model.captureSelection(asNewNote: true)
            }
        }
    }

    @ViewBuilder private func searchArtifactSheet(_ context: SearchArtifactPresentation) -> some View {
        if let store = hub.makeArtifactStore(for: context.space) {
            let model = chatModelCache.model(scope: hub.scope(for: context.space))
            ArtifactLibraryView(store: store, includeHidden: model.showHiddenSessions,
                roots: { model.taskWorkspace(id: $0.workspaceID)?.folderURLs ?? [] }, onOpenSource: { record in
                    Task {
                        let run = try? await hub.makeTaskRunStore(for: context.space)?.run(id: record.runID)
                        guard hub.spaceStore.current == context.space else { return }
                        searchArtifactPresentation = nil
                        ProductRoute.open(space: context.space, page: "chat", sessionID: record.sessionID,
                            messageID: run?.sessionID == record.sessionID ? run?.messageID : nil)
                    }
                }, onUse: { record in Task { await model.recordProductEvent(.artifactUsed, taskID: record.runID) } },
                onContinue: { artifact, url, record in
                    Task {
                        guard await model.prepareArtifactContinuation(artifact, sessionID: record.sessionID, workspaceID: record.workspaceID,
                            snapshot: url, store: store), hub.spaceStore.current == context.space else { return }
                        searchArtifactPresentation = nil
                        ProductRoute.open(space: context.space, page: "chat", sessionID: model.activeSessionId)
                    }
                }, onSaveToKnowledge: { record, onError in
                    ArtifactLibraryHandoff.saveToKnowledge(record: record, spaceScope: hub.scope(for: context.space), store: store,
                        roots: model.taskWorkspace(id: record.workspaceID)?.folderURLs ?? [], onComplete: { id in
                        searchArtifactPresentation = nil
                        ProductRoute.post(.init(space: context.space, page: "knowledge", contentID: id.uuidString))
                    }, onError: onError)
                }, knowledgeService: {
                    hub.spaceStore.current == context.space ? hub.makeKnowledgeService(for: context.space) : nil
                }, onKnowledgeSaved: { id in
                    searchArtifactPresentation = nil
                    ProductRoute.post(.init(space: context.space, page: "knowledge", contentID: id.uuidString))
                }, noteStore: {
                    hub.spaceStore.current == context.space ? hub.makeNoteStore(for: context.space) : nil
                }, onDraftMail: { record, onError in
                    ArtifactLibraryHandoff.draftMail(record: record, spaceScope: hub.scope(for: context.space), store: store,
                        roots: model.taskWorkspace(id: record.workspaceID)?.folderURLs ?? [], onError: onError)
                }, initialVersionID: context.versionID)
        } else { Text(L.string("error.database")).padding() }
    }

    /// 自动备份（F14）：启动时到期检查 → 逐空间后台出包 → 轮换旧包。
    ///
    /// 成功时间**按空间**记录（`AutoBackupPolicy.lastRunKey(space:)`）：某个空间出包失败
    /// 时只让它自己次日重试，不会被另一个空间的成功顺带跳过。失败同时保留在作业中心
    /// 并触发「失败必达」通知。
    private func runAutoBackupIfDue() async {
        do { try await Task.sleep(for: .seconds(45)) } catch { return }
        let defaults = UserDefaults.standard
        let enabled = defaults.object(forKey: AutoBackupPolicy.enabledKey) as? Bool ?? true
        guard enabled, let destinationDir = AutoBackupPolicy.destinationDirectory() else { return }

        let due = AppSpace.allCases.filter { space in
            let last = defaults.object(forKey: AutoBackupPolicy.lastRunKey(space: space)) as? Date
            return AutoBackupPolicy.isDue(lastRun: last)
        }
        guard !due.isEmpty else { return }

        do {
            try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        } catch {
            let failure = error as NSError
            HubLogger.shared.error("Auto backup directory create failed (\(failure.domain): \(failure.code))")
            return
        }

        let stamp = Self.backupStamp()

        // 逐空间出包（空间隔离：服务现取现建，不入 Hub）
        for space in due {
            await hub.prepare(space)
            guard !Task.isCancelled else { return }
            guard let service = hub.makeBackupService(for: space) else {
                HubLogger.shared.warning("Auto backup skipped: space is unavailable")
                continue
            }
            let url = destinationDir.appendingPathComponent("AgRoom-\(space.rawValue)-\(stamp).zip")
            let job = JobCenter.shared.submitTracked(
                name: L.string("jobs.auto.name") + " · \(space.rawValue)",
                kind: "backup-auto", space: space, origin: "settings", historyStore: hub.makeJobRunStore(for: space)
            ) { ctx in
                let summary = try await service.export(to: url, progress: { ctx.reportProgress($0) })
                let text = await MainActor.run {
                    L.format(
                        "settings.backup.done.export",
                        summary.sessions,
                        summary.memories,
                        summary.skills,
                        summary.attachments,
                        summary.workspaces
                    )
                }
                ctx.reportResult(text)
                ctx.reportResultURL(url)
            }
            for await receipt in job.completion where receipt.job.state == .succeeded && receipt.historySaved {
                defaults.set(Date(), forKey: AutoBackupPolicy.lastRunKey(space: space))
                await Task.detached(priority: .utility) {
                    guard let files = try? FileManager.default.contentsOfDirectory(at: destinationDir,
                        includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
                    let archives = files.filter { $0.pathExtension == "zip" && $0.lastPathComponent.hasPrefix("AgRoom-\(space.rawValue)-") }
                    AutoBackupPolicy.prune(AutoBackupPolicy.filesToPrune(archives))
                }.value
            }
            guard !Task.isCancelled else { return }
        }
    }

    /// 备份文件名时间戳（与设置页导出同风格）
    private static func backupStamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: Date())
    }

    /// 安装后台作业完成通知钩子（应用级一次）：
    /// 失败必达；成功仅当应用非前台时投递（前台时用户看得到指示器，不打扰）
    private func installJobCompletionNotifications() {
        JobCenter.shared.onCompletion = { job in
            let shouldNotify: Bool
            switch job.state {
            case .failed:
                shouldNotify = true
            case .succeeded:
                shouldNotify = await MainActor.run { !NSApplication.shared.isActive }
            default:
                shouldNotify = false
            }
            guard shouldNotify else { return }
            let service = NotificationService()
            switch job.state {
            case .succeeded:
                _ = try? await service.send(
                    title: L.string("jobs.notify.succeeded.title"),
                    body: L.format("jobs.notify.succeeded.body", job.name),
                    category: .background
                )
            case .failed:
                _ = try? await service.send(
                    title: L.string("jobs.notify.failed.title"),
                    body: L.format("jobs.notify.failed.body", job.name, job.errorText ?? ""),
                    category: .background
                )
            default:
                break
            }
        }
    }

    // MARK: - Sidebar（macOS 系统设置风格行）

    /// 当前空间对话侧待处理角标总数：聚合本空间的团队写审批与普通对话待确认/待提问，严格不跨空间。
    private var totalPendingChatAttentionCount: Int {
        let currentSpace = hub.spaceStore.current
        let model = chatModelCache.model(scope: hub.scope(for: currentSpace))
        let chatPending = model.sessions.filter { $0.pendingConfirmation != nil || $0.pendingQuestion != nil }.count
        return pendingTeamApprovals + chatPending
    }

    private var sidebar: some View {
        SidebarNavigationList(spaceStore: hub.spaceStore, selection: selection,
            pendingTeamApprovals: totalPendingChatAttentionCount, onSelect: selectNavigationItem)
    }

    private func observeTeamApprovals(space: AppSpace) async {
        pendingTeamApprovals = 0
        for await count in await TeamApprovalCenter.shared.counts(space: space.rawValue) {
            guard !Task.isCancelled, hub.spaceStore.current == space else { return }
            pendingTeamApprovals = count
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        let spaceScope = hub.scope(for: hub.spaceStore.current)
        switch selection {
        case .chat:
            ChatView(spaceScope: spaceScope, viewModel: chatModelCache.model(scope: spaceScope))
        case .notes:
            NotesView(model: notesModelCache.model(scope: spaceScope))
                .id(hub.spaceStore.current)
        case .mail:
            MailView(spaceScope: spaceScope, viewModel: mailModelCache.model(scope: spaceScope))
        case .apps:
            AppsView(spaceScope: spaceScope, sourceID: sourceRoute?.page == "apps" ? sourceRoute?.contentID : nil).id(sourceRoute?.id)
        case .agents:
            AgentsView(spaceScope: spaceScope, sourceID: sourceRoute?.page == "agents" ? sourceRoute?.contentID.flatMap(UUID.init(uuidString:)) : nil).id(sourceRoute?.id)
        case .team:
            TeamWorkspaceView(spaceScope: spaceScope, source: sourceRoute?.page == "team" ? sourceRoute : nil)
                .id(hub.spaceStore.current)
        case .scheduled:
            ScheduledTasksView(spaceScope: spaceScope, source: sourceRoute?.page == "scheduled" ? sourceRoute : nil)
        case .files:
            let filesRoute = sourceRoute?.page == "files" || sourceRoute?.artifactVersionID != nil ? sourceRoute : nil
            FilesView(
                spaceScope: spaceScope,
                initialArtifactsTab: filesRoute?.contentID == "artifacts" || filesRoute?.artifactVersionID != nil,
                initialArtifactVersionID: filesRoute?.artifactVersionID
            ) { artifact, url, record, store in
                let space = spaceScope.space
                let chatModel = chatModelCache.model(scope: spaceScope)
                Task {
                    guard await chatModel.prepareArtifactContinuation(
                        artifact,
                        sessionID: record.sessionID,
                        workspaceID: record.workspaceID,
                        snapshot: url,
                        store: store
                    ), hub.spaceStore.current == space else { return }
                    ProductRoute.open(space: space, page: "chat", sessionID: chatModel.activeSessionId)
                }
            }
        case .knowledge:
            KnowledgeView(scope: spaceScope, source: sourceRoute?.page == "knowledge" ? sourceRoute : nil)
        case .memory:
            MemoryView(scope: spaceScope, sourceID: sourceRoute?.page == "memory" ? sourceRoute?.contentID.flatMap(UUID.init(uuidString:)) : nil).id(sourceRoute?.id)
        case .tools:
            SkillsView(spaceScope: spaceScope, sourceID: sourceRoute?.page == "tools" ? sourceRoute?.contentID : nil).id(sourceRoute?.id)
        case .database:
            DatabasesView(spaceScope: spaceScope)
        case .usage:
            UsageView(scope: spaceScope)
        case .settings:
            let tab = sourceRoute?.settingsTab
            SettingsView(spaceScope: spaceScope, notesModel: notesModelCache.model(scope: spaceScope), initialTab: tab)
                .id(tab == nil ? nil : sourceRoute?.id)
                .id(hub.spaceStore.current)
        case .help:
            HelpView()
        }
    }
}

// MARK: - Sidebar Layout

enum SidebarVisibilityPreference {
    static let collapsedKey = "agroom.sidebar.collapsed"

    static func binding(_ collapsed: Binding<Bool>) -> Binding<NavigationSplitViewVisibility> {
        Binding {
            collapsed.wrappedValue ? .detailOnly : .all
        } set: { visibility in
            // 自动布局不覆盖用户明确选择的展开 / 收起偏好。
            guard visibility == .all || visibility == .detailOnly else { return }
            collapsed.wrappedValue = visibility == .detailOnly
        }
    }
}

@MainActor
enum SidebarVisibilityAction {
    static func toggle(_ visibility: Binding<NavigationSplitViewVisibility>) {
        // 动画由布局容器统一管理，工具栏、菜单与快捷键只改变同一个目标状态。
        visibility.wrappedValue = visibility.wrappedValue == .detailOnly ? .all : .detailOnly
    }
}

/// 完整导航与图标窄栏共用同一个可变宽容器，避免原生列收起与图标栏插入各自动画。
/// detail 和两种导航均保持挂载；切换只改变宽度、透明度和交互可见性。
struct SidebarNavigationLayout<Sidebar: View, CompactSidebar: View, Detail: View>: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility
    let sidebarWidths: (minimum: CGFloat, ideal: CGFloat, maximum: CGFloat)
    let reduceMotion: Bool
    var transitionDuration: TimeInterval = 0.26
    @ViewBuilder var sidebar: Sidebar
    @ViewBuilder var compactSidebar: CompactSidebar
    @ViewBuilder var detail: Detail

    @Environment(\.displayScale) private var displayScale
    @State private var resizedSidebarWidth: CGFloat?
    @GestureState private var resizeTranslation: CGFloat = 0
    @Environment(\.layoutDirection) private var layoutDirection

    private var isCollapsed: Bool { columnVisibility == .detailOnly }
    private var expandedSidebarWidth: CGFloat {
        clampedSidebarWidth((resizedSidebarWidth ?? sidebarWidths.ideal) + resizeTranslation)
    }

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                ZStack(alignment: .topLeading) {
                    sidebar
                        .frame(width: expandedSidebarWidth)
                        .opacity(isCollapsed ? 0 : 1)
                        .allowsHitTesting(!isCollapsed)
                        .disabled(isCollapsed)
                        .accessibilityHidden(isCollapsed)
                    compactSidebar
                        .frame(width: 64)
                        .opacity(isCollapsed ? 1 : 0)
                        .allowsHitTesting(isCollapsed)
                        .disabled(!isCollapsed)
                        .accessibilityHidden(!isCollapsed)
                }
                .frame(width: isCollapsed ? 64 : expandedSidebarWidth, alignment: .leading)
                .frame(maxHeight: .infinity)
                .background(SidebarVibrancyBackground())
                .clipped()

                sidebarDivider

                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            // 必须覆盖整个横向布局，才能让详情位移与侧栏宽度使用同一进度。
            // 只对展开状态加动画；窗口缩放、分隔条拖拽和页面内部状态不触发此动画。
            .animation(reduceMotion ? nil : .easeInOut(duration: transitionDuration), value: isCollapsed)
            .toolbar { sidebarToggle }
        }
    }

    private func clampedSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, sidebarWidths.minimum), sidebarWidths.maximum)
    }

    private var sidebarDivider: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1 / displayScale)
            .overlay {
                if !isCollapsed {
                    Color.clear
                        .frame(width: 8)
                        .contentShape(Rectangle())
                        .pointerStyle(.columnResize)
                        .gesture(
                            // 分隔条本身会移动，使用固定坐标避免位移被重复抵消。
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .updating($resizeTranslation) { value, translation, _ in
                                    translation = value.translation.width * (layoutDirection == .rightToLeft ? -1 : 1)
                                }
                                .onEnded { value in
                                    resizedSidebarWidth = clampedSidebarWidth(
                                        (resizedSidebarWidth ?? sidebarWidths.ideal) + value.translation.width * (layoutDirection == .rightToLeft ? -1 : 1)
                                    )
                                }
                        )
                }
            }
            .accessibilityHidden(true)
    }

    @ToolbarContentBuilder
    private var sidebarToggle: some ToolbarContent {
        // 固定归属窗口，避免每次切换都卸载 / 重装 NSToolbarItem 并重新求解标题栏约束。
        ToolbarItem(id: "sidebar.visibility", placement: .cancellationAction) {
            Button {
                SidebarVisibilityAction.toggle($columnVisibility)
            } label: {
                Label(L.string("menu.toggle_sidebar"), systemImage: "sidebar.left")
            }
            .help(L.string("menu.toggle_sidebar"))
            .accessibilityIdentifier("toolbar.sidebar.toggle")
        }
    }
}

struct SidebarNavigationList: View {
    let spaceStore: SpaceStore
    let selection: HubNavItem
    let pendingTeamApprovals: Int
    let onSelect: (HubNavItem) -> Void

    static let scrollableSections: [HubNavSection] = [.common, .resources, .abilities]
    static let pinnedFooterItems: [HubNavItem] = [.help, .usage, .settings]

    var body: some View {
        VStack(spacing: 0) {
            SpaceSwitcher(spaceStore: spaceStore)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            // 选中态与行内容在同一层绘制，避免 List(selection:) 的双层高亮闪烁。
            List {
                ForEach(Self.scrollableSections, id: \.self) { section in
                    Section {
                        ForEach(section.items) { item in
                            SidebarNavigationButton(item: item, isSelected: selection == item,
                                badgeCount: item == .chat ? pendingTeamApprovals : 0) { onSelect(item) }
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                        }
                    } header: {
                        Text(L.string(section.labelKey))
                            .font(MeetTypography.caption.weight(.semibold))
                            .foregroundStyle(NavigationAppearance.supportingText)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider()
                .padding(.horizontal, 12)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                ForEach(Self.pinnedFooterItems) { item in
                    SidebarNavigationButton(item: item, isSelected: selection == item) { onSelect(item) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(SidebarVibrancyBackground())
        .accessibilityIdentifier("sidebar.expanded")
    }
}

struct CompactSidebar: View {
    let spaceStore: SpaceStore
    let selection: HubNavItem
    let pendingTeamApprovals: Int
    let onSelect: (HubNavItem) -> Void

    static let scrollableSections: [HubNavSection] = [.common, .resources, .abilities]
    static let pinnedFooterItems: [HubNavItem] = [.help, .usage, .settings]

    var body: some View {
        VStack(spacing: 0) {
            SpaceSwitcher(spaceStore: spaceStore, isCompact: true)
                .padding(.vertical, 10)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(Array(Self.scrollableSections.enumerated()), id: \.element) { index, section in
                            VStack(spacing: 4) {
                                ForEach(section.items) { item in
                                    SidebarNavigationButton(item: item, isSelected: selection == item,
                                        badgeCount: item == .chat ? pendingTeamApprovals : 0,
                                        isCompact: true) { onSelect(item) }
                                        .id(item)
                                }
                            }
                            if index < Self.scrollableSections.count - 1 {
                                Divider()
                                    .padding(.horizontal, 8)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.hidden)
                .onChange(of: selection, initial: true) { _, item in
                    if !Self.pinnedFooterItems.contains(item) {
                        proxy.scrollTo(item, anchor: .center)
                    }
                }
            }

            Divider()
                .padding(.horizontal, 10)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                ForEach(Self.pinnedFooterItems) { item in
                    SidebarNavigationButton(item: item, isSelected: selection == item, isCompact: true) {
                        onSelect(item)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(SidebarVibrancyBackground())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar.compact")
    }
}

// MARK: - Database Unavailable Overlay

/// 数据库不可用遮罩：展示失败原因与数据库文件路径，
/// 并提供「在访达中显示 / 打开备份文件夹 / 重试」三个恢复入口
private struct DatabaseUnavailableOverlay: View {
    let issue: SpaceStore.DatabaseIssue
    let hub: Hub
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            Rectangle()
                .fill(reduceTransparency
                    ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                    : AnyShapeStyle(.ultraThinMaterial))
                .ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Label(L.string("db.unavailable.title"), systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundColor(.orange)
                Text(L.string("db.unavailable.body"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(L.string("db.unavailable.reason")): \(issue.reason)")
                    Text("\(L.string("db.unavailable.path")): \(issue.path)")
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(L.string("db.unavailable.openFolder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: issue.path)])
                    }
                    Button(L.string("db.unavailable.openBackups")) {
                        guard let directory = AutoBackupPolicy.destinationDirectory() else { return }
                        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(directory)
                    }
                    Button(L.string("db.unavailable.retry")) {
                        Task { await hub.retryDatabases() }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(maxWidth: 460, alignment: .leading)
            .background(reduceTransparency
                ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                : AnyShapeStyle(.regularMaterial), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
            .padding(40)
        }
    }
}

// MARK: - Space Switcher

/// 完整侧栏显示图标与空间名；图标窄栏用当前空间图标切换空间。
struct SpaceSwitcher: View {
    @Bindable var spaceStore: SpaceStore
    var isCompact = false

    var body: some View {
        if isCompact {
            Button(action: {
                // 切换到另一个空间
                let nextSpace: AppSpace = (spaceStore.current == .work) ? .personal : .work
                spaceStore.switchTo(nextSpace)
            }) {
                Image(systemName: spaceStore.current.iconName)
                    .symbolRenderingMode(.palette)
                    .meetIcon(.navigation, weight: .medium)
                    .foregroundStyle(spaceStore.current.tint)
                    .frame(width: MeetIcon.railWidth, height: MeetIcon.railHeight)
                    .background(spaceStore.current.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius))
                    .contentShape(RoundedRectangle(cornerRadius: MeetIcon.railCornerRadius))
            }
            .buttonStyle(.borderless)
            .help(L.string(spaceStore.current.nameKey) + " · " + L.string("space.switch") + "\n" + L.string("space.isolation_note"))
            .accessibilityLabel(L.string("space.switch"))
            .accessibilityValue(L.string(spaceStore.current.nameKey))
            .accessibilityIdentifier("space.switch")
        } else {
            expandedSwitcher
        }
    }

    private var expandedSwitcher: some View {
        ViewThatFits(in: .horizontal) {
            spaceOptions(stacked: false)
            spaceOptions(stacked: true)
        }
        .padding(3)
        .background(Color.secondary.opacity(0.08))
        .cornerRadius(8)
        .help(L.string("space.isolation_note"))
    }

    private func spaceOptions(stacked: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(AppSpace.allCases) { space in
                let isSelected = spaceStore.current == space
                let layout = stacked
                    ? AnyLayout(VStackLayout(spacing: 3))
                    : AnyLayout(HStackLayout(spacing: MeetSpacing.xs))
                Button(action: { spaceStore.switchTo(space) }) {
                    layout {
                        Image(systemName: space.iconName)
                            .foregroundStyle(space.tint)
                        Text(L.string(space.nameKey + ".short"))
                    }
                        .font(MeetTypography.control.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(maxWidth: .infinity, minHeight: stacked ? 52 : 32)
                        .padding(.horizontal, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isSelected ? Color(nsColor: .controlBackgroundColor) : Color.clear)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isSelected ? Color(nsColor: .separatorColor) : .clear)
                        }
                        .foregroundStyle(isSelected ? Color.primary : NavigationAppearance.supportingText)
                }
                .buttonStyle(.borderless)
                .help(L.string(space.nameKey))
                .accessibilityLabel(L.string(space.nameKey))
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
    }
}

// MARK: - Nav Row

/// 简洁导航行：单色线条图标放在 28pt 对齐区域内，配合 15pt 文本。
/// 选中态自绘：高亮与文字同处一层，避免双层不同帧的闪烁。
private struct SidebarNavigationButton: View {
    let item: HubNavItem
    let isSelected: Bool
    var badgeCount: Int = 0
    var isCompact = false
    let action: () -> Void
    @FocusState private var isFocused: Bool
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            SettingsStyleRow(item: item, isSelected: isSelected, badgeCount: badgeCount,
                isCompact: isCompact, isHovered: isHovered)
        }
        .buttonStyle(SidebarRowButtonStyle())
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isFocused ? Color(nsColor: .keyboardFocusIndicatorColor) : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .help(L.string(item.labelKey))
        .accessibilityLabel(L.string(item.labelKey))
        .accessibilityValue(badgeCount > 0 ? L.format("team.approval.chat.pending_count", badgeCount) : "")
        .accessibilityIdentifier("nav." + item.rawValue)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct SidebarRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

private struct SettingsStyleRow: View {
    let item: HubNavItem
    let isSelected: Bool
    var badgeCount: Int = 0
    var isCompact = false
    var isHovered = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.iconName)
                .meetIcon(.navigation)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(isSelected ? Color.primary : NavigationAppearance.supportingText)
                .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                .overlay(alignment: .topTrailing) {
                    if badgeCount > 0 {
                        Text(badgeCount > 9 ? "9+" : "\(badgeCount)")
                            .font(MeetTypography.caption.bold().monospacedDigit())
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, 4)
                            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.red, lineWidth: 1.5))
                            .offset(x: 5, y: -3)
                    }
                }
            if !isCompact {
                Text(L.string(item.labelKey))
                    .font(MeetTypography.navigation.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: LanguageManager.shared.usesCompactLabels, vertical: false)
                    .help(L.string(item.labelKey))
                Spacer(minLength: 0)
                if item.isComingSoon {
                    Text(L.string("common.coming_soon"))
                        .font(MeetTypography.caption)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .cornerRadius(4)
                        .foregroundStyle(NavigationAppearance.supportingText)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.clear)
        )
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isHovered && !isSelected ? Color.primary.opacity(0.06) : .clear)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.65 : 0.14), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Coming Soon View

/// 诚实占位页：明确标注即将推出，不做假交互
struct ComingSoonView: View {
    let labelKey: String

    var body: some View {
        ContentUnavailableView {
            Label(L.string(labelKey), systemImage: "hammer")
        } description: {
            Text(L.string("common.coming_soon"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
