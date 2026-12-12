import SwiftUI
import AgRoomCore

// MARK: - Agents View

/// 智体页：两栏布局 — 智体列表 | 详情编辑（基本信息 + 技能）。
/// 智体会被注册为调度 Agent 的可委托工具。
public struct AgentsView: View {
    let spaceScope: SpaceScope
    private let space: AppSpace
    private let sourceID: UUID?
    /// 工具栏搜索词：过滤智体列表（名称 + 昵称 + 描述）
    @Environment(\.globalSearchText) private var searchText
    @Environment(\.clearGlobalSearch) private var clearGlobalSearch

    @State private var agents: [Agent] = []
    @State private var categoryTree = LogicalCategoryTree()
    @State private var listPresentation = CategoryListPresentation()
    @State private var collapsedCategories: Set<UUID> = []
    @State private var isUncategorizedCollapsed = false
    @State private var selectedRow: LogicalTreeRowID?
    @State private var categoryNamePrompt: LogicalCategoryNamePrompt?
    @State private var categoryMoveRequest: LogicalCategoryMoveRequest?
    @State private var categoryPendingDeletion: LogicalCategory?
    @State private var dropTargetRow: LogicalTreeRowID?
    @State private var isLoading = true
    @State private var selectedAgentID: Agent.ID?
    @State private var agentPendingDeletion: Agent?
    @State private var errorMessage: String?
    @State private var showErrorAlert = false
    @State private var pendingSkillSaves = 0
    @State private var dataRevision = 0
    /// 列表栏显示宽度：拖动期间只改这里，拖动结束才写偏好。
    /// 依据与崩溃栈见 `SplitColumnWidth`：布局回调里写观察态会让窗口 abort。
    @State private var listWidth: Double
    private static let listWidthKey = "agroom.agents.listWidth"

    private var dragCodec: LogicalCategoryDragCodec {
        LogicalCategoryDragCodec(domain: .agents, space: space)
    }

    public init(hub: Hub, sourceID: UUID? = nil) {
        self.init(spaceScope: hub.scope(for: hub.spaceStore.current), sourceID: sourceID)
    }

    public init(spaceScope: SpaceScope, sourceID: UUID? = nil) {
        self.spaceScope = spaceScope
        self.space = spaceScope.space; self.sourceID = sourceID
        self._listWidth = State(
            initialValue: SplitColumnWidth.snapshot(
                key: Self.listWidthKey, defaultValue: 300, range: 220...480
            )
        )
    }

