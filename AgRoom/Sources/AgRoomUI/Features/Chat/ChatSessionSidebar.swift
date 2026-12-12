import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

// MARK: - Chat View

/// 会话列表筛选：当前对话 / 已归档对话（归档不删除，仅在专属入口查看与恢复）。
/// 状态存于 `ChatViewModel`（按空间保留），列表与选择规则共同读取
enum SessionFilter: String, CaseIterable {
    case active
    case archived

    var toggled: SessionFilter {
        self == .active ? .archived : .active
    }

    var titleKey: String {
        self == .active ? "chat.filter.active" : "chat.filter.archived"
    }

    var iconName: String {
        self == .active ? "archivebox" : "archivebox.fill"
    }
}

/// 会话侧栏轻量状态快筛：多工作区并发任务时一键聚焦运行中、待审批或置顶会话。
enum SessionQuickFilter: String, CaseIterable, Identifiable {
    case all
    case running
    case awaitingApproval
    case pinned

    var id: String { rawValue }

    var titleKey: String { "chat.quick_filter.\(rawValue)" }
}

/// 每个分组标题和对话行独立跟踪悬停，热区包含留白及右侧按钮。
private struct SidebarHoverRow<Content: View, Actions: View>: View {
    var spacing: CGFloat = 4
    var actionSpacing: CGFloat? = nil
    var insets = EdgeInsets()
    var idleActionOpacity: Double = 0
    var onActionsMaxXChange: ((CGFloat) -> Void)? = nil
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions
    @State private var isHovered = false

    private var actionsInteractive: Bool { isHovered || idleActionOpacity > 0 }

    var body: some View {
        HStack(spacing: spacing) {
            content
            // 操作始终占位，也不因移入已展开的菜单而移除菜单触发器。
            HStack(spacing: actionSpacing ?? spacing) { actions }
                .opacity(isHovered ? 1 : idleActionOpacity)
                .allowsHitTesting(actionsInteractive)
                .accessibilityHidden(!actionsInteractive)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.frame(in: .global).maxX
                } action: { maxX in
                    onActionsMaxXChange?(maxX)
                }
        }
        .padding(insets)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onDisappear { isHovered = false }
    }
}

/// 会话列表侧栏横向对齐度量：macOS `.listStyle(.sidebar)` 在不同系统版本下会附加不同的行外侧水平内边距，
/// 且 `List` 行位于独立的 `NSHostingView` 中（跨不出外层 `.coordinateSpace(name:)`），
/// 因此统一以 `.global` 坐标系实测列右缘与列表行操作区右缘的差值，动态同步列标题栏尾部留白。
enum SessionSidebarLayout {
    static let sidebarListHorizontalInset: CGFloat = 16
    static let rowTrailingInset: CGFloat = 2
    static let headerLeadingPadding: CGFloat = 12
    static let headerTrailingPadding: CGFloat = sidebarListHorizontalInset + rowTrailingInset
    static let actionSpacing: CGFloat = 2
}

/// 追踪侧栏列在 `.global` 中的范围与列表行操作区右缘位置，延后一拍同步给列标题栏尾部留白，
/// 避免在 AppKit 布局/更新约束途中直接写观察态（见 `SplitColumnWidth`）。
@MainActor
final class SessionSidebarAlignmentTracker {
    private var columnFrame: CGRect?
    private var rowActionsMaxX: CGFloat?
    private var pendingTask: Task<Void, Never>?

    func updateColumnFrame(_ frame: CGRect, apply: @escaping @MainActor (CGFloat) -> Void) {
        guard frame.width.isFinite, frame.width > 0, frame.maxX.isFinite else { return }
        columnFrame = frame
        scheduleApply(apply)
    }

    func updateRowActionsMaxX(_ maxX: CGFloat, apply: @escaping @MainActor (CGFloat) -> Void) {
        guard maxX.isFinite, maxX > 0 else { return }
        rowActionsMaxX = maxX
        scheduleApply(apply)
    }

    func invalidate() {
        pendingTask?.cancel()
        pendingTask = nil
    }

