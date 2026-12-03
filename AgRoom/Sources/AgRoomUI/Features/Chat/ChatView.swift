import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

/// 对话页：与调度 Agent 对话；危险工具调用需确认卡片放行；
/// 支持附件（📎 选择 / 拖放 / 粘贴），发送时落地并以路径引用注入消息
public struct ChatView: View {
    enum ComposerLayout {
        static let outerInset: CGFloat = 16
        static let innerInset: CGFloat = 12
        static let arrowWidth: CGFloat = 28
    }

    let spaceScope: SpaceScope
    let makeReferenceSearch: @MainActor (AppSpace) -> SpaceSearchService?
    @State var viewModel: ChatViewModel
    /// 浏览器标签池（本会话所属空间的右侧面板与独立浏览器页共用；Agent 调用时窗体自动跟随）
    @ObservedObject var browserService: BrowserService
    @State var sessionPendingDeletion: UUID?
    @State var knowledgeSource: KnowledgeSourceTarget?
    @State var chatAreaHeight: CGFloat = 700
    @State var showSummaryConfirmation = false
    @State var composerPreferences = ChatComposerPreferencesModel()
    @State private var composerPreferencesReloadID = UUID()
    @State var firstResult: FirstResultProgress?
    @State var firstTaskGuidanceHidden: Bool?
    @State var firstResultLoadID = UUID()
    @State var showingTaskBudget = false
    @State var goalEditor: GoalEditorPresentation?
    @State var showingComposerOptions = false
    @State var referenceSearch: SearchReferencePresentation?
    @State var pendingReferenceRoute: ProductRoute?
    @State var retryTarget: ChatMessage?
    /// 重命名中的会话（右键菜单触发）
    @State var renamingSession: ChatSession?
    /// 鼠标悬停的会话行（控制删除图标仅悬停/选中时显示）
    @State var hoveredSessionId: UUID?
    @State private var renameText = ""
    /// 会话内搜索：开关 + 关键词 + 当前命中序号（命中气泡黄色描边，上/下按钮循环跳转）
    @State var inSessionSearchVisible = false
    @State var inSessionSearchText = ""
    @FocusState var isInSessionSearchFocused: Bool
    @State var currentMatchIndex = 0
    /// 轨迹行悬停序号（行背景高亮）
    @State var hoveredTraceIndex: Int?
    /// 输入区免责声明开关（设置页「通用」可关；与设置页共用键）
    @AppStorage("chat.showDisclaimer") var showDisclaimer = true
    @AppStorage(ReadingTypography.preferenceKey) var readingPointSize = ReadingTypography.defaultSize
    /// 拖放文件悬停提示
    @State var isDropTargeted = false
    @FocusState var isComposerFocused: Bool
    @State var slashSelectionIndex = 0
    @State var slashSuggestionsDismissed = false
    @State var pasteEventMonitor: Any?
    /// 回到底部按钮可见性（由 `ChatScrollState` 判定，延后一拍同步到观察态）
    @State var showScrollToBottom = false
    /// 滚动跟随状态（非观察态）：跟随意图、按钮可见性、待执行请求与会话世代。
    /// 几何回调只写这里并合并请求，观察态一律延后一拍更新。
    @State var scrollState = ChatScrollState()
    @State var scrollPosition = ScrollPosition(idType: UUID.self)
    /// 三栏显示宽度：构造时快照取初值；拖动期间只改这里（`SplitDivider`），
    /// 拖动结束才写偏好。窗口缩放/切换会话的挤压不写回偏好（见 `SplitColumnWidth`）。
    @State private var sessionColumnWidth: Double
    @State private var rightPanelWidth: Double
    private static let sessionColumnWidthKey = "chat.layout.sessionColumnWidth"
    private static let rightPanelWidthKey = "chat.layout.rightPanelWidth"
    /// 工具栏搜索词：过滤会话列表（标题 + 消息内容）
    @Environment(\.globalSearchText) var searchText
    /// 清除工具栏搜索词（新建对话后调用，确保新对话可见）
    @Environment(\.clearGlobalSearch) var clearGlobalSearch
    /// 防抖后的搜索词：过滤只跟它走。
    ///
    /// 直接拿 `searchText` 过滤意味着每敲一个字符就要扫一遍全部历史正文
    /// （`filteredSessions` 会遍历所有已加载会话的每条消息），长会话列表下输入明显卡顿。
    /// 停顿 `searchDebounce` 后才提交查询，中间态不触发扫描。
    @State var committedSearchText = ""
    @State private var searchDebounceTask: Task<Void, Never>?

