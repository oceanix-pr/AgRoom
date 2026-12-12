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
    @State var previewingAttachment: ChatAttachment?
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
    @Environment(\.colorSchemeContrast) var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var slashSelectionIndex = 0
    @State var slashSuggestionsDismissed = false
    @State var pasteEventMonitor: Any?
    /// 回到底部按钮可见性（由 `ChatScrollState` 判定，延后一拍同步到观察态）
    @State var showScrollToBottom = false
    /// 左侧轮次导航条当前激活的轮次 ID（延后一拍同步，仅跨轮次变化时更新）
    @State var activeTurnID: UUID?
    /// 滚动跟随状态（非观察态）：跟随意图、按钮可见性、待执行请求与会话世代。
    /// 几何回调只写这里并合并请求，观察态一律延后一拍更新。
    @State var scrollState = ChatScrollState()
    @State var scrollPosition = ScrollPosition(idType: UUID.self)
    /// 三栏显示宽度：构造时快照取初值；拖动期间只改这里（`SplitDivider`），
    /// 拖动结束才写偏好。窗口缩放/切换会话的挤压不写回偏好（见 `SplitColumnWidth`）。
    @State private var sessionColumnWidth: Double
    @State private var rightPanelWidth: Double?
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
    /// 新增工作区弹窗与名称输入
    @State var showNewWorkspaceSheet = false
    @State var newWorkspaceName = ""
    /// 待移出的工作区（确认后再移除登记）
    @State var workspacePendingRemoval: ChatWorkspace?
    /// 待归档工作区的全部对话（确认后批量归档）
    @State var workspacePendingArchive: ChatWorkspace?
    /// 待批量删除工作区对话的快照（确认后再删除）
    @State var workspacePendingSessionDeletion: WorkspaceSessionsPendingDeletion?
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
    /// 会话侧栏轻量状态快筛（全部 / 运行中 / 待审批 / 已置顶）
    @State var sessionQuickFilter: SessionQuickFilter = .all
    /// 会话侧栏列标题栏尾部留白（由列表行操作区实测右缘延后一拍同步，确保两列按钮严格上下对齐）
    @State var sessionHeaderTrailingPadding: CGFloat = SessionSidebarLayout.headerTrailingPadding
    @State var sessionSidebarAlignment = SessionSidebarAlignmentTracker()
    /// 个人提示词片段管理弹窗与刷新版本号
    @State var showingSnippetManager = false
    @State var snippetRevision = 0
    /// 轻量辅助模型一键润色提问状态与撤销快照
    @State var isPolishingPrompt = false
    @State var prePolishPrompt: String?
    /// 团队写审批：与任务板共享同一 TeamApprovalCenter 请求，任一处处理后同步消失。
    @State var teamApprovalRequests: [TeamApprovalRequest] = []
    /// 多条团队写审批在对话确认区内的当前审阅索引
    @State var selectedTeamApprovalIndex = 0
    /// 多类阻塞卡片（团队写审批 / 工具确认 / 结构化提问）同时存在时的单一焦点槽选中项
    @State var selectedBlockingFocusKind: ChatBlockingFocusKind? = nil
    /// 一键存为笔记后的轻提示条（留在当前对话不打断心流）
    @State var noteSavedToastVisible = false
    /// 存入知识库预览草稿与成功后的轻提示条目标 ID
    @State var knowledgeDraftToSave: KnowledgeItem?
    @State var knowledgeSavedToastID: UUID?
    /// 未配置模型时从输入栏或错误提示一键添加模型
    @State var showingAddProviderSheet = false
    /// 输入区上下文水位胶囊点击后的详情 Popover
    @State var showingContextBreakdown = false
    /// 本轮自动提炼记忆的内联预览 Popover
    @State var showingRecentMemoriesPopover = false
    /// `/` 与 `@` 统一建议面板按需缓存的当前空间智体与技能目录
    @State var slashArrangementCatalog = ArrangementCatalog()
    @State var slashCatalogLoadedSpace: AppSpace?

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
            initialValue: SplitColumnWidth.stored(
                key: Self.rightPanelWidthKey, range: chatPanelWidthRange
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
            if viewModel.isLoaded { await viewModel.reloadChatModels() } else { await viewModel.load() }
        }
        .task(id: composerPreferencesReloadID) { await loadComposerPreferences() }
        .onReceive(NotificationCenter.default.publisher(for: ModelParameterService.didChange).receive(on: RunLoop.main)) { _ in
            Task { await viewModel.reloadChatModels() }
        }
        .task(id: viewModel.space.rawValue) {
            // 订阅当前空间团队写审批变化流（取代轮询），同时同步会话级待审批标记。
            let space = viewModel.space
            for await _ in await TeamApprovalCenter.shared.counts(space: space.rawValue) {
                guard !Task.isCancelled, viewModel.space == space else { break }
                let requests = await TeamApprovalCenter.shared.pendingRequests(space: space.rawValue)
                guard !Task.isCancelled, viewModel.space == space else { break }
                teamApprovalRequests = requests
                viewModel.pendingTeamApprovalSessionIDs = Set(requests.compactMap(\.sessionID))
                if selectedTeamApprovalIndex >= requests.count {
                    selectedTeamApprovalIndex = max(0, requests.count - 1)
                }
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
            Task { await viewModel.reloadChatModels() }
        }
        .onAppear {
            // 从设置/其他页签切回时同步隐藏显示设置：列表过滤与选择规则共用同一份快照
            viewModel.setShowHiddenSessions(showHiddenSessions)
            if isComposerFocused { installPasteEventMonitor() }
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
            sessionSidebarAlignment.invalidate()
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
            if viewModel.chatModels.isEmpty || viewModel.errorMessage == L.string("error.actionable.provider_missing") {
                Button(L.string("chat.model.missing.action")) {
                    viewModel.errorMessage = nil
                    showingAddProviderSheet = true
                }
                Button(L.string("settings.tab.providers")) {
                    viewModel.errorMessage = nil
                    ProductRoute.post(.init(space: viewModel.space, page: HubNavItem.settings.rawValue, settingsTab: .providers))
                }
            }
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .sheet(isPresented: $showingAddProviderSheet) {
            ProviderFormSheet(spaceScope: spaceScope, provider: nil) {
                showingAddProviderSheet = false
                Task { await viewModel.reloadChatModels() }
            }
        }
        .sheet(item: $knowledgeDraftToSave) { draft in
            let originSpace = viewModel.space
            KnowledgeFormSheet(
                item: draft,
                sourceContext: .scoped(to: originSpace),
                imageService: spaceScope.makeKnowledgeService(),
                space: originSpace,
                isNewDraft: true,
                isCurrentSpace: { spaceScope.isCurrent && spaceScope.space == originSpace }
            ) { savedItem, assets in
                guard spaceScope.isCurrent, spaceScope.space == originSpace,
                      let service = spaceScope.makeKnowledgeService() else {
                    throw SpaceServiceError.encodingFailed
                }
                try await service.saveWithAssets(savedItem, assets: assets)
                knowledgeSavedToastID = savedItem.id
                let savedID = savedItem.id
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    if knowledgeSavedToastID == savedID { knowledgeSavedToastID = nil }
                }
            }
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
                allowsChanges: { !viewModel.hasBlockingWork(in: workspace) },
                onFoldersChanged: { viewModel.reloadWorkspaces() }) {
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
        .confirmationDialog(
            L.string("workspace.delete_sessions.confirm.title"),
            isPresented: Binding(
                get: { workspacePendingSessionDeletion != nil },
                set: { if !$0 { workspacePendingSessionDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let pending = workspacePendingSessionDeletion {
                    viewModel.deleteSessions(
                        in: pending.workspace,
                        filter: pending.filter,
                        includeHidden: pending.includeHidden,
                        onlySessionIDs: Set(pending.sessionIDs)
                    )
                }
                workspacePendingSessionDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) { workspacePendingSessionDeletion = nil }
        } message: {
            if let pending = workspacePendingSessionDeletion {
                Text(L.format(
                    pending.filter == .archived
                        ? "workspace.delete_sessions.confirm.message.archived"
                        : "workspace.delete_sessions.confirm.message.active",
                    viewModel.workspaceName(pending.workspace),
                    pending.sessionIDs.count
                ))
            }
        }
    }

    /// 右侧面板：页签栏（轨迹/浏览器，两者可同时打开）+ 当前页签内容
    @State var detailEntry: TraceDetailContext?
}