    private func scheduleApply(_ apply: @escaping @MainActor (CGFloat) -> Void) {
        guard let columnFrame, let rowActionsMaxX else { return }
        guard rowActionsMaxX >= columnFrame.minX, rowActionsMaxX <= columnFrame.maxX else { return }
        let inset = max(0, columnFrame.maxX - rowActionsMaxX)
        guard inset.isFinite, inset <= columnFrame.width * 0.5 else { return }
        pendingTask?.cancel()
        pendingTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            apply(inset)
        }
    }
}

/// 将无会话的非默认空工作区收纳到列表底部折叠分组，避免大量「暂无对话」稀释会话列表焦点。
private struct EmptyWorkspacesSection<Content: View>: View {
    let count: Int
    @ViewBuilder let content: () -> Content
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAccessibleAnimation(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .meetIcon(.micro, weight: .semibold)
                        .frame(width: 12)
                    Image(systemName: "folder")
                        .meetIcon(.inline)
                        .frame(width: 16)
                    Text("\(L.string("chat.workspaces.empty_group")) (\(count))")
                        .font(MeetTypography.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
                .foregroundStyle(NavigationAppearance.supportingText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
            }
        }
        .padding(.top, 4)
    }
}

extension ChatView {

    // MARK: - Session Column

    /// 搜索过滤后的会话（标题或任意消息内容命中，大小写不敏感）。
    /// 归档/隐藏候选集合统一取自 `ChatViewModel.eligibleSessions`（与选择规则同一份），
    /// 搜索只在其上做临时过滤：输入搜索词时不改变当前详情与草稿，点击结果才切换
    var filteredSessions: [ChatSession] {
        let base = ChatViewModel.eligibleSessions(
            viewModel.sessions,
            filter: viewModel.sessionFilter,
            showHidden: viewModel.showHiddenSessions
        )
        let quickFiltered: [ChatSession]
        switch sessionQuickFilter {
        case .all:
            quickFiltered = base
        case .running:
            quickFiltered = base.filter { viewModel.isSessionRunning($0.id) }
        case .awaitingApproval:
            quickFiltered = base.filter { viewModel.isAwaitingApproval($0.id) }
        case .pinned:
            quickFiltered = base.filter(\.isPinned)
        }
        let query = committedSearchText
        guard !query.isEmpty else { return quickFiltered }
        return quickFiltered.filter { Self.sessionMatches($0, query: query) || viewModel.bodySearchMatches.contains($0.id) }
    }

    /// 会话是否命中查询：先标题，再逐条消息（命中即停）。
    ///
    /// 用 `range(of:options:)` 而不是 `localizedCaseInsensitiveContains`：后者会走
    /// 本地化比较路径，在长正文上的开销明显更高；前者语义相同（大小写 + 变音符不敏感）。
    static func sessionMatches(_ session: ChatSession, query: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        if session.displayTitle.range(of: query, options: options) != nil { return true }
        for message in session.messages where message.content.range(of: query, options: options) != nil {
            return true
        }
        return false
    }

    /// 过滤后的会话按工作区分组（工作区顺序 = 注册表顺序，默认工作区在前）。
    /// 每个工作区都保留分组（含空分组）：即使没有对话也要显示标题与新建入口，
    /// 首次使用 / 删除最后一个对话 / 归档全部对话后仍能直接新建
    private var groupedSessions: [(workspace: ChatWorkspace, sessions: [ChatSession])] {
        var buckets: [UUID: [ChatSession]] = [:]
        for session in filteredSessions {
            let key = viewModel.resolvedWorkspaceId(session.workspaceId) ?? UUID()
            buckets[key, default: []].append(session)
        }
        return viewModel.workspaces.map { ($0, buckets[$0.id] ?? []) }
    }