    /// 输入防抖间隔（毫秒级停顿即视为输入完成）
    private static let searchDebounce = Duration.milliseconds(250)
    /// 当前生效 LLM 选择（输入栏下方下拉切换，有启用提供者即显示；空 = 首个启用者）
    @AppStorage("agroom.chat.providerId") var chatProviderId: String = ""
    /// 思考力度（快速/标准/深入；标准 = 提供方默认，下一轮对话生效）
    @State var chatReasoningEffort: ReasoningEffort = .standard
    @State var modelParametersRevision = UUID()
    @State var reasoningProfileReady = false
    @State var reasoningProfile = ModelReasoningProfile(endpoint: "", model: "")
    /// 新增工作区弹窗与名称输入
    @State var showNewWorkspaceSheet = false
    @State var newWorkspaceName = ""
    /// 待移出的工作区（确认后再移除登记）
    @State var workspacePendingRemoval: ChatWorkspace?
    /// 待归档工作区的全部对话（确认后批量归档）
    @State var workspacePendingArchive: ChatWorkspace?
    /// 工作区操作错误（目录不合法 / 无读写权限等）
    @State var workspaceError: String?
    /// 脚本与权限完整页面（当前会话上下文）
    @State var showingScriptPermissions = false
    @State var workspaceForFolders: ChatWorkspace?
    @State var workspaceForProject: ChatWorkspace?
    @State var activeProject: WorkspaceProject?
    @State var projectLoadID = UUID()
    /// 设置页的新会话默认权限：本页打开期间变化时同步给“下一条新会话”的预选值
    @AppStorage(DispatcherSettings.defaultPermissionModeKey)
    private var defaultPermissionModeRaw = PermissionMode.workspaceWrite.rawValue
    /// 显示隐藏会话设置源（与设置页「显示隐藏对话」共用键）。
    /// 仅作设置读写入口，列表过滤与选择规则统一读 `ChatViewModel.showHiddenSessions` 快照
    @AppStorage("chat.showHiddenSessions") var showHiddenSessions = false
    /// 已启用的提供者列表（供 LLM 切换下拉）
    @State var enabledProviders: [LLMProviderConfig] = []
    @State var providersLoadID = UUID()
    /// 团队写审批：与任务板共享同一 TeamApprovalCenter 请求，任一处处理后同步消失。
    @State var teamApprovalRequests: [TeamApprovalRequest] = []

    /// viewModel 由 RootView 按空间持久持有：切换功能页签再回来时
    /// 对话状态（含正在流式生成中的会话）不丢失
    init(spaceScope: SpaceScope, viewModel: ChatViewModel, makeReferenceSearch: (@MainActor (AppSpace) -> SpaceSearchService?)? = nil) {
        self.spaceScope = spaceScope
        self.makeReferenceSearch = makeReferenceSearch ?? { $0 == spaceScope.space ? spaceScope.makeSpaceSearchService() : nil }
        self._searchText = Environment(\.globalSearchText)
        self._viewModel = State(initialValue: viewModel)
        // 浏览器服务按模型归属空间取：与 Agent 工具、独立浏览器页共用同一标签池
        self._browserService = ObservedObject(wrappedValue: BrowserService.forSpace(viewModel.space))
        // 初始宽度只在构造时读取一次（拖拽过程写入不影响本次布局，避免反馈环）
        self._sessionColumnWidth = State(
            initialValue: SplitColumnWidth.snapshot(
                key: Self.sessionColumnWidthKey, defaultValue: 220, range: chatSessionWidthRange
            )
        )
        self._rightPanelWidth = State(
            initialValue: SplitColumnWidth.snapshot(
                key: Self.rightPanelWidthKey, defaultValue: 320, range: chatPanelWidthRange
            )
        )
    }

