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

    var titleKey: String {
        self == .active ? "chat.filter.active" : "chat.filter.archived"
    }

    var iconName: String {
        self == .active ? "tray.full" : "archivebox"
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
        let query = committedSearchText
        guard !query.isEmpty else { return base }
        return base.filter { Self.sessionMatches($0, query: query) || viewModel.bodySearchMatches.contains($0.id) }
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
        return HStack(spacing: 6) {
            Button {
                if isCollapsed {
                    viewModel.collapsedWorkspaceIds.remove(workspace.id)
                } else {
                    viewModel.collapsedWorkspaceIds.insert(workspace.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 12)
                    Image(systemName: workspace.isDefault ? "tray.full" : "folder")
                        .font(.system(size: 13))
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
            workspaceMenu(workspace)
            Button {
                createSession(in: workspace)
            } label: {
                Image(systemName: "plus.bubble")
                    .font(.system(size: 13))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isBroken)
            .help(isBroken ? L.string("chat.workspace.new.broken") : L.string("chat.workspace.new"))
            .accessibilityLabel(L.format(
                "chat.workspace.new.a11y",
                viewModel.workspaceName(workspace)
            ))
        }
        .foregroundColor(isBroken ? .orange : .secondary)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }

    /// 工作区操作菜单：在 Finder 中显示（两者）+ 归档/恢复（两者）+ 移除工作区（非默认）。
    /// 常驻显示，约 24×24 点击区域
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
                Label(L.string("project.title"), systemImage: "folder.badge.gear")
            }
            Button { workspaceForFolders = workspace } label: {
                Label(L.string("workspace.folders.title"), systemImage: "folder.badge.plus")
            }
            if !workspace.isDefault {
                Button {
                    reauthorizeWorkspace(workspace)
                } label: {
                    Label(L.string("workspace.reauthorize"), systemImage: "folder.badge.gear")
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
            if !workspace.isDefault {
                Divider()
                Button(role: .destructive) {
                    requestRemoval(workspace)
                } label: {
                    Label(L.string("workspace.remove"), systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L.string("chat.workspace.menu.help"))
        .accessibilityLabel(L.format("chat.workspace.menu.a11y", viewModel.workspaceName(workspace)))
    }

    var sessionColumn: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L.string("chat.sessions"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                // 列表筛选：当前对话 / 已归档对话（归档项在此查看与恢复）。
                // 切换走模型（按空间保留），选择随之校验：保留有效选择，否则取目标列表首条
                Menu {
                    ForEach(SessionFilter.allCases, id: \.rawValue) { filter in
                        Button {
                            viewModel.setSessionFilter(filter)
                        } label: {
                            if viewModel.sessionFilter == filter {
                                Label(L.string(filter.titleKey), systemImage: "checkmark")
                            } else {
                                Text(L.string(filter.titleKey))
                            }
                        }
                    }
                } label: {
                    Image(systemName: viewModel.sessionFilter.iconName)
                        .font(.system(size: 12))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(L.string("chat.filter.help"))
                .accessibilityLabel(L.string(viewModel.sessionFilter.titleKey))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            // 标题栏统一高度（与对话区标题栏一致）
            .columnHeader()

            Divider()

            let groups = groupedSessions
            if !committedSearchText.isEmpty && filteredSessions.isEmpty {
                // 搜索无结果：与普通「暂无对话」区分，明确提示当前搜索未命中
                Text(L.string("chat.search.no_results"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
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
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groups, id: \.workspace.id) { group in
                            workspaceHeader(group.workspace)
                            if !viewModel.collapsedWorkspaceIds.contains(group.workspace.id)
                                || !committedSearchText.isEmpty {
                                if group.sessions.isEmpty {
                                    Text(viewModel.sessionFilter == .active
                                         ? L.string("chat.empty")
                                         : L.string("chat.archived.empty"))
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                } else {
                                    ForEach(group.sessions) { session in
                                        sessionRow(session)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sessionRow(_ session: ChatSession) -> some View {
        let isSelected = viewModel.activeSessionId == session.id
        let timestamp = AppDate.string(from: session.updatedAt)
        // 该会话正在后台运行引擎轮：列表行常驻转圈指示（切走也能看到"还在跑"）
        let sessionIsRunning = viewModel.isSessionRunning(session.id)
        return HStack {
            Button(action: { viewModel.activeSessionId = session.id }) {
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
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        }
                        // 置顶标记
                        if session.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9))
                                .foregroundColor(.accentColor)
                        }
                        Text(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                            .font(MeetTypography.listTitle)
                            .lineLimit(1)
                            .help(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                    }
                    HStack(spacing: MeetSpacing.xs) {
                        Text(timestamp)
                            .font(MeetTypography.secondary)
                            .foregroundColor(.secondary)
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
                .padding(.horizontal, 8)
                .padding(.vertical, MeetSpacing.sm)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
                )
                .opacity(session.isHidden ? 0.55 : 1)
            }
            .buttonStyle(.plain)

            Button(action: { sessionPendingDeletion = session.id }) {
                Image(systemName: "trash")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            // 删除图标仅在悬停或选中时可见；保持占位避免标题抖动
            .opacity((isSelected || hoveredSessionId == session.id) ? 1 : 0)
            .allowsHitTesting(isSelected || hoveredSessionId == session.id)
        }
        .onHover { isHovering in
            hoveredSessionId = isHovering ? session.id : nil
        }
        // 右键菜单：重命名 / 置顶 / 导出 Markdown / 隐藏 / 删除（删除按钮已有，不再重复）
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
            if session.isArchived {
                Button(action: { viewModel.restoreSession(id: session.id) }) {
                    Label(L.string("chat.archive.restore"), systemImage: "arrow.uturn.backward")
                }
            } else {
                Button(action: { viewModel.archiveSessionsIfSafe(session: session) }) {
                    Label(L.string("chat.archive.session"), systemImage: "archivebox")
                }
            }
            Button(action: { viewModel.setSessionHidden(id: session.id, hidden: !session.isHidden) }) {
                Label(
                    session.isHidden ? L.string("chat.session.unhide") : L.string("chat.session.hide"),
                    systemImage: session.isHidden ? "eye" : "eye.slash"
                )
            }
            Button(action: { sessionPendingDeletion = session.id }) {
                Label(L.string("chat.session.delete"), systemImage: "trash")
            }
        }
    }

    private var sessionApprovalBadge: some View {
        let label = L.string("chat.session.awaiting_approval")
        let tint = Color.orange.mix(with: .primary, by: 0.35)
        return ViewThatFits(in: .horizontal) {
            StatusBadge(text: label, color: tint, verticalPadding: 0)
                .fixedSize()
            Image(systemName: "exclamationmark.shield.fill")
                .font(MeetTypography.secondary.weight(.semibold))
                .foregroundStyle(tint)
        }
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}