    /// 工作区分组标题：折叠按钮 + 操作菜单 + 新建对话按钮。
    /// 目录失效时整体转警示色并追加「失效」标记；失效工作区禁止直接新建
    private func workspaceHeader(_ workspace: ChatWorkspace) -> some View {
        let isBroken = viewModel.isWorkspaceBroken(workspace)
        let isCollapsed = viewModel.collapsedWorkspaceIds.contains(workspace.id)
        let isActiveWorkspace = activeWorkspace?.id == workspace.id
        return SidebarHoverRow(
            spacing: 6,
            actionSpacing: SessionSidebarLayout.actionSpacing,
            insets: EdgeInsets(top: 5, leading: 10, bottom: 1, trailing: 0),
            idleActionOpacity: isBroken ? 1 : (isActiveWorkspace ? 0.65 : 0),
            onActionsMaxXChange: { maxX in
                sessionSidebarAlignment.updateRowActionsMaxX(maxX) { inset in
                    if abs(sessionHeaderTrailingPadding - inset) >= 0.5 {
                        sessionHeaderTrailingPadding = inset
                    }
                }
            }
        ) {
            Button {
                if isCollapsed {
                    viewModel.collapsedWorkspaceIds.remove(workspace.id)
                } else {
                    viewModel.collapsedWorkspaceIds.insert(workspace.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .meetIcon(.micro, weight: .semibold)
                        .frame(width: 12)
                    Image(systemName: workspace.isDefault ? "tray.full" : "folder")
                        .meetIcon(.control)
                        .frame(width: 16)
                    Text(Self.workspaceLabel(
                        isBroken: isBroken,
                        localizedName: viewModel.workspaceName(workspace)
                    ))
                    .font(MeetTypography.secondary.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L.format(
                isCollapsed ? "chat.workspace.expand.a11y" : "chat.workspace.collapse.a11y",
                viewModel.workspaceName(workspace)
            ))
            Spacer(minLength: 4)
        } actions: {
            workspaceMenu(workspace)
            if isBroken && !workspace.isDefault {
                Button {
                    reauthorizeWorkspace(workspace)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "key.horizontal")
                            .meetIcon(.inline, weight: .semibold)
                        Text(L.string("workspace.reauthorize.short"))
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                    .foregroundStyle(Color.orange)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(L.string("workspace.reauthorize"))
                .accessibilityLabel(L.string("workspace.reauthorize"))
                .accessibilityIdentifier("chat.workspace.reauthorize")
            } else {
                Button {
                    createSession(in: workspace)
                } label: {
                    Image(systemName: "plus.bubble")
                        .meetIcon(.control)
                }
                .buttonStyle(IconActionButtonStyle())
                .disabled(isBroken)
                .help(isBroken ? L.string("chat.workspace.new.broken") : L.string("chat.workspace.new"))
                .accessibilityLabel(L.format(
                    "chat.workspace.new.a11y",
                    viewModel.workspaceName(workspace)
                ))
            }
        }
        .foregroundColor(isBroken ? .orange : .secondary)
    }

    func loadActiveProject() async {
        let ticket = UUID(); projectLoadID = ticket
        guard let workspace = activeWorkspace,
              let store = spaceScope.makeWorkspaceProjectStore() else { activeProject = nil; return }
        if activeProject?.workspaceID != workspace.id || activeProject?.space != viewModel.space { activeProject = nil }
        do {
            let project = try await store.project(workspaceID: workspace.id)
            guard !Task.isCancelled, projectLoadID == ticket, spaceScope.selectedSpace == viewModel.space,
                  activeWorkspace?.id == workspace.id else { return }
            activeProject = project
        } catch {
            guard projectLoadID == ticket, !Task.isCancelled else { return }
            activeProject = nil; viewModel.errorMessage = L.errorDescription(error)
        }
    }

    @ViewBuilder
    private func workspaceMenu(_ workspace: ChatWorkspace) -> some View {
        Menu {
            Button { workspaceForProject = workspace } label: {
                Label(L.string("workspace.settings.title"), systemImage: "folder.badge.gear")
            }
            if !workspace.isDefault {
                Button {
                    reauthorizeWorkspace(workspace)
                } label: {
                    Label(L.string("workspace.reauthorize"), systemImage: "key.horizontal")
                }
            }
            Button {
                revealInFinder(workspace)
            } label: {
                Label(L.string("workspace.reveal"), systemImage: "folder")
            }
            if viewModel.sessionFilter == .active {
                Button {
                    requestArchive(workspace)
                } label: {
                    Label(L.string("workspace.archive"), systemImage: "archivebox")
                }
                .disabled(viewModel.archivableSessionCount(in: workspace) == 0)
            } else {
                Button {
                    viewModel.restoreSessions(in: workspace)
                } label: {
                    Label(L.string("chat.archive.restore_workspace"), systemImage: "arrow.uturn.backward")
                }
                .disabled(viewModel.archivedSessionCount(in: workspace) == 0)
            }
            Divider()
            Button(role: .destructive) {
                requestDeleteSessions(in: workspace)
            } label: {
                Label(L.string("workspace.delete_sessions"), systemImage: "trash")
            }
            .disabled(viewModel.deletableSessionCount(in: workspace) == 0)
            if !workspace.isDefault {
                Button(role: .destructive) {
                    requestRemoval(workspace)
                } label: {
                    Label(L.string("workspace.remove"), systemImage: "folder.badge.minus")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .meetIcon(.control)
                .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
        .help(L.string("chat.workspace.menu.help"))
        .accessibilityLabel(L.format("chat.workspace.menu.a11y", viewModel.workspaceName(workspace)))
    }

    var sessionColumn: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L.string("chat.sessions"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                HStack(spacing: SessionSidebarLayout.actionSpacing) {
                    Button {
                        createSession(in: activeWorkspace)
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .meetIcon(.control)
                            .offset(y: MeetIcon.opticalYOffset(for: "square.and.pencil"))
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .disabled(activeWorkspace.map { viewModel.isWorkspaceBroken($0) } == true)
                    .help(L.string("chat.new"))
                    .accessibilityLabel(L.string("chat.new"))
                    .accessibilityIdentifier("chat.sessions.new")
                    // 一键切换：当前对话 / 已归档对话（归档项在此查看与恢复）。
                    // 切换走模型（按空间保留），选择随之校验：保留有效选择，否则取目标列表首条
                    let isArchivedFilter = viewModel.sessionFilter == .archived
                    Button {
                        viewModel.setSessionFilter(viewModel.sessionFilter.toggled)
                    } label: {
                        Image(systemName: viewModel.sessionFilter.iconName)
                            .meetIcon(.control, weight: isArchivedFilter ? .semibold : .regular)
                    }
                    .buttonStyle(IconActionButtonStyle(isActive: isArchivedFilter))
                    .help("\(L.string(viewModel.sessionFilter.titleKey)) · \(L.string("chat.filter.help"))")
                    .accessibilityLabel(L.string("chat.filter.archived"))
                    .accessibilityValue(L.string(viewModel.sessionFilter.titleKey))
                    .accessibilityAddTraits(isArchivedFilter ? .isSelected : [])
                }
            }
            .padding(.leading, SessionSidebarLayout.headerLeadingPadding)
            .padding(.trailing, sessionHeaderTrailingPadding)
            .padding(.vertical, 10)
            // 标题栏统一高度（与对话区标题栏一致）
            .columnHeader()

            Divider()

            sessionQuickFilterBar

            let groups = groupedSessions
            if (!committedSearchText.isEmpty || sessionQuickFilter != .all) && filteredSessions.isEmpty {
                // 搜索或快筛无结果：与普通「暂无对话」区分，提供一键重置入口
                VStack(spacing: 10) {
                    Text(L.string("chat.search.no_results"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        if !committedSearchText.isEmpty {
                            Button(L.string("search.clear")) {
                                clearGlobalSearch()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        if sessionQuickFilter != .all {
                            Button(L.string("filter.reset")) {
                                sessionQuickFilter = .all
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groups.isEmpty {
                VStack(spacing: 6) {
                    Text(L.string("chat.empty"))
                        .font(.subheadline)
                    Text(L.format("chat.empty.desc", L.dispatcherName()))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let activeWorkspaceID = activeWorkspace?.id
                let primaryGroups = groups.filter {
                    !$0.sessions.isEmpty || $0.workspace.isDefault || $0.workspace.id == activeWorkspaceID || !committedSearchText.isEmpty
                }
                let emptyGroups = committedSearchText.isEmpty
                    ? groups.filter { $0.sessions.isEmpty && !$0.workspace.isDefault && $0.workspace.id != activeWorkspaceID }
                    : []
                let sessionSelection = Binding<UUID?>(
                    get: {
                        guard let id = viewModel.activeSessionId,
                              filteredSessions.contains(where: { $0.id == id }) else { return nil }
                        return id
                    },
                    set: { newID in
                        if let newID { viewModel.activeSessionId = newID }
                    }
                )
                List(selection: sessionSelection) {
                    ForEach(primaryGroups, id: \.workspace.id) { group in
                        workspaceHeader(group.workspace)
                            .selectionDisabled()
                            .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: SessionSidebarLayout.rowTrailingInset))
                            .listRowSeparator(.hidden)
                        if !viewModel.collapsedWorkspaceIds.contains(group.workspace.id)
                            || !committedSearchText.isEmpty {
                            if group.sessions.isEmpty {
                                Text(viewModel.sessionFilter == .active
                                     ? L.string("chat.empty")
                                     : L.string("chat.archived.empty"))
                                    .font(MeetTypography.caption)
                                    .foregroundStyle(NavigationAppearance.supportingText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 4)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .selectionDisabled()
                                    .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: SessionSidebarLayout.rowTrailingInset))
                                    .listRowSeparator(.hidden)
                            } else {
                                ForEach(group.sessions) { session in
                                    sessionRow(session)
                                        .tag(session.id)
                                        .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: SessionSidebarLayout.rowTrailingInset))
                                        .listRowSeparator(.hidden)
                                }
                            }
                        }
                    }
                    if !emptyGroups.isEmpty {
                        EmptyWorkspacesSection(count: emptyGroups.count) {
                            ForEach(emptyGroups, id: \.workspace.id) { group in
                                workspaceHeader(group.workspace)
                            }
                        }
                        .selectionDisabled()
                        .listRowInsets(EdgeInsets(top: 0, leading: 2, bottom: 0, trailing: SessionSidebarLayout.rowTrailingInset))
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onDeleteCommand {
                    guard let active = activeSession else { return }
                    if active.isArchived {
                        sessionPendingDeletion = active.id
                    } else {
                        viewModel.archiveSessionsIfSafe(session: active)
                    }
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            sessionSidebarAlignment.updateColumnFrame(frame) { inset in
                if abs(sessionHeaderTrailingPadding - inset) >= 0.5 {
                    sessionHeaderTrailingPadding = inset
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sessionRow(_ session: ChatSession) -> some View {
        let timestamp = AppDate.string(from: session.updatedAt)
        // 该会话正在后台运行引擎轮：列表行常驻转圈指示（切走也能看到"还在跑"）
        let sessionIsRunning = viewModel.isSessionRunning(session.id)
        return SidebarHoverRow(actionSpacing: SessionSidebarLayout.actionSpacing) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if sessionIsRunning {
                        // 运行中指示（含切到其他会话后的后台运行）
                        ProgressView()
                            .controlSize(.mini)
                    }
                    // 隐藏会话标记（开启显示隐藏时可见）
                    if session.isHidden {
                        Image(systemName: "eye.slash")
                            .meetIcon(.micro, weight: .regular)
                            .foregroundStyle(.secondary)
                    }
                    // 置顶标记
                    if session.isPinned {
                        Image(systemName: "pin.fill")
                            .meetIcon(.micro, weight: .regular)
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                        .font(MeetTypography.listTitle)
                        .lineLimit(1)
                        .help(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                }
                HStack(spacing: MeetSpacing.xs) {
                    Text(timestamp)
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .help(timestamp)
                    if viewModel.isAwaitingApproval(session.id) {
                        sessionApprovalBadge
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .opacity(session.isHidden ? 0.55 : 1)
        } actions: {
            sessionArchiveButton(session, iconOnly: true)
            if session.isArchived {
                sessionDeleteButton(session, iconOnly: true)
            }
        }
        // 当前对话只从右键菜单发起删除；已归档对话也保留此入口。
        .contextMenu {
            Button(action: { renamingSession = session }) {
                Label(L.string("chat.session.rename"), systemImage: "pencil")
            }
            Button(action: { viewModel.setSessionPinned(id: session.id, pinned: !session.isPinned) }) {
                Label(
                    session.isPinned ? L.string("chat.session.unpin") : L.string("chat.session.pin"),
                    systemImage: session.isPinned ? "pin.slash" : "pin"
                )
            }
            Button(action: { exportSession(session) }) {
                Label(L.string("chat.session.export"), systemImage: "square.and.arrow.up")
            }
            Button(action: { saveSessionToNote(session) }) {
                Label(L.string("chat.session.save_to_note"), systemImage: "note.text.badge.plus")
            }
            Button(action: { saveSessionToKnowledge(session) }) {
                Label(L.string("chat.session.save_to_knowledge"), systemImage: "books.vertical")
            }
            sessionArchiveButton(session)
            Button(action: { viewModel.setSessionHidden(id: session.id, hidden: !session.isHidden) }) {
                Label(
                    session.isHidden ? L.string("chat.session.unhide") : L.string("chat.session.hide"),
                    systemImage: session.isHidden ? "eye" : "eye.slash"
                )
            }
            sessionDeleteButton(session)
        }
    }

    @ViewBuilder
    private func sessionArchiveButton(_ session: ChatSession, iconOnly: Bool = false) -> some View {
        let title = L.string(session.isArchived ? "chat.archive.restore" : "chat.archive.session")
        let iconName = session.isArchived ? "arrow.uturn.backward" : "archivebox"
        if iconOnly {
            Button {
                if session.isArchived {
                    viewModel.restoreSession(id: session.id)
                } else {
                    viewModel.archiveSessionsIfSafe(session: session)
                }
            } label: {
                Image(systemName: iconName)
                    .meetIcon(.control)
            }
            .buttonStyle(IconActionButtonStyle())
            .help(title)
            .accessibilityLabel(title)
        } else {
            Button {
                if session.isArchived {
                    viewModel.restoreSession(id: session.id)
                } else {
                    viewModel.archiveSessionsIfSafe(session: session)
                }
            } label: {
                Label(title, systemImage: iconName)
            }
            .help(title)
            .accessibilityLabel(title)
        }
    }

    @ViewBuilder
    private func sessionDeleteButton(_ session: ChatSession, iconOnly: Bool = false) -> some View {
        let title = L.string("chat.session.delete")
        if iconOnly {
            Button(role: .destructive) {
                sessionPendingDeletion = session.id
            } label: {
                Image(systemName: "trash")
                    .meetIcon(.control)
            }
            .buttonStyle(IconActionButtonStyle())
            .help(title)
            .accessibilityLabel(title)
        } else {
            Button(role: .destructive) {
                sessionPendingDeletion = session.id
            } label: {
                Label(title, systemImage: "trash")
            }
            .help(title)
            .accessibilityLabel(title)
        }
    }

    /// 会话状态快筛条：仅在存在运行中、待审批或置顶会话时出现，不干扰日常极简侧栏。
    @ViewBuilder
    private var sessionQuickFilterBar: some View {
        let base = ChatViewModel.eligibleSessions(
            viewModel.sessions,
            filter: viewModel.sessionFilter,
            showHidden: viewModel.showHiddenSessions
        )
        let runningCount = base.filter { viewModel.isSessionRunning($0.id) }.count
        let approvalCount = base.filter { viewModel.isAwaitingApproval($0.id) }.count
        let pinnedCount = base.filter(\.isPinned).count
        if runningCount > 0 || approvalCount > 0 || pinnedCount > 0 || sessionQuickFilter != .all {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    quickFilterChip(.all, count: nil)
                    if approvalCount > 0 || sessionQuickFilter == .awaitingApproval {
                        quickFilterChip(.awaitingApproval, count: approvalCount)
                    }
                    if runningCount > 0 || sessionQuickFilter == .running {
                        quickFilterChip(.running, count: runningCount)
                    }
                    if pinnedCount > 0 || sessionQuickFilter == .pinned {
                        quickFilterChip(.pinned, count: pinnedCount)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            Divider()
        }
    }

    private func quickFilterChip(_ filter: SessionQuickFilter, count: Int?) -> some View {
        let isSelected = sessionQuickFilter == filter
        return Button {
            sessionQuickFilter = filter
        } label: {
            HStack(spacing: 4) {
                Text(L.string(filter.titleKey))
                if let count, count > 0 {
                    Text("\(count)")
                        .monospacedDigit()
                        .opacity(0.85)
                }
            }
        }
        .buttonStyle(FilterChipButtonStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var sessionApprovalBadge: some View {
        let label = L.string("chat.session.awaiting_approval")
        let tint = Color.orange.mix(with: .primary, by: 0.35)
        return ViewThatFits(in: .horizontal) {
            StatusBadge(text: label, color: tint, verticalPadding: 0)
                .fixedSize()
            Image(systemName: "exclamationmark.shield.fill")
                .meetIcon(.inline, weight: .semibold)
                .foregroundStyle(tint)
        }
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}