    public var body: some View {
        ChatSplitLayout(sessionWidth: $sessionColumnWidth, panelWidth: $rightPanelWidth,
                        sessionWidthKey: Self.sessionColumnWidthKey, panelWidthKey: Self.rightPanelWidthKey,
                        panelMode: viewModel.rightPanelMode) {
            sessionColumn
        } conversation: {
            chatArea
        } panel: {
            rightPanel
        }
        .focusedValue(\.chatMenuActions, ChatMenuActions(
            find: { inSessionSearchVisible = true; isInSessionSearchFocused = true },
            export: activeSession.map { session in { exportSession(session) } },
            stop: viewModel.isRunningHere ? { viewModel.stop() } : nil
        ))
        .task {
            // 启动先同步「显示隐藏对话」设置，再加载摘要并确定选中项，
            // 避免短暂显示不符合隐藏规则的历史内容
            viewModel.setShowHiddenSessions(showHiddenSessions)
            await viewModel.load()
            // 已启用的提供者（LLM 切换下拉数据源）；窗口重新激活时刷新（设置改动生效）
            await loadEnabledProviders()
        }
        .task(id: composerPreferencesReloadID) { await loadComposerPreferences() }
        .task(id: reasoningProfileKey) { await loadReasoningProfile() }
        .onReceive(NotificationCenter.default.publisher(for: ModelParameterService.didChange).receive(on: RunLoop.main)) { _ in
            modelParametersRevision = UUID()
        }
        .task(id: viewModel.space.rawValue) {
            // 与任务板共享同一份团队写审批请求：本地轮询只负责展示，
            // 真正的挂起/决定由 TeamApprovalCenter 统一管理。
            while !Task.isCancelled {
                teamApprovalRequests = await TeamApprovalCenter.shared.pendingRequests(space: viewModel.space.rawValue)
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .task(id: viewModel.activeSessionId) { await loadFirstResult() }
        .task(id: viewModel.activeSessionId) { await viewModel.loadActiveGoal() }
        .onReceive(NotificationCenter.default.publisher(for: GoalStore.didChange)) { notification in
            if notification.object as? String == viewModel.space.rawValue { Task { await viewModel.loadActiveGoal() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            composerPreferencesReloadID = UUID()
            Task { await loadFirstResult() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductTaskRunStore.didChange)) { _ in
            Task { await loadFirstResult() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderConfigService.configurationDidChange).receive(on: RunLoop.main)) { _ in
            Task { await loadEnabledProviders() }
        }
        .onAppear {
            // 从设置/其他页签切回时同步隐藏显示设置：列表过滤与选择规则共用同一份快照
            viewModel.setShowHiddenSessions(showHiddenSessions)
            if isComposerFocused { installPasteEventMonitor() }
            // 从设置/其他页签切回时刷新提供者列表（新启用/停用的提供者实时反映）
            Task {
                await loadEnabledProviders()
            }
        }
        .onChange(of: showHiddenSessions) { _, visible in
            // 设置页开关变化即时生效：当前项若被隐藏则切换候选或显示空态
            viewModel.setShowHiddenSessions(visible)
        }
        .onDisappear {
            removePasteEventMonitor()
            viewModel.setGoalComposerEnabled(false)
            composerPreferences.invalidate()
            // 离开页面：取消未执行的滚动任务，旧世代的迟到的回调不得影响再次进入后的会话
            scrollState.invalidateRequests()
        }
        .onChange(of: isComposerFocused) { _, focused in
            if focused {
                installPasteEventMonitor()
            } else {
                removePasteEventMonitor()
            }
        }
        // 搜索输入防抖：提交后（而不是每次按键）才补载与扫描
        .onChange(of: searchText) { _, query in
            searchDebounceTask?.cancel()
            let trimmed = query.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                // 清空立即生效，否则列表会停留在上一次过滤结果上
                committedSearchText = ""
                return
            }
            searchDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: Self.searchDebounce)
                guard !Task.isCancelled else { return }
                committedSearchText = trimmed
                // 命中正文的会话按需补载（库内候选检索，只读命中项），
                // 必须放在防抖之后，且只对足够长的查询做（单字符查询命中面过大、收益低）
                if trimmed.count >= 2 {
                    await viewModel.ensureMatchingMessagesLoaded(query: trimmed)
                }
            }
        }
        .alert(L.string("common.error"), isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .onChange(of: defaultPermissionModeRaw) { _, newValue in
            // 设置页的默认值只影响之后创建的会话；当前会话的 permissionMode 不改
            viewModel.preferredPermissionMode = PermissionMode(rawValue: newValue) ?? .workspaceWrite
            viewModel.preferredAutoReview = false
        }
        .confirmationDialog(
            L.string("chat.delete_confirm.title"),
            isPresented: Binding(
                get: { sessionPendingDeletion != nil },
                set: { if !$0 { sessionPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let id = sessionPendingDeletion {
                    viewModel.deleteSession(id: id)
                }
                sessionPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L.string("chat.delete_confirm.message"))
        }
        // 会话重命名弹窗（右键菜单触发）
        .sheet(item: $renamingSession) { session in
            RenameSessionSheet(initialTitle: session.displayTitle) { newTitle in
                viewModel.renameSession(id: session.id, title: newTitle)
            }
        }
        .sheet(item: $workspaceForFolders) { workspace in
            WorkspaceFoldersView(workspace: workspace, allowsChanges: !viewModel.hasBlockingWork(in: workspace)) {
                viewModel.reloadWorkspaces()
            }
        }
        .sheet(item: $workspaceForProject) { workspace in
            let session = activeWorkspace?.id == workspace.id ? activeSession : nil
            WorkspaceProjectView(spaceScope: spaceScope, workspace: workspace,
                mcpSessionID: session?.id, mcpReport: viewModel.mcpContextReport(for: session?.id),
                permissionMode: session?.permissionMode ?? viewModel.preferredPermissionMode,
                isRunning: session.map { viewModel.isSessionRunning($0.id) } ?? false,
                isCurrent: { viewModel.isCurrentProjectWorkspace(workspace) },
                allowsChanges: { !viewModel.hasBlockingWork(in: workspace) }) {
                    Task { await loadActiveProject() }
                }
        }
        .task(id: activeWorkspace?.id) { await loadActiveProject() }
        .onReceive(NotificationCenter.default.publisher(for: WorkspaceProjectStore.didChange)) { notification in
            guard notification.object as? String == viewModel.space.rawValue else { return }
            Task { await loadActiveProject() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .agroomSpaceRestored)) { notification in
            guard notification.object as? String == viewModel.space.rawValue else { return }
            Task { await loadActiveProject() }
        }
        // 新增工作区弹窗（工作区下拉触发）
        .sheet(isPresented: $showNewWorkspaceSheet) {
            NewWorkspaceSheet(name: $newWorkspaceName) { name in
                createWorkspace(named: name)
            }
        }
        // 工作区操作错误（目录不合法 / 无读写权限）
        .alert(L.string("workspace.error.title"), isPresented: Binding(
            get: { workspaceError != nil },
            set: { if !$0 { workspaceError = nil } }
        )) {
            Button(L.string("common.ok"), role: .cancel) {}
            Button(L.string("workspace.open_settings")) { Self.openPrivacySettings() }
        } message: {
            Text(workspaceError ?? "")
        }
        // 移出工作区确认（只移除登记，不删除目录）
        .alert(
            L.string("workspace.remove.confirm.title"),
            isPresented: Binding(
                get: { workspacePendingRemoval != nil },
                set: { if !$0 { workspacePendingRemoval = nil } }
            )
        ) {
            Button(L.string("workspace.remove"), role: .destructive) {
                if let workspace = workspacePendingRemoval {
                    Task { await viewModel.removeWorkspace(workspace) }
                }
                workspacePendingRemoval = nil
            }
            Button(L.string("common.cancel"), role: .cancel) { workspacePendingRemoval = nil }
        } message: {
            Text(L.format(
                "workspace.remove.confirm.message",
                workspacePendingRemoval.map { viewModel.workspaceName($0) } ?? "",
                workspacePendingRemoval.map { viewModel.sessions(in: $0).count } ?? 0
            ))
        }
        // 脚本与权限完整页面：与设置页入口共用同一实现，此处携带当前会话上下文
        .sheet(isPresented: $showingScriptPermissions) {
            ScriptPermissionsView(
                spaceScope: spaceScope,
                viewModel: viewModel,
                sessionId: viewModel.activeSessionId
            )
        }
        .confirmationDialog(
            L.string("workspace.archive.confirm.title"),
            isPresented: Binding(
                get: { workspacePendingArchive != nil },
                set: { if !$0 { workspacePendingArchive = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("workspace.archive")) {
                if let workspace = workspacePendingArchive {
                    viewModel.archiveSessions(in: workspace)
                }
                workspacePendingArchive = nil
            }
            Button(L.string("common.cancel"), role: .cancel) { workspacePendingArchive = nil }
        } message: {
            Text(L.format(
                "workspace.archive.confirm.message",
                workspacePendingArchive.map { viewModel.workspaceName($0) } ?? "",
                workspacePendingArchive.map { viewModel.archivableSessionCount(in: $0) } ?? 0
            ))
        }
    }

    /// 右侧面板：页签栏（轨迹/浏览器，两者可同时打开）+ 当前页签内容
    @State var detailEntry: TraceDetailContext?
}