    public var body: some View {
        // 两栏常驻（可拖拽分隔）：智体列表 | 详情编辑（基本信息 + 技能统一在右栏）
        // 空间不足时只压缩显示，拖动结束才写偏好
        GeometryReader { geo in
            let layout = SplitWidths.resolve(
                available: Double(geo.size.width),
                dividers: 1,
                columns: [
                    SplitWidths.Column(width: listWidth, range: 220...480),
                    SplitWidths.Column(width: 0, range: 320...(.infinity), flexible: true)
                ]
            )
            HStack(spacing: 0) {
                agentList
                    .frame(width: CGFloat(layout[0]))

                SplitDivider(
                    columnWidth: $listWidth,
                    range: 220...480,
                    persistKey: Self.listWidthKey,
                    direction: 1
                )

                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: sourceID) {
            await load()
            guard !Task.isCancelled, spaceScope.isCurrent, let sourceID else { return }
            if agents.contains(where: { $0.id == sourceID }) {
                revealAgentInTree(sourceID)
                selectedAgentID = sourceID
                selectedRow = .item(sourceID.uuidString)
            } else {
                errorMessage = L.errorDescription(SpaceSearchError.missing)
                showErrorAlert = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task { await reloadCategoryPreferences() }
        }
        .confirmationDialog(
            L.string("chat.delete_confirm.title"),
            isPresented: Binding(
                get: { agentPendingDeletion != nil },
                set: { if !$0 { agentPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let agent = agentPendingDeletion { delete(agent) }
                agentPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            if let agent = agentPendingDeletion {
                Text(L.format("agents.delete_confirm.message", agent.name, L.dispatcherName()))
            }
        }
        .confirmationDialog(
            L.string("skills.category.delete.title"),
            isPresented: Binding(
                get: { categoryPendingDeletion != nil },
                set: { if !$0 { categoryPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let category = categoryPendingDeletion { deleteCategory(category) }
                categoryPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            if let category = categoryPendingDeletion {
                Text(LogicalCategoryErrorFormatter.deleteMessage(
                    for: category,
                    in: categoryTree,
                    itemPluralKey: "nav.agents"
                ))
            }
        }
        .sheet(item: $categoryNamePrompt) { prompt in
            LogicalCategoryNameSheet(prompt: prompt) { name in
                try await handleCategoryNameSubmit(prompt: prompt, name: name)
            }
        }
        .sheet(item: $categoryMoveRequest) { request in
            LogicalCategoryMoveSheet(tree: categoryTree, category: request.category) { targetParent in
                try await moveCategory(id: request.category.id, toParent: targetParent)
            }
        }
        .alert(L.string("common.error"), isPresented: $showErrorAlert) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Selected Agent

    private var selectedAgent: Agent? {
        agents.first { $0.id == selectedAgentID }
    }

    // MARK: - Agent List (左栏：标题头 + 分隔线 + 树状/平铺列表)

    private var hasSearchQuery: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var activeSelectedCategoryID: UUID? {
        if case .category(let id) = selectedRow { return id }
        return nil
    }

    private func agentMatchesQuery(_ agent: Agent, _ query: String) -> Bool {
        agent.name.localizedCaseInsensitiveContains(query)
            || agent.nickname.localizedCaseInsensitiveContains(query)
            || agent.description.localizedCaseInsensitiveContains(query)
    }

    private func compareAgents(_ lhs: Agent, _ rhs: Agent) -> Bool {
        let cmp = lhs.displayName.localizedStandardCompare(rhs.displayName)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private var visibleRows: [LogicalTreeRow<Agent>] {
        switch listPresentation.viewMode {
        case .tree:
            return categoryTree.visibleRows(
                items: agents,
                itemKey: { $0.id.uuidString },
                collapsedCategories: collapsedCategories,
                isUncategorizedCollapsed: isUncategorizedCollapsed,
                searchQuery: searchText,
                matchesSearch: agentMatchesQuery,
                sort: compareAgents
            )
        case .flat:
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = query.isEmpty
                ? agents
                : agents.filter { agent in
                    if agentMatchesQuery(agent, query) { return true }
                    if let catID = categoryTree.categoryID(for: agent.id),
                       categoryTree.breadcrumb(of: catID).localizedCaseInsensitiveContains(query) {
                        return true
                    }
                    return false
                }
            return base.sorted(by: compareAgents).map {
                LogicalTreeRow(id: .item($0.id.uuidString), depth: 0, kind: .item($0))
            }
        }
    }

    private var agentList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(L.string("nav.agents"))
                    .font(MeetTypography.sectionTitle)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    categoryNamePrompt = LogicalCategoryNamePrompt(mode: .createRoot)
                } label: {
                    Label(L.string("skills.category.new"), systemImage: "folder.badge.plus")
                        .labelStyle(.iconOnly)
                        .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .help(L.string("skills.category.new"))
                .accessibilityIdentifier("agents.category.new")

                Button {
                    toggleViewMode()
                } label: {
                    let isTree = listPresentation.viewMode == .tree
                    Label(
                        L.string(isTree ? "skills.view.switch_flat" : "skills.view.switch_tree"),
                        systemImage: isTree ? "list.bullet" : "list.bullet.indent"
                    )
                    .labelStyle(.iconOnly)
                    .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .help(L.string(listPresentation.viewMode == .tree ? "skills.view.switch_flat" : "skills.view.switch_tree"))
                .accessibilityIdentifier("agents.view.toggle")

                Button(action: { createAgent() }) {
                    Label(L.string("agents.add"), systemImage: "plus")
                        .labelStyle(.iconOnly)
                        .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .help(L.string("agents.add"))
            }
            .padding(.horizontal, 12)
            .columnHeader()

            Divider()

            let rows = visibleRows
            let showsEmptyLibrary = !hasSearchQuery && agents.isEmpty && (listPresentation.viewMode == .flat || categoryTree.categories.isEmpty)
            let showsNoMatch = hasSearchQuery && rows.isEmpty
            let hidesList = showsEmptyLibrary || showsNoMatch

            ZStack {
                List(selection: Binding(get: { selectedRow }, set: { value in
                    // 过滤或点击分类时保留当前详情和草稿；原生列表移除行不等于用户关闭详情。
                    handleSelectionChange(value)
                })) {
                    ForEach(rows) { treeRow in
                        switch treeRow.kind {
                        case .category(let category, let itemCount, let isExpanded, let hasChildren):
                            categoryRow(
                                category,
                                itemCount: itemCount,
                                isExpanded: isExpanded,
                                hasChildren: hasChildren,
                                depth: treeRow.depth
                            )
                            .tag(treeRow.id)
                            .listRowSeparator(.hidden)
                        case .uncategorized(let itemCount, let isExpanded):
                            uncategorizedRow(itemCount: itemCount, isExpanded: isExpanded)
                                .tag(treeRow.id)
                                .listRowSeparator(.hidden)
                        case .monthHeader:
                            EmptyView()
                        case .item(let agent):
                            row(agent, depth: treeRow.depth)
                                .tag(treeRow.id)
                                .listRowSeparator(.hidden)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .disabled(hidesList)
                .accessibilityHidden(hidesList)
                .accessibilityIdentifier("agents.list")
                .onMoveCommand { direction in
                    handleMoveCommand(direction)
                }

                if isLoading {
                    ProgressView().controlSize(.small)
                } else if hidesList {
                    ContentUnavailableView {
                        Label(L.string(!hasSearchQuery ? "agents.empty" : "search.no_match"),
                            systemImage: !hasSearchQuery ? "person.2" : "magnifyingglass")
                            .font(MeetTypography.sectionTitle)
                    } description: {
                        Text(!hasSearchQuery ? L.format("agents.empty.desc", L.dispatcherName())
                            : L.string("search.no_match.description"))
                    } actions: {
                        if !hasSearchQuery {
                            HStack(spacing: 8) {
                                Button(L.string("agents.starter.import")) { importStarterTeam() }
                                    .buttonStyle(.borderedProminent)
                                Button(L.string("agents.add")) { createAgent() }
                                    .buttonStyle(.bordered)
                            }
                        } else {
                            Button(L.string("search.clear"), action: clearGlobalSearch)
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func categoryRow(
        _ category: LogicalCategory,
        itemCount: Int,
        isExpanded: Bool,
        hasChildren: Bool,
        depth: Int
    ) -> some View {
        let rowID = LogicalTreeRowID.category(category.id)
        return LogicalCategoryRowView(
            category: category,
            itemCount: itemCount,
            isExpanded: isExpanded,
            hasChildren: hasChildren,
            depth: depth,
            isFiltered: hasSearchQuery,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "agents",
            onToggleExpand: { toggleCategoryExpanded(category.id) },
            actions: {
                LogicalCategoryActionMenu(
                    category: category,
                    tree: categoryTree,
                    onNewSubcategory: {
                        categoryNamePrompt = LogicalCategoryNamePrompt(
                            mode: .createChild(parentID: category.id, parentPath: categoryTree.breadcrumb(of: category.id))
                        )
                    },
                    onRename: {
                        categoryNamePrompt = LogicalCategoryNamePrompt(
                            mode: .rename(categoryID: category.id, currentName: category.name)
                        )
                    },
                    onMove: { categoryMoveRequest = LogicalCategoryMoveRequest(category: category) },
                    onReorderEarlier: { reorderCategory(id: category.id, earlier: true) },
                    onReorderLater: { reorderCategory(id: category.id, earlier: false) },
                    onDelete: { categoryPendingDeletion = category }
                )
            }
        )
        .draggable(dragCodec.encodeCategory(category.id))
        .dropDestination(for: String.self) { values, _ in
            handleDrop(values, ontoCategory: category.id)
        } isTargeted: { targeted in
            if targeted { dropTargetRow = rowID }
            else if dropTargetRow == rowID { dropTargetRow = nil }
        }
    }

    private func uncategorizedRow(itemCount: Int, isExpanded: Bool) -> some View {
        let rowID = LogicalTreeRowID.uncategorized
        return LogicalUncategorizedRowView(
            itemCount: itemCount,
            isExpanded: isExpanded,
            isFiltered: hasSearchQuery,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "agents",
            onToggleExpand: { isUncategorizedCollapsed.toggle() }
        )
        .dropDestination(for: String.self) { values, _ in
            handleDropOntoUncategorized(values)
        } isTargeted: { targeted in
            if targeted { dropTargetRow = rowID }
            else if dropTargetRow == rowID { dropTargetRow = nil }
        }
    }

    private func row(_ agent: Agent, depth: Int) -> some View {
        let assignedBreadcrumb: String? = if listPresentation.viewMode == .flat,
                                             let catID = categoryTree.categoryID(for: agent.id) {
            categoryTree.breadcrumb(of: catID)
        } else {
            nil
        }
        return HStack(spacing: 10) {
            Text(agent.icon)
                .font(.system(size: 24))
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(agent.displayName)
                        .font(MeetTypography.listTitle)
                        .lineLimit(1)
                        .help(agent.displayName)
                    if agent.nickname != agent.name && !agent.nickname.isEmpty {
                        Text(agent.name)
                            .font(MeetTypography.secondary)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if !agent.isEnabled {
                        StatusBadge(text: L.string("agents.disabled"), color: .secondary)
                    }
                }
                if !agent.description.isEmpty {
                    Text(agent.description)
                        .font(MeetTypography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    Text(agent.modelName.isEmpty ? L.string(agent.providerID == nil ? "agents.model.inherit" : "agents.model.provider_default") : agent.modelName)
                    if let assignedBreadcrumb {
                        Text("·")
                        Label(assignedBreadcrumb, systemImage: "folder")
                            .truncationMode(.middle)
                            .help(assignedBreadcrumb)
                    }
                }
                .font(MeetTypography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer()
            Menu {
                agentActions(agent)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L.format("library.item.actions", agent.displayName))
            .accessibilityLabel(L.format("library.item.actions", agent.displayName))
        }
        .padding(.leading, CGFloat(depth) * 14)
        .padding(.vertical, MeetSpacing.sm)
        .padding(.horizontal, MeetSpacing.sm)
        .contentShape(Rectangle())
        .accessibilityIdentifier("agents.row." + agent.id.uuidString)
        .contextMenu { agentActions(agent) }
        .draggable(dragCodec.encodeItem(agent.id.uuidString))
    }

    @ViewBuilder
    private func agentActions(_ agent: Agent) -> some View {
        Button(action: {
            selectedRow = .item(agent.id.uuidString)
            selectedAgentID = agent.id
        }) {
            Label(L.string("common.open"), systemImage: "pencil")
        }
        Button(action: { tryInChat(agent) }) {
            Label(L.string("agents.action.tryInChat"), systemImage: "bubble.left.and.bubble.right")
        }
        .disabled(!agent.isEnabled)
        Button(action: { duplicateAgent(agent) }) {
            Label(L.string("agents.action.duplicate"), systemImage: "doc.on.doc")
        }
        LogicalAssignCategoryMenu(
            tree: categoryTree,
            currentCategoryID: categoryTree.categoryID(for: agent.id),
            onSelect: { targetCategoryID in
                Task { await assignAgent(agent.id, to: targetCategoryID) }
            },
            onCreateNew: {
                categoryNamePrompt = LogicalCategoryNamePrompt(
                    mode: .createAndAssign(itemKeys: [agent.id.uuidString], displayLabel: agent.displayName)
                )
            }
        )
        Button(action: { toggleEnabled(agent) }) {
            Label(L.string(agent.isEnabled ? "agents.action.disable" : "agents.action.enable"),
                  systemImage: agent.isEnabled ? "pause.circle" : "play.circle")
        }
        Divider()
        Button(role: .destructive, action: { agentPendingDeletion = agent }) {
            Label(L.string("common.delete"), systemImage: "trash")
        }
    }

    // MARK: - Selection, Expand & Drag/Drop

    private func handleSelectionChange(_ value: LogicalTreeRowID?) {
        guard let value else { return }
        selectedRow = value
        if case .item(let raw) = value, let uuid = UUID(uuidString: raw) {
            selectedAgentID = uuid
        }
    }

    private func handleMoveCommand(_ direction: MoveCommandDirection) {
        guard !hasSearchQuery, listPresentation.viewMode == .tree, let selectedRow else { return }
        switch selectedRow {
        case .category(let id):
            if direction == .right { collapsedCategories.remove(id) }
            if direction == .left { collapsedCategories.insert(id) }
        case .uncategorized:
            if direction == .right { isUncategorizedCollapsed = false }
            if direction == .left { isUncategorizedCollapsed = true }
        case .monthHeader, .item:
            break
        }
    }

    private func toggleCategoryExpanded(_ id: UUID) {
        if collapsedCategories.contains(id) {
            collapsedCategories.remove(id)
        } else {
            collapsedCategories.insert(id)
        }
    }

    private func revealCategoryInTree(_ id: UUID) {
        for ancestor in categoryTree.ancestors(of: id) {
            collapsedCategories.remove(ancestor.id)
        }
    }

    private func revealAgentInTree(_ agentID: UUID) {
        if let catID = categoryTree.categoryID(for: agentID) {
            revealCategoryInTree(catID)
        } else {
            isUncategorizedCollapsed = false
        }
    }

    private func handleDrop(_ values: [String], ontoCategory targetCategoryID: UUID) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) {
                        await assignAgent(id, to: targetCategoryID)
                    }
                case .category(let sourceCategoryID):
                    guard sourceCategoryID != targetCategoryID else { continue }
                    do {
                        try await moveCategory(id: sourceCategoryID, toParent: targetCategoryID)
                    } catch {
                        errorMessage = LogicalCategoryErrorFormatter.describe(error)
                        showErrorAlert = true
                    }
                }
            }
        }
        return true
    }

    private func handleDropOntoUncategorized(_ values: [String]) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) {
                        await assignAgent(id, to: nil)
                    }
                case .category(let sourceCategoryID):
                    do {
                        try await moveCategory(id: sourceCategoryID, toParent: nil)
                    } catch {
                        errorMessage = LogicalCategoryErrorFormatter.describe(error)
                        showErrorAlert = true
                    }
                }
            }
        }
        return true
    }

    private func reloadCategoryPreferences() async {
        guard spaceScope.isCurrent, let preferences = spaceScope.makeProductPreferencesService() else { return }
        if let loadedTree = try? await preferences.categoryTree(for: .agents) {
            categoryTree = loadedTree
        }
        if let loadedPresentation = try? await preferences.listPresentation(for: .agents) {
            listPresentation = loadedPresentation
        }
    }

    private func toggleViewMode() {
        let next = CategoryListPresentation(viewMode: listPresentation.viewMode == .tree ? .flat : .tree)
        listPresentation = next
        Task {
            do {
                try await spaceScope.makeProductPreferencesService()?.saveListPresentation(next, for: .agents)
            } catch {
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                showErrorAlert = true
            }
        }
    }

    private func handleCategoryNameSubmit(prompt: LogicalCategoryNamePrompt, name: String) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw SpaceServiceError.encodingFailed
        }
        switch prompt.mode {
        case .createRoot:
            let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                _ = try tree.createCategory(name: name, parentId: nil)
            }
            categoryTree = updated
        case .createChild(let parentID, _):
            let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                _ = try tree.createCategory(name: name, parentId: parentID)
            }
            categoryTree = updated
            revealCategoryInTree(parentID)
        case .createAndAssign(let itemKeys, _):
            let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                let created = try tree.createCategory(name: name, parentId: nil)
                try tree.assignMany(itemKeys, to: created.id, for: .agents)
            }
            categoryTree = updated
            if let first = itemKeys.first, let id = UUID(uuidString: first) {
                revealAgentInTree(id)
            }
        case .rename(let categoryID, _):
            let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                try tree.renameCategory(id: categoryID, name: name)
            }
            categoryTree = updated
        }
    }

    private func moveCategory(id: UUID, toParent targetParent: UUID?) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw SpaceServiceError.encodingFailed
        }
        let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
            try tree.moveCategory(id: id, toParent: targetParent)
        }
        categoryTree = updated
        if let targetParent { revealCategoryInTree(targetParent) }
    }

    private func reorderCategory(id: UUID, earlier: Bool) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                    try tree.reorderCategory(id: id, earlier: earlier)
                }
                categoryTree = updated
            } catch {
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                showErrorAlert = true
            }
        }
    }

    private func deleteCategory(_ category: LogicalCategory) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                    try tree.deleteCategory(id: category.id)
                }
                categoryTree = updated
                if case .category(let selectedID) = selectedRow,
                   !updated.categories.contains(where: { $0.id == selectedID }) {
                    selectedRow = selectedAgentID.map { .item($0.uuidString) }
                }
            } catch {
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                showErrorAlert = true
            }
        }
    }

    private func assignAgent(_ agentID: UUID, to categoryID: UUID?, reportErrors: Bool = true) async {
        do {
            guard let preferences = spaceScope.makeProductPreferencesService() else { return }
            let updated = try await preferences.mutateCategoryTree(for: .agents) { tree in
                try tree.assign(agentID.uuidString, to: categoryID, for: .agents)
            }
            categoryTree = updated
            if let categoryID { revealCategoryInTree(categoryID) }
        } catch {
            if reportErrors {
                errorMessage = LogicalCategoryErrorFormatter.describe(error)
                showErrorAlert = true
            }
        }
    }

    // MARK: - Detail Column (右栏：基本信息 + 技能 统一编辑)

    @ViewBuilder
    private var detailColumn: some View {
        if let agent = selectedAgent {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(agent.icon)
                        .font(MeetTypography.control)
                    Text(agent.displayName)
                        .font(MeetTypography.sectionTitle)
                        .lineLimit(1)
                    Spacer()
                    if !agent.isEnabled {
                        StatusBadge(text: L.string("agents.disabled"), color: .secondary)
                    }
                    Button { duplicateAgent(agent) } label: {
                        Label(L.string("agents.action.duplicate"), systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button { tryInChat(agent) } label: {
                        Label(L.string("agents.action.tryInChat"), systemImage: "bubble.left.and.bubble.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!agent.isEnabled)
                }
                .padding(.horizontal, 12)
                .columnHeader()

                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        AgentInfoEditor(agent: agent, spaceScope: spaceScope, space: space) { updated in
                            save(updated)
                        }
                        .id(agent.id)

                        Divider()

                        AgentSkillsEditor(spaceScope: spaceScope, agent: agent, space: space) { mode, names in
                            saveSkillAccess(id: agent.id, mode: mode, names: names)
                        }
                        .id(agent.id)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Color(nsColor: .windowBackgroundColor))
        } else if isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(L.string(agents.isEmpty ? "agents.empty" : "library.select.agent"), systemImage: "person.2")
            } description: {
                Text(agents.isEmpty ? L.format("agents.empty.desc", L.dispatcherName()) : L.string("library.select.description"))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Actions

    private func load() async {
        defer { if !Task.isCancelled, spaceScope.isCurrent { isLoading = false } }
        let revision = dataRevision
        guard let service = spaceScope.makeAgentService() else {
            errorMessage = L.string("error.database")
            showErrorAlert = true
            return
        }
        do {
            let loaded = try await service.getAll()
            let preferences = spaceScope.makeProductPreferencesService()
            var loadedTree = (try? await preferences?.categoryTree(for: .agents)) ?? LogicalCategoryTree()
            let loadedPresentation = (try? await preferences?.listPresentation(for: .agents)) ?? CategoryListPresentation()
            let existingIDs = Set(loaded.map { $0.id.uuidString })
            if loadedTree.pruneMissing(existingKeys: existingIDs), let preferences {
                if let pruned = try? await preferences.mutateCategoryTree(for: .agents, { _ = $0.pruneMissing(existingKeys: existingIDs) }) {
                    loadedTree = pruned
                }
            }
            guard !Task.isCancelled, spaceScope.isCurrent,
                  pendingSkillSaves == 0, revision == dataRevision else { return }
            agents = loaded
            categoryTree = loadedTree
            listPresentation = loadedPresentation
            // 选中项被外部删除时回落到首个智体
            if selectedAgentID == nil || !agents.contains(where: { $0.id == selectedAgentID }) {
                selectedAgentID = agents.first?.id
                if let firstID = selectedAgentID {
                    selectedRow = .item(firstID.uuidString)
                }
            } else if selectedRow == nil, let selectedAgentID {
                selectedRow = .item(selectedAgentID.uuidString)
            }
        } catch {
            errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_load")
            showErrorAlert = true
        }
    }

    /// 新建智体：立即落库（默认名），选中后右栏直接编辑
    private func createAgent() {
        let targetCategory = activeSelectedCategoryID
        clearGlobalSearch()
        dataRevision += 1
        let agent = Agent(name: uniqueDefaultName(), isEnabled: false, skillAccessMode: .noSkills)
        Task {
            do {
                try await spaceScope.makeAgentService()?.save(agent)
                if let targetCategory {
                    await assignAgent(agent.id, to: targetCategory, reportErrors: false)
                }
                await load()
                revealAgentInTree(agent.id)
                selectedAgentID = agent.id
                selectedRow = .item(agent.id.uuidString)
            } catch {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
        }
    }

    /// 默认名去重：新智体 / 新智体 2 / 新智体 3 …
    private func uniqueDefaultName() -> String {
        let base = L.string("agents.default_name")
        guard agents.contains(where: { $0.name == base }) else { return base }
        var index = 2
        while agents.contains(where: { $0.name == "\(base) \(index)" }) {
            index += 1
        }
        return "\(base) \(index)"
    }

    private func save(_ agent: Agent) {
        dataRevision += 1
        Task {
            do {
                try await spaceScope.makeAgentService()?.updateInfo(agent)
                await load()
            } catch {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
        }
    }

    private func tryInChat(_ agent: Agent) {
        ProductRoute.post(.init(
            space: space,
            page: "chat",
            preselectedAgentID: agent.id,
            preselectedAgentName: agent.displayName,
            appendToActiveSession: true
        ))
    }

    private func importStarterTeam() {
        let originSpace = space
        clearGlobalSearch()
        dataRevision += 1
        Task {
            do {
                guard spaceScope.isCurrent, spaceScope.space == originSpace,
                      let service = spaceScope.makeAgentService() else { return }
                let existing = try await service.getAll()
                let existingNames = Set(existing.map(\.name))
                var firstCreatedID: UUID?
                for template in AgentStarterTemplate.starterTeam {
                    let localizedName = L.string(template.nameKey)
                    guard !existingNames.contains(localizedName) else { continue }
                    let agent = template.makeAgent(
                        localizedName: localizedName,
                        localizedDescription: L.string(template.descriptionKey)
                    )
                    try await service.save(agent)
                    if firstCreatedID == nil { firstCreatedID = agent.id }
                }
                guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == originSpace else { return }
                await load()
                if let firstCreatedID {
                    revealAgentInTree(firstCreatedID)
                    selectedAgentID = firstCreatedID
                    selectedRow = .item(firstCreatedID.uuidString)
                }
            } catch {
                guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == originSpace else { return }
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
        }
    }

    private func duplicateAgent(_ agent: Agent) {
        let inheritedCategory = categoryTree.categoryID(for: agent.id)
        clearGlobalSearch()
        dataRevision += 1
        let baseName = agent.name + " " + L.string("agents.copy_suffix")
        var uniqueName = baseName
        var index = 2
        while agents.contains(where: { $0.name == uniqueName }) {
            uniqueName = "\(baseName) \(index)"
            index += 1
        }
        var duplicated = Agent(
            name: uniqueName,
            nickname: agent.nickname,
            icon: agent.icon,
            description: agent.description,
            systemPrompt: agent.systemPrompt,
            personality: agent.personality,
            speakingStyle: agent.speakingStyle,
            modelName: agent.modelName,
            providerID: agent.providerID,
            knowledgeEnabled: agent.knowledgeEnabled,
            isEnabled: agent.isEnabled,
            skillNames: agent.skillNames,
            skillAccessMode: agent.skillAccessMode
        )
        duplicated.updatedAt = Date()
        let target = duplicated
        Task {
            do {
                try await spaceScope.makeAgentService()?.save(target)
                if let inheritedCategory {
                    await assignAgent(target.id, to: inheritedCategory, reportErrors: false)
                }
                await load()
                revealAgentInTree(target.id)
                selectedAgentID = target.id
                selectedRow = .item(target.id.uuidString)
            } catch {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
        }
    }

    private func toggleEnabled(_ agent: Agent) {
        var updated = agent
        updated.isEnabled.toggle()
        updated.updatedAt = Date()
        save(updated)
    }

    private func saveSkillAccess(id: UUID, mode: Agent.SkillAccessMode, names: [String]) {
        dataRevision += 1
        pendingSkillSaves += 1
        Task {
            do {
                guard let service = spaceScope.makeAgentService() else { throw SpaceServiceError.encodingFailed }
                try await service.updateSkillAccess(id: id, mode: mode, names: names)
            } catch {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
            pendingSkillSaves -= 1
            if pendingSkillSaves == 0 { await load() }
        }
    }

    private func delete(_ agent: Agent) {
        dataRevision += 1
        Task {
            do {
                try await spaceScope.makeAgentService()?.delete(id: agent.id)
                if let preferences = spaceScope.makeProductPreferencesService() {
                    _ = try? await preferences.mutateCategoryTree(for: .agents) {
                        _ = $0.removeAssignment(agent.id.uuidString)
                    }
                }
                if selectedAgentID == agent.id { selectedAgentID = nil }
                if selectedRow == .item(agent.id.uuidString) { selectedRow = nil }
                await load()
            } catch {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
                showErrorAlert = true
            }
        }
    }
}

// MARK: - Agent Info Editor (右栏 · 基本信息)

/// 基本信息编辑：名称（必填）、昵称（选填）、描述（必填）、简介（必填）、图标，
/// 另含模型覆盖 / 知识库开关 / 启用开关
struct AgentInfoEditor: View {
    let agent: Agent
    let spaceScope: SpaceScope
    let space: AppSpace
    let onSave: (Agent) -> Void

    @State private var name = ""
    @State private var nickname = ""
    @State private var icon = "🤖"
    @State private var description = ""
    @State private var intro = ""
    @State private var personality = ""
    @State private var speakingStyle = ""
    @State private var modelName = ""
    @State private var providerID = ""
    @State private var providers: [LLMProviderConfig] = []
    @State private var providerLoadFailed = false
    @AppStorage("agroom.chat.providerId") private var inheritedProviderID = ""
    @State private var knowledgeEnabled = true
    @State private var isEnabled = true

    // AI 人设生成：一句话需求 → 六字段草稿填充表单（用户审阅后手动保存）
    @State private var aiRequirement = ""
    @State private var isGeneratingPersona = false
    @State private var personaText = ""
    @State private var personaError: String?
    @State private var showPersonaError = false

    /// 图标下拉目录：按主题分类的常用 emoji（覆盖智体典型场景：助手/效率/知识/生活/情感等）
    static let emojiCatalog: [(category: String, emojis: [String])] = [
        ("助手", ["🤖", "🦾", "🧠", "👾", "🎧", "🗣️", "💬", "🔮"]),
        ("表情", ["😀", "😃", "😄", "😁", "🙂", "😊", "😍", "🤩", "😎", "🤓", "🧐", "🤔", "🤗", "🤭", "😴", "🥳", "😇", "🤠", "😌", "🙃"]),
        ("手势", ["👍", "👎", "👏", "🙌", "🤝", "✌️", "🤞", "👉", "💪", "🙏", "🫡", "🫶"]),
        ("爱心", ["❤️", "🧡", "💛", "💚", "💙", "💜", "🖤", "🤍", "💖", "💕", "❣️", "💝"]),
        ("动物", ["🐶", "🐱", "🐭", "🐹", "🐰", "🦊", "🐻", "🐼", "🐨", "🐯", "🦁", "🐮", "🐷", "🐸", "🐵", "🐔", "🐧", "🦄", "🐝", "🦋", "🐢", "🐙", "🦈", "🐬", "🐳"]),
        ("植物", ["🌱", "🌿", "🍀", "🌳", "🌸", "🌺", "🌻", "🌹", "🌵", "🍁"]),
        ("食物", ["🍎", "🍐", "🍊", "🍋", "🍌", "🍉", "🍇", "🍓", "🫐", "🍒", "🥑", "🌽", "🥕", "🍞", "🧀", "🍗", "🍜", "🍣", "🍩", "🍰", "☕", "🍵", "🧋", "🍺"]),
        ("活动", ["⚽", "🏀", "🏈", "⚾", "🎾", "🏐", "🏓", "🏸", "🥊", "🎯", "🎮", "🎲", "🎸", "🎹", "🎻", "🎨", "🎤", "🎧", "🏆", "🥇"]),
        ("旅行", ["🚗", "🚕", "🚌", "🚲", "✈️", "🚀", "⛵", "🚂", "🗺️", "🧭", "🏔️", "🌋", "🏖️", "🏕️"]),
        ("物品", ["⌚", "📱", "💻", "🖥️", "⌨️", "🖨️", "📷", "🎥", "📞", "🔋", "💡", "🔦", "🕯️", "🧲", "🔬", "🔭", "📡", "💊", "🔧", "🔨", "⚙️", "🧰", "🧲"]),
        ("符号", ["✅", "❌", "❓", "❗", "⭐", "🌟", "✨", "⚡", "🔥", "💧", "🌈", "☀️", "🌙", "⛅", "❄️", "🎉", "🎊", "🎁", "🏆", "🔒", "🔑", "♻️", "☮️"]),
        ("办公", ["📝", "📖", "📚", "📰", "🗂️", "📁", "📂", "📅", "📆", "📇", "📋", "📌", "📎", "🖇️", "✂️", "📏", "📐", "🔖", "🏷️", "💰", "💳", "🧾", "📊", "📈", "📉"])
    ]

    /// 必填校验：名称 / 描述 / 简介
    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !description.trimmingCharacters(in: .whitespaces).isEmpty
            && !intro.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L.string("agents.form.info"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                Button(L.string("common.save")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isValid)
            }

            aiPersonaSection
            fieldHelp("agents.role.help")

            fieldLabel("agents.form.name", required: true)
            TextField(L.string("agents.form.name"), text: $name)
                .textFieldStyle(.roundedBorder)

            fieldLabel("agents.form.nickname")
            TextField(L.string("agents.form.nickname.placeholder"), text: $nickname)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(L.string("agents.form.nickname"))
            fieldHelp("agents.form.nickname.help")

            fieldLabel("agents.form.description", required: true)
            TextField(L.string("agents.form.description"), text: $description, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
            fieldHelpText(L.format("agents.form.description.help", L.dispatcherName()))

            fieldLabel("agents.form.intro", required: true)
            TextEditor(text: $intro)
                .font(MeetTypography.listTitle)
                .accessibilityLabel(L.string("agents.form.intro"))
                .frame(minHeight: 140)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
            fieldHelp("agents.form.intro.help")

            // 人设只影响表达方式，保留任务指定的语言与输出格式。
            fieldLabel("agents.form.personality")
            Picker(selection: $personality) {
                Text(L.string("agents.form.personality.none")).tag("")
                ForEach(Agent.personalities, id: \.self) { option in
                    Text(option).tag(option)
                }
            } label: { Text(L.string("agents.form.personality")) }
            .labelsHidden()
            .pickerStyle(.menu)

            fieldLabel("agents.form.speakingStyle")
            Picker(selection: $speakingStyle) {
                Text(L.string("agents.form.personality.none")).tag("")
                ForEach(Agent.speakingStyles, id: \.self) { option in
                    Text(option).tag(option)
                }
            } label: { Text(L.string("agents.form.speakingStyle")) }
            .labelsHidden()
            .pickerStyle(.menu)
            fieldHelp("agents.form.persona.help")

            fieldLabel("agents.form.icon")
            // 图标只可下拉选择（不可自由输入）：分类 emoji 目录 + 当前值兜底（旧数据可能不在目录内）
            Picker(selection: $icon) {
                if !icon.isEmpty && !Self.emojiCatalog.flatMap(\.emojis).contains(icon) {
                    Text(icon).tag(icon)
                }
                ForEach(Self.emojiCatalog, id: \.category) { group in
                    Section(group.category) {
                        ForEach(group.emojis, id: \.self) { emoji in
                            Text(emoji).tag(emoji)
                        }
                    }
                }
            } label: { Text(L.string("agents.form.icon")) }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 120)

            Divider()

            fieldLabel("agents.form.provider")
            Picker(L.string("agents.form.provider"), selection: Binding(get: { providerID }, set: { providerID = $0; modelName = "" })) {
                Text(L.string("agents.model.inherit")).tag("")
                if !providerID.isEmpty, !providers.contains(where: { $0.id.uuidString == providerID }) {
                    Text(L.string("agents.model.unavailable")).tag(providerID)
                }
                ForEach(providers) { provider in
                    Text(provider.name + " · " + provider.model + (provider.isEnabled ? "" : " · " + L.string("agents.disabled")))
                        .tag(provider.id.uuidString).disabled(!provider.isEnabled)
                }
            }
            .labelsHidden()
            if providerLoadFailed || (!providerID.isEmpty && !providers.contains(where: { $0.id.uuidString == providerID && $0.isEnabled })) {
                Text(L.string("agents.model.unavailable.help")).font(MeetTypography.secondary).foregroundStyle(.orange)
            }
            fieldLabel("agents.form.model")
            HStack {
                TextField(L.string("agents.form.model.placeholder"), text: $modelName)
                    .textFieldStyle(.roundedBorder)
                Menu(L.string("agents.model.choose")) {
                    Button(L.string("agents.model.provider_default")) { modelName = "" }
                    ForEach(modelSuggestions, id: \.self) { model in Button(model) { modelName = model } }
                }
            }
            fieldHelp("agents.form.model.help")

            Toggle(L.string("agents.form.knowledge"), isOn: $knowledgeEnabled)
                .help(L.string("agents.form.knowledge.help"))

            Toggle(L.string("common.enabled"), isOn: $isEnabled)
        }
        .onAppear {
            name = agent.name
            nickname = agent.nickname
            icon = agent.icon
            description = agent.description
            intro = agent.systemPrompt
            personality = agent.personality
            speakingStyle = agent.speakingStyle
            modelName = agent.modelName
            providerID = agent.providerID?.uuidString ?? ""
            knowledgeEnabled = agent.knowledgeEnabled
            isEnabled = agent.isEnabled
        }
        .task {
            do { providers = try await spaceScope.providerService?.getAll() ?? []; providerLoadFailed = false }
            catch { providerLoadFailed = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderConfigService.configurationDidChange)) { _ in
            Task {
                do { providers = try await spaceScope.providerService?.getAll() ?? []; providerLoadFailed = false }
                catch { providerLoadFailed = true }
            }
        }
    }

    private var modelSuggestions: [String] {
        let enabled = providers.filter(\.isEnabled)
        let selected = providerID.isEmpty
            ? (enabled.first { $0.id.uuidString == inheritedProviderID } ?? enabled.first)
            : enabled.first { $0.id.uuidString == providerID }
        guard let selected else { return [] }
        return Array(Set(enabled.filter { $0.endpoint == selected.endpoint }
            .map(\.model).filter { !$0.isEmpty })).sorted()
    }

    // MARK: - AI Persona Generation（人设一键生成）

    /// AI 人设生成区：一句话需求 → 六字段草稿填充下方表单（不直接保存，用户审阅后手动保存）
    private var aiPersonaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(L.string("agents.form.ai.placeholder"), text: $aiRequirement, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...2)
                    .onSubmit { startAIGeneration() }
                    .disabled(isGeneratingPersona)
                Button {
                    startAIGeneration()
                } label: {
                    if isGeneratingPersona {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(L.string("agents.form.ai.generate"), systemImage: "sparkles")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isGeneratingPersona || aiRequirement.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if !personaText.isEmpty {
                ScrollView {
                    Text(personaText)
                        .font(MeetTypography.secondary.monospaced())
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxHeight: 120)
                .background(Color.secondary.opacity(0.06))
                .cornerRadius(6)
            }
            fieldHelp("agents.form.ai.help")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.05))
        .cornerRadius(8)
        .alert(L.string("common.error"), isPresented: $showPersonaError) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(personaError ?? "")
        }
    }

    /// 生成并填充表单字段（草稿只进表单，保存仍由用户确认）
    private func startAIGeneration() {
        let requirement = aiRequirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requirement.isEmpty, !isGeneratingPersona else { return }
        isGeneratingPersona = true
        personaText = ""
        Task { @MainActor in
            do {
                guard let provider = try await spaceScope.makeActiveProvider(source: "agent-design") else {
                    throw LLMError.providerUnavailable
                }
                let draft = try await AgentGenerator(provider: provider).generate(requirement: requirement) { delta in
                    Task { @MainActor in personaText += delta }
                }
                // 填充表单（草稿可继续手改；性格/风格未命中枚举时保持"未设置"）
                name = draft.name
                nickname = draft.nickname
                icon = draft.icon
                personality = draft.personality
                speakingStyle = draft.speakingStyle
                description = String(draft.systemPrompt.prefix(200))
                intro = draft.systemPrompt
            } catch {
                personaError = L.actionableError(error, fallbackKey: "error.actionable.agents_generate")
                showPersonaError = true
            }
            isGeneratingPersona = false
        }
    }

    // MARK: - Field Helpers

    private func fieldLabel(_ key: String, required: Bool = false) -> some View {
        HStack(spacing: 4) {
            Text(L.string(key))
                .font(MeetTypography.control)
                .fontWeight(.medium)
            if required {
                Text(L.string("agents.required"))
                    .font(MeetTypography.secondary)
                    .foregroundStyle(Color(nsColor: .labelColor).opacity(0.72))
            }
        }
    }

    private func fieldHelp(_ key: String) -> some View {
        fieldHelpText(L.string(key))
    }

    private func fieldHelpText(_ text: String) -> some View {
        Text(text)
            .font(MeetTypography.secondary)
            .foregroundStyle(Color(nsColor: .labelColor).opacity(0.72))
    }

    private func save() {
        guard isValid else { return }
        var updated = agent
        updated.name = name.trimmingCharacters(in: .whitespaces)
        updated.nickname = nickname.trimmingCharacters(in: .whitespaces)
        updated.icon = icon.isEmpty ? "🤖" : icon
        updated.description = description
        updated.systemPrompt = intro
        updated.personality = personality
        updated.speakingStyle = speakingStyle
        updated.modelName = modelName.trimmingCharacters(in: .whitespaces)
        updated.providerID = UUID(uuidString: providerID)
        updated.knowledgeEnabled = knowledgeEnabled
        updated.isEnabled = isEnabled
        updated.updatedAt = Date()
        onSave(updated)
    }
}

// MARK: - Agent Skills Editor (右栏 · 技能)

/// 技能挂载编辑：勾选技能库中的技能挂载给智体。
/// 全部、指定和不使用技能分别表达；空勾选不扩大能力。
/// 勾选变更即时保存。
struct AgentSkillsEditor: View {
    let spaceScope: SpaceScope
    let agent: Agent
    let space: AppSpace
    let onSave: (Agent.SkillAccessMode, [String]) -> Void

    @State private var skills: [Skill] = []
    @State private var skillCategoryTree = SkillCategoryTree()
    @State private var collapsedCategories: Set<UUID> = []
    @State private var isUncategorizedCollapsed = false
    @State private var filterText = ""
    @State private var mounted: Set<String> = []
    @State private var mode: Agent.SkillAccessMode = .noSkills
    @State private var submittedMode: Agent.SkillAccessMode?
    @State private var submittedNames: Set<String> = []

    private var skillGroups: [(id: String, categoryID: UUID?, title: String, depth: Int, skills: [Skill])] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingSkills = query.isEmpty ? skills : skills.filter { skill in
            if skill.name.localizedCaseInsensitiveContains(query)
                || skill.alias.localizedCaseInsensitiveContains(query)
                || skill.description.localizedCaseInsensitiveContains(query) {
                return true
            }
            if let catID = skillCategoryTree.categoryID(for: skill.name),
               skillCategoryTree.breadcrumb(of: catID).localizedCaseInsensitiveContains(query) {
                return true
            }
            return false
        }
        if skillCategoryTree.categories.isEmpty {
            return matchingSkills.isEmpty ? [] : [("all", nil, "", 0, matchingSkills)]
        }
        let byID = skillCategoryTree.categoriesByID()
        var direct: [UUID: [Skill]] = [:]
        var uncategorized: [Skill] = []
        for skill in matchingSkills {
            if let catID = skillCategoryTree.categoryID(for: skill.name), byID[catID] != nil {
                direct[catID, default: []].append(skill)
            } else {
                uncategorized.append(skill)
            }
        }
        var groups: [(String, UUID?, String, Int, [Skill])] = []
        for entry in skillCategoryTree.orderedEntries() {
            let bucket = direct[entry.category.id] ?? []
            guard !bucket.isEmpty else { continue }
            groups.append((
                entry.category.id.uuidString,
                entry.category.id,
                skillCategoryTree.breadcrumb(of: entry.category.id),
                entry.depth,
                bucket
            ))
        }
        if !uncategorized.isEmpty {
            groups.append(("uncategorized", nil, L.string("skills.category.uncategorized"), 0, uncategorized))
        }
        return groups
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L.string("agents.tab.skills"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                Text(mode == .all
                    ? L.string("agents.skills.all_available")
                    : mode == .noSkills ? L.string("agents.skills.scope.none")
                    : L.format("agents.skills.mounted_count", mounted.count))
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.tertiary)
            }

            Picker(L.string("agents.skills.scope"), selection: $mode) {
                Text(L.string("agents.skills.scope.none")).tag(Agent.SkillAccessMode.noSkills)
                Text(L.string("agents.skills.scope.selected")).tag(Agent.SkillAccessMode.selected)
                Text(L.string("agents.skills.scope.all")).tag(Agent.SkillAccessMode.all)
            }
            .onChange(of: mode) { _, _ in saveSelection() }

            Text(L.string("agents.skills.hint"))
                .font(MeetTypography.secondary)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if skills.isEmpty {
                Text(L.string("agents.skills.empty"))
                    .font(MeetTypography.control)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
            } else if mode == .selected {
                if !skillCategoryTree.categories.isEmpty || skills.count > 8 {
                    TextField(L.string("agents.skills.filter_placeholder"), text: $filterText)
                        .textFieldStyle(.roundedBorder)
                        .font(MeetTypography.control)
                }
                let groups = skillGroups
                if groups.isEmpty {
                    Text(L.string("search.no_match"))
                        .font(MeetTypography.secondary)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else if skillCategoryTree.categories.isEmpty {
                    VStack(spacing: 2) {
                        ForEach(groups[0].skills) { skill in
                            skillRow(skill)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        let isFiltering = !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ForEach(groups, id: \.id) { group in
                            let isCollapsed: Bool = {
                                if isFiltering { return false }
                                if let catID = group.categoryID { return collapsedCategories.contains(catID) }
                                return isUncategorizedCollapsed
                            }()
                            let groupNames = Set(group.skills.map(\.name))
                            let allSelected = !groupNames.isEmpty && groupNames.isSubset(of: mounted)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Button {
                                        if let catID = group.categoryID {
                                            if collapsedCategories.contains(catID) { collapsedCategories.remove(catID) }
                                            else { collapsedCategories.insert(catID) }
                                        } else {
                                            isUncategorizedCollapsed.toggle()
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                                .meetIcon(.micro, weight: .semibold)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 12)
                                            Image(systemName: group.categoryID == nil ? "tray" : "folder.fill")
                                                .meetIcon(.inline)
                                                .foregroundStyle(group.categoryID == nil ? Color.secondary : MeetStatusColor.resource)
                                            Text(group.title)
                                                .font(MeetTypography.control.weight(.medium))
                                                .lineLimit(1)
                                            Text("(\(group.skills.count))")
                                                .font(MeetTypography.secondary)
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Spacer(minLength: 4)

                                    Button(L.string(allSelected ? "agents.skills.deselect_category" : "agents.skills.select_category")) {
                                        if allSelected {
                                            mounted.subtract(groupNames)
                                        } else {
                                            mounted.formUnion(groupNames)
                                        }
                                        saveSelection()
                                    }
                                    .buttonStyle(.borderless)
                                    .font(MeetTypography.secondary)
                                    .foregroundStyle(Color.accentColor)
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 4)

                                if !isCollapsed {
                                    ForEach(group.skills) { skill in
                                        skillRow(skill)
                                            .padding(.leading, 14)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: agent.id) {
            if let store = spaceScope.makeSkillStore() {
                skills = (try? store.list()) ?? []
            }
            if let prefs = spaceScope.makeProductPreferencesService(),
               let tree = try? await prefs.skillCategoryTree() {
                skillCategoryTree = tree
            }
            mounted = Set(agent.skillNames)
            mode = agent.skillAccessMode
            submittedMode = mode
            submittedNames = mounted
        }
        .onChange(of: agent) { _, updated in
            mounted = Set(updated.skillNames)
            mode = updated.skillAccessMode
            submittedMode = mode
            submittedNames = mounted
        }
    }

    private func skillRow(_ skill: Skill) -> some View {
        let isMounted = mounted.contains(skill.name)
        return HStack(spacing: 10) {
            Image(systemName: isMounted ? "checkmark.circle.fill" : "circle")
                .meetIcon(.control)
                .foregroundStyle(isMounted ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(skill.displayName)
                        .font(MeetTypography.control)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if !skill.isEnabled {
                        StatusBadge(text: L.string("agents.disabled"), color: .secondary)
                    }
                }
                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                        .lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isMounted ? Color.accentColor.opacity(0.08) : Color.clear)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isMounted ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction { toggle(skill) }
        .onTapGesture { toggle(skill) }
    }

    /// 勾选/取消挂载：即时保存到智体
    private func toggle(_ skill: Skill) {
        if mounted.contains(skill.name) {
            mounted.remove(skill.name)
        } else {
            mounted.insert(skill.name)
        }
        saveSelection()
    }

    private func saveSelection() {
        let names = mounted.sorted()
        // 对照最近一次提交，快速改回原值时也必须覆盖仍在保存的中间选择。
        guard mode != submittedMode || mounted != submittedNames else { return }
        submittedMode = mode
        submittedNames = mounted
        onSave(mode, names)
    }
}
