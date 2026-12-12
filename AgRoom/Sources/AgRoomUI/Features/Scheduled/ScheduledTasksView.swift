import SwiftUI
import AppKit
import AgRoomCore

// MARK: - Scheduled Tasks View

/// 定时任务页：左侧任务定义，右侧触发信息、指令、运行记录与手动操作。
/// P0a 只支持只读 Agent 任务；没有运行数据时展示真实空态。
@MainActor
public struct ScheduledTasksView: View {
    let spaceScope: SpaceScope
    private let space: AppSpace
    private let source: ProductRoute?
    private let observeHostServices: Bool

    @Environment(\.globalSearchText) private var searchText
    @Environment(\.clearGlobalSearch) private var clearGlobalSearch
    @AppStorage(DispatcherSettings.scheduledTasksEnabledKey) private var scheduledEnabled = false
    @State private var center = ScheduledTaskCenter.shared
    @State private var tasks: [ScheduledTask] = []
    @State private var categoryTree = LogicalCategoryTree()
    @State private var listPresentation = CategoryListPresentation()
    @State private var collapsedCategories: Set<UUID> = []
    @State private var isUncategorizedCollapsed = false
    @State private var selectedRow: LogicalTreeRowID?
    @State private var categoryNamePrompt: LogicalCategoryNamePrompt?
    @State private var categoryMoveRequest: LogicalCategoryMoveRequest?
    @State private var categoryPendingDeletion: LogicalCategory?
    @State private var dropTargetRow: LogicalTreeRowID?
    @State private var selectedTaskID: UUID?

    private var dragCodec: LogicalCategoryDragCodec {
        LogicalCategoryDragCodec(domain: .scheduled, space: space)
    }
    @State private var runs: [ScheduledRun] = []
    @State private var expandedRunIDs: Set<UUID> = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var editorRequest: EditorRequest?
    @State private var taskPendingDeletion: ScheduledTask?
    @State private var isDeleting = false
    @State private var isBuildingDigest = false
    @State private var modelPrice: ProductModelPrice?
    @State private var modelPrices: [ProductModelPrice] = []
    @State private var agents: [Agent] = []
    @State private var providers: [LLMProviderConfig] = []
    private static let listWidthKey = "scheduled.layout.listWidth"
    private static let listWidthRange: ClosedRange<Double> = 240...440
    @State private var listWidth: Double = SplitColumnWidth.snapshot(
        key: "scheduled.layout.listWidth", defaultValue: 300, range: 240...440
    )

    private struct EditorRequest: Identifiable {
        let id: UUID
        let task: ScheduledTask
        let isNew: Bool
    }

    private enum UIError: Error {
        case databaseUnavailable
        case notFound
    }

    public init(hub: Hub) {
        self.init(spaceScope: hub.scope(for: hub.spaceStore.current))
    }

    public init(spaceScope: SpaceScope) {
        self.init(spaceScope: spaceScope, source: nil)
    }

    init(spaceScope: SpaceScope, source: ProductRoute?, observeHostServices: Bool = true, center: ScheduledTaskCenter = .shared) {
        self.spaceScope = spaceScope; self.space = spaceScope.space
        self.source = source?.space == spaceScope.selectedSpace ? source : nil
        self.observeHostServices = observeHostServices
        self._center = State(initialValue: center)
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !scheduledEnabled {
                disabledBanner
                Divider()
            }
            GeometryReader { geometry in
                let widths = SplitWidths.resolve(
                    available: Double(geometry.size.width),
                    dividers: 1,
                    columns: [
                        .init(width: listWidth, range: Self.listWidthRange),
                        .init(width: 0, range: 360...(.infinity), flexible: true)
                    ]
                )
                HStack(spacing: 0) {
                    listColumn
                        .frame(width: CGFloat(widths[0]))
                        .background(Color(nsColor: .windowBackgroundColor))
                    SplitDivider(
                        columnWidth: $listWidth,
                        range: Self.listWidthRange,
                        persistKey: Self.listWidthKey,
                        direction: 1
                    )
                    detailColumn
                        .frame(width: CGFloat(widths[1]))
                        .frame(maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))
                }
            }
        }
        .task(id: source?.id) {
            if let requested = source?.taskID { selectedTaskID = requested }
            await load()
            if !Task.isCancelled, let requested = source?.taskID {
                if tasks.contains(where: { $0.id == requested }) {
                    revealTaskInTree(requested)
                    selectedTaskID = requested
                    selectedRow = .item(requested.uuidString)
                    if let runID = source?.runID { expandedRunIDs.insert(runID) }
                    await loadRuns()
                } else { selectedTaskID = nil; show(L.string("product.tasks.source_unavailable")) }
            }
            if !Task.isCancelled, spaceScope.isCurrent, let draft = source?.scheduledDraft, draft.space == space {
                if tasks.contains(where: { $0.id == draft.task.id }) { selectedTaskID = draft.task.id; await loadRuns() }
                else { editorRequest = EditorRequest(id: draft.task.id, task: draft.task, isNew: true) }
            }
            if observeHostServices { center.refreshNow() }
        }
        .task(id: selectedTaskID) {
            await loadRuns()
        }
        .onChange(of: center.revision) { _, _ in
            Task { await load() }
        }
        .onChange(of: scheduledEnabled) { _, value in
            if observeHostServices { center.schedulingSettingChanged(to: value) }
            Task { await load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task { await reloadCategoryPreferences() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderConfigService.configurationDidChange)) { _ in
            Task { await load() }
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
                    itemPluralKey: "nav.scheduled"
                ))
            }
        }
        .sheet(item: $editorRequest) { request in
            ScheduledTaskEditor(
                original: request.task,
                isNew: request.isNew, space: space, masterEnabled: scheduledEnabled, price: modelPrice,
                agents: agents, providers: providers, prices: modelPrices,
                isCurrent: { spaceScope.isCurrent },
                onEnableMaster: { scheduledEnabled = true },
                onSave: { task in try await save(task, isNew: request.isNew) }
            )
        }
        .confirmationDialog(
            L.string("scheduled.delete_confirm.title"),
            isPresented: Binding(
                get: { taskPendingDeletion != nil },
                set: { if !$0 { taskPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let task = taskPendingDeletion { delete(task) }
                taskPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            if let task = taskPendingDeletion {
                Text(L.format("scheduled.delete_confirm.message", task.name))
            }
        }
        .alert(L.string("common.error"), isPresented: $showError) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - List

    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var activeSelectedCategoryID: UUID? {
        if case .category(let id) = selectedRow { return id }
        return nil
    }

    private func taskMatchesQuery(_ task: ScheduledTask, _ query: String) -> Bool {
        task.name.localizedCaseInsensitiveContains(query)
            || task.prompt.localizedCaseInsensitiveContains(query)
    }

    private func compareTasks(_ lhs: ScheduledTask, _ rhs: ScheduledTask) -> Bool {
        if lhs.enabled != rhs.enabled { return lhs.enabled }
        let cmp = lhs.name.localizedStandardCompare(rhs.name)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private var visibleRows: [LogicalTreeRow<ScheduledTask>] {
        switch listPresentation.viewMode {
        case .tree:
            return categoryTree.visibleRows(
                items: tasks,
                itemKey: { $0.id.uuidString },
                collapsedCategories: collapsedCategories,
                isUncategorizedCollapsed: isUncategorizedCollapsed,
                searchQuery: searchText,
                matchesSearch: taskMatchesQuery,
                sort: compareTasks
            )
        case .flat:
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = query.isEmpty
                ? tasks
                : tasks.filter { task in
                    if taskMatchesQuery(task, query) { return true }
                    if let catID = categoryTree.categoryID(for: task.id),
                       categoryTree.breadcrumb(of: catID).localizedCaseInsensitiveContains(query) {
                        return true
                    }
                    return false
                }
            return base.sorted(by: compareTasks).map {
                LogicalTreeRow(id: .item($0.id.uuidString), depth: 0, kind: .item($0))
            }
        }
    }

    private var listColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L.string("nav.scheduled"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                if !recentSucceededTasks.isEmpty {
                    Button {
                        Task { await openDailyDigestInChat() }
                    } label: {
                        if isBuildingDigest {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(L.string("scheduled.digest.label"), systemImage: "newspaper")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(L.format("scheduled.digest.help", recentSucceededTasks.count))
                    .disabled(isBuildingDigest)
                }
                Button {
                    categoryNamePrompt = LogicalCategoryNamePrompt(mode: .createRoot)
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.plain)
                .help(L.string("skills.category.new"))
                .accessibilityIdentifier("scheduled.category.new")

                Button {
                    toggleViewMode()
                } label: {
                    Image(systemName: listPresentation.viewMode == .tree ? "list.bullet" : "list.bullet.indent")
                }
                .buttonStyle(.plain)
                .help(L.string(listPresentation.viewMode == .tree ? "skills.view.switch_flat" : "skills.view.switch_tree"))
                .accessibilityIdentifier("scheduled.view.toggle")

                Button {
                    newTask()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help(L.string("scheduled.new"))
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help(L.string("scheduled.refresh"))
                .disabled(isLoading)
            }
            .padding(.horizontal, 12)
            .columnHeader()

            Divider()

            let rows = visibleRows
            let showsEmptyLibrary = !hasSearchQuery && tasks.isEmpty && (listPresentation.viewMode == .flat || categoryTree.categories.isEmpty)
            let showsNoMatch = hasSearchQuery && rows.isEmpty

            if showsEmptyLibrary {
                emptyState
            } else if showsNoMatch {
                ContentUnavailableView {
                    Label(L.string("search.no_match"), systemImage: "magnifyingglass")
                        .font(MeetTypography.sectionTitle)
                } description: {
                    Text(L.string("search.no_match.description"))
                } actions: {
                    Button(L.string("search.clear"), action: clearGlobalSearch)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: Binding(get: { selectedRow }, set: { value in
                    handleSelectionChange(value)
                })) {
                    ForEach(rows) { treeRow in
                        switch treeRow.kind {
                        case .category(let category, let itemCount, let isExpanded, let hasChildren):
                            scheduledCategoryRow(
                                category,
                                itemCount: itemCount,
                                isExpanded: isExpanded,
                                hasChildren: hasChildren,
                                depth: treeRow.depth
                            )
                            .tag(treeRow.id)
                            .listRowSeparator(.hidden)
                        case .uncategorized(let itemCount, let isExpanded):
                            scheduledUncategorizedRow(itemCount: itemCount, isExpanded: isExpanded)
                                .tag(treeRow.id)
                                .listRowSeparator(.hidden)
                        case .monthHeader:
                            EmptyView()
                        case .item(let task):
                            taskRow(task, depth: treeRow.depth)
                                .tag(treeRow.id)
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .onMoveCommand { direction in
                    handleMoveCommand(direction)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func scheduledCategoryRow(
        _ category: LogicalCategory,
        itemCount: Int,
        isExpanded: Bool,
        hasChildren: Bool,
        depth: Int
    ) -> some View {
        let rowID = LogicalTreeRowID.category(category.id)
        let descendants = categoryTree.descendantIDs(of: category.id)
        let tasksInCategory = tasks.filter { task in
            guard let assigned = categoryTree.categoryID(for: task.id) else { return false }
            return descendants.contains(assigned)
        }
        return LogicalCategoryRowView(
            category: category,
            itemCount: itemCount,
            isExpanded: isExpanded,
            hasChildren: hasChildren,
            depth: depth,
            isFiltered: hasSearchQuery,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "scheduled",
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
                    onDelete: { categoryPendingDeletion = category },
                    extraActions: {
                        if !tasksInCategory.isEmpty {
                            Divider()
                            Button {
                                setCategoryTasksEnabled(tasksInCategory, enabled: true)
                            } label: {
                                Label(L.string("scheduled.category.enable_all"), systemImage: "play.circle")
                            }
                            .disabled(tasksInCategory.allSatisfy(\.enabled))

                            Button {
                                setCategoryTasksEnabled(tasksInCategory, enabled: false)
                            } label: {
                                Label(L.string("scheduled.category.disable_all"), systemImage: "pause.circle")
                            }
                            .disabled(tasksInCategory.allSatisfy { !$0.enabled })
                        }
                    }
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

    private func scheduledUncategorizedRow(itemCount: Int, isExpanded: Bool) -> some View {
        let rowID = LogicalTreeRowID.uncategorized
        return LogicalUncategorizedRowView(
            itemCount: itemCount,
            isExpanded: isExpanded,
            isFiltered: hasSearchQuery,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "scheduled",
            onToggleExpand: { isUncategorizedCollapsed.toggle() }
        )
        .dropDestination(for: String.self) { values, _ in
            handleDropOntoUncategorized(values)
        } isTargeted: { targeted in
            if targeted { dropTargetRow = rowID }
            else if dropTargetRow == rowID { dropTargetRow = nil }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            ContentUnavailableView {
                Label(L.string("scheduled.empty"), systemImage: "calendar.badge.clock")
            } description: {
                Text(L.string("scheduled.empty.desc"))
            }
            Button(L.string("scheduled.new")) {
                newTask()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func taskRow(_ task: ScheduledTask, depth: Int = 0) -> some View {
        let categoryBreadcrumb: String? = if listPresentation.viewMode == .flat,
                                             let catID = categoryTree.categoryID(for: task.id) {
            categoryTree.breadcrumb(of: catID)
        } else {
            nil
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle()
                    .fill(task.enabled ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 6, height: 6)
                Text(task.name)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Text(scheduleSummary(task.schedule))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 6) {
                if let next = task.nextFireAt, task.enabled {
                    Text(L.format("scheduled.next_short", next.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if !task.enabled {
                    Text(L.string("scheduled.disabled"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let categoryBreadcrumb {
                    Label(categoryBreadcrumb, systemImage: "folder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if center.activeTaskIDs(in: space).contains(task.id) {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
        }
        .padding(.leading, CGFloat(depth) * 14)
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .draggable(dragCodec.encodeItem(task.id.uuidString))
        .contextMenu {
            Button(L.string("scheduled.run_now")) { runNow(task) }
                .disabled(!scheduledEnabled || center.isRunning(taskID: task.id, space: space))
            Button(L.string("common.edit")) { edit(task) }
            LogicalAssignCategoryMenu(
                tree: categoryTree,
                currentCategoryID: categoryTree.categoryID(for: task.id),
                onSelect: { target in
                    Task { await assignTask(task.id, to: target) }
                },
                onCreateNew: {
                    categoryNamePrompt = LogicalCategoryNamePrompt(
                        mode: .createAndAssign(itemKeys: [task.id.uuidString], displayLabel: task.name)
                    )
                }
            )
            Divider()
            Button(L.string("common.delete"), role: .destructive) {
                taskPendingDeletion = task
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailColumn: some View {
        if let task = selectedTask {
            taskDetail(task)
        } else {
            ContentUnavailableView {
                Label(L.string("scheduled.empty"), systemImage: "calendar.badge.clock")
            } description: {
                Text(L.string("scheduled.empty.desc"))
            }
        }
    }

    private var selectedTask: ScheduledTask? {
        guard let selectedTaskID else { return nil }
        return tasks.first { $0.id == selectedTaskID }
    }

    private func taskDetail(_ task: ScheduledTask) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(task)
                    promptCard(task)
                    historyCard
                }
                .padding(20)
                .frame(maxWidth: 1_040, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: "\(source?.id.uuidString ?? ""):\(runs.contains { $0.id == source?.runID })") {
                guard let id = source?.runID, source?.taskID == task.id, runs.contains(where: { $0.id == id }) else { return }
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo(id, anchor: .top)
            }
        }
    }

    private func header(_ task: ScheduledTask) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.name)
                        .font(.title3.weight(.semibold))
                        .textSelection(.enabled)
                    Text(scheduleSummary(task.schedule))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Toggle(L.string("scheduled.enabled"), isOn: Binding(
                    get: { task.enabled },
                    set: { updateEnabled(task, enabled: $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(isDeleting)
            }

            HStack(spacing: 8) {
                StatusBadge(
                    text: lastRunText(task),
                    color: statusColor(task.lastRunStatus)
                )
                if center.activeTaskIDs(in: space).contains(task.id) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L.string("scheduled.running"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if center.hasPendingResult(taskID: task.id, space: space) {
                    Button(L.string("scheduled.result.retry_save")) { Task { await center.retrySaving(taskID: task.id, space: space); await load() } }
                        .disabled(center.isSavingResult(taskID: task.id, space: space))
                } else if center.activeTaskIDs(in: space).contains(task.id) {
                    Button(L.string("scheduled.stop")) {
                        center.cancel(taskID: task.id, space: space)
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button {
                        runNow(task)
                    } label: {
                        Label(L.string("scheduled.run_now"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!scheduledEnabled || !task.isProfileSupported)
                }
                Button(L.string("common.edit")) { edit(task) }
                    .buttonStyle(.bordered)
                Button(L.string("common.delete"), role: .destructive) {
                    taskPendingDeletion = task
                }
                .buttonStyle(.bordered)
                .disabled(isDeleting)
            }

            HStack(spacing: 16) {
                Label(
                    L.format("scheduled.next_run_value", nextRunText(task)),
                    systemImage: "calendar.badge.clock"
                )
                Label(
                    L.format("scheduled.last_run_value", lastRunValue(task)),
                    systemImage: "clock.arrow.circlepath"
                )
                Label(task.schedule.timeZoneIdentifier, systemImage: "globe")
                Label(
                    L.format(
                        "scheduled.capability.summary",
                        task.effectiveOptions.budget.maxSteps,
                        task.effectiveOptions.budget.maxOutputTokens,
                        task.effectiveOptions.budget.seconds
                    ),
                    systemImage: "lock.shield"
                )
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            let execution = ScheduledExecutionDisplay.resolve(
                options: task.effectiveOptions,
                agents: agents,
                providers: providers,
                defaultProviderID: ProviderConfigService.defaultProviderID
            )
            HStack(spacing: 16) {
                Label(
                    L.format("scheduled.execution.agent.summary", execution.agentLabel),
                    systemImage: execution.agentUnavailable ? "exclamationmark.triangle" : "person.crop.circle"
                )
                .foregroundStyle(execution.agentUnavailable ? Color.orange : Color.secondary)
                Label(
                    L.format("scheduled.execution.model.summary", execution.modelLabel),
                    systemImage: execution.modelUnavailable ? "exclamationmark.triangle" : "cpu"
                )
                .foregroundStyle(execution.modelUnavailable ? Color.orange : Color.secondary)
                Spacer(minLength: 0)
            }
            .font(.caption)

            Text(L.format("scheduled.budget.summary", task.effectiveOptions.budget.maxTokens,
                task.effectiveOptions.budget.maxToolCalls, task.effectiveOptions.budget.seconds)).font(.caption)
            if task.effectiveOptions.notifyOnlyOnChange { Text(L.string("scheduled.comparison.policy")).font(.caption).foregroundStyle(.secondary) }
            if center.hasPendingResult(taskID: task.id, space: space) { Text(L.string("scheduled.result.unsaved")).font(.caption).foregroundStyle(.orange) }
            Text(L.string("scheduled.misfire.help")).font(.caption).foregroundStyle(.secondary)
            Text(L.string("scheduled.app_running_note"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(16)
        .meetCard()
    }

    private func promptCard(_ task: ScheduledTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.string("scheduled.prompt"))
                .font(.headline)
            Text(task.prompt)
                .font(.system(size: 13))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L.string("scheduled.history"))
                    .font(.headline)
                Spacer(minLength: 0)
                Button {
                    Task { await loadRuns() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help(L.string("scheduled.refresh"))
            }
            if runs.isEmpty {
                Text(L.string("scheduled.history.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(runs) { run in
                    runRow(run)
                        .id(run.id)
                    if run.id != runs.last?.id { Divider() }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    private func runRow(_ run: ScheduledRun) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expandedRunIDs.contains(run.id) }, set: { expanded in
            if expanded { expandedRunIDs.insert(run.id) } else { expandedRunIDs.remove(run.id) }
        })) {
            VStack(alignment: .leading, spacing: 8) {
                if let summary = run.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let output = run.outputText, !output.isEmpty {
                    if let previous = previousOutput(before: run), previous != output {
                        DisclosureGroup(L.string("scheduled.diff.title")) {
                            ScrollView {
                                DiffTextView(diff: Self.lineDiff(previous: previous, current: output))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 240)
                            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .font(.caption)
                    }
                    MarkdownView(text: output, documentID: run.id.uuidString, sourceContext: .scoped(to: space))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let error = run.errorText, !error.isEmpty {
                    Text(ScheduledResultText.error(run) ?? error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                if !run.toolNames.isEmpty {
                    Text(run.toolNames.joined(separator: ", "))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                ScheduledRunInfoView(spaceScope: spaceScope, space: space, run: run)
                if run.experience?.notificationState?.canRetry == true || center.hasPendingNotificationReceipt(runID: run.id, space: space) {
                    Button(L.string(center.hasPendingNotificationReceipt(runID: run.id, space: space)
                        ? "scheduled.notification.retry_save" : "scheduled.notification.retry")) {
                        Task {
                            guard spaceScope.isCurrent else { return }
                            await center.retryNotification(runID: run.id, space: space)
                            await load()
                        }
                    }
                    .disabled(center.isSubmittingNotification(runID: run.id, space: space))
                }
                if run.isTerminal, !(run.outputText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScheduledResultActionsView(spaceScope: spaceScope, space: space, run: run, onDraftReference: { prompt, reference in
                        ProductRoute.open(space: space, page: "chat", draft: prompt, references: [reference], appendToActiveSession: true)
                    }).id(run.id)
                }
            }
            .padding(.top, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack(spacing: 8) {
                StatusBadge(text: runStatusText(run.status), color: statusColor(run.status))
                if run.isTerminal {
                    Text(ScheduledResultText.notification(run)).font(.caption2).foregroundStyle(.secondary)
                }
                Text(triggerText(run.trigger))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let started = run.startedAt {
                    Text(started.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 0)
                if let duration = run.durationMs {
                    Text(String(format: "%.1fs", Double(duration) / 1000))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// 查找当前运行之前最近一次带有效正文的历史运行，用于变化对比。
    private func previousOutput(before run: ScheduledRun) -> String? {
        guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return nil }
        for candidate in runs[(index + 1)...] {
            if let text = candidate.outputText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return candidate.outputText
            }
        }
        return nil
    }

    /// 基于 CollectionDifference 生成简洁行级 unified diff（复用 DiffTextView 渲染）。
    static func lineDiff(previous: String, current: String) -> String {
        let oldLines = previous.components(separatedBy: .newlines)
        let newLines = current.components(separatedBy: .newlines)
        let diff = newLines.difference(from: oldLines)
        var removed = Set<Int>()
        var inserted: [Int: String] = [:]
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, let element, _): inserted[offset] = element
            }
        }
        var lines: [String] = []
        var oldIndex = 0
        var newIndex = 0
        while oldIndex < oldLines.count || newIndex < newLines.count {
            if removed.contains(oldIndex) {
                lines.append("- " + oldLines[oldIndex])
                oldIndex += 1
            } else if let added = inserted[newIndex] {
                lines.append("+ " + added)
                newIndex += 1
            } else {
                if oldIndex < oldLines.count {
                    lines.append("  " + oldLines[oldIndex])
                }
                oldIndex += 1
                newIndex += 1
            }
        }
        return lines.prefix(400).joined(separator: "\n")
    }

    private var disabledBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundStyle(.orange)
            Text(L.string("scheduled.disabled.banner"))
                .font(.caption)
            Spacer(minLength: 0)
            Button(L.string("scheduled.open_settings")) {
                ProductRoute.open(space: space, page: HubNavItem.settings.rawValue)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    // MARK: - Data

    private func load() async {
        guard let taskStore = spaceScope.makeScheduledTaskStore() else {
            show(L.string("scheduled.error.database_unavailable"))
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let loaded = try await taskStore.all()
            let preferences = spaceScope.makeProductPreferencesService()
            var loadedTree = (try? await preferences?.categoryTree(for: .scheduled)) ?? LogicalCategoryTree()
            let loadedPresentation = (try? await preferences?.listPresentation(for: .scheduled)) ?? CategoryListPresentation()
            let existingIDs = Set(loaded.map { $0.id.uuidString })
            if loadedTree.pruneMissing(existingKeys: existingIDs), let preferences {
                if let pruned = try? await preferences.mutateCategoryTree(for: .scheduled, { _ = $0.pruneMissing(existingKeys: existingIDs) }) {
                    loadedTree = pruned
                }
            }
            guard !Task.isCancelled else { return }
            tasks = loaded
            categoryTree = loadedTree
            listPresentation = loadedPresentation
            let prices = try await preferences?.load([ProductModelPrice].self, key: "model-prices") ?? []
            let allProviders = try await spaceScope.providerService?.getAll() ?? []
            let enabledProviders = allProviders.filter(\.isEnabled)
            let loadedAgents = (try? await spaceScope.makeAgentService()?.getAll()) ?? []
            let preferred = UserDefaults.standard.string(forKey: "agroom.chat.providerId").flatMap(UUID.init(uuidString:))
            let provider = enabledProviders.first { $0.id == preferred } ?? enabledProviders.first
            guard !Task.isCancelled, spaceScope.isCurrent else { return }
            agents = loadedAgents
            providers = allProviders
            modelPrices = prices
            modelPrice = provider.flatMap { selected in prices.first { $0.model == selected.model && $0.applies(to: selected) } }
            if let selectedTaskID, loaded.contains(where: { $0.id == selectedTaskID }) {
                if selectedRow == nil { selectedRow = .item(selectedTaskID.uuidString) }
            } else {
                selectedTaskID = source?.taskID == nil ? loaded.first?.id : nil
                if let selectedTaskID { selectedRow = .item(selectedTaskID.uuidString) }
            }
            await loadRuns()
        } catch {
            show(L.string("scheduled.error.load_failed"))
            HubLogger.shared.error("Scheduled task load failed: \(HubLogger.safeErrorSummary(error))")
        }
    }

    private func handleSelectionChange(_ value: LogicalTreeRowID?) {
        guard let value else { return }
        selectedRow = value
        if case .item(let raw) = value, let uuid = UUID(uuidString: raw) {
            selectedTaskID = uuid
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
        if collapsedCategories.contains(id) { collapsedCategories.remove(id) }
        else { collapsedCategories.insert(id) }
    }

    private func revealCategoryInTree(_ id: UUID) {
        for ancestor in categoryTree.ancestors(of: id) {
            collapsedCategories.remove(ancestor.id)
        }
    }

    private func revealTaskInTree(_ taskID: UUID) {
        if let catID = categoryTree.categoryID(for: taskID) {
            revealCategoryInTree(catID)
        } else {
            isUncategorizedCollapsed = false
        }
    }

    private func reloadCategoryPreferences() async {
        guard spaceScope.isCurrent, let preferences = spaceScope.makeProductPreferencesService() else { return }
        if let loadedTree = try? await preferences.categoryTree(for: .scheduled) {
            categoryTree = loadedTree
        }
        if let loadedPresentation = try? await preferences.listPresentation(for: .scheduled) {
            listPresentation = loadedPresentation
        }
    }

    private func toggleViewMode() {
        let next = CategoryListPresentation(viewMode: listPresentation.viewMode == .tree ? .flat : .tree)
        listPresentation = next
        Task {
            do {
                try await spaceScope.makeProductPreferencesService()?.saveListPresentation(next, for: .scheduled)
            } catch {
                show(LogicalCategoryErrorFormatter.describe(error))
            }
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
                        await assignTask(id, to: targetCategoryID)
                    }
                case .category(let sourceID):
                    guard sourceID != targetCategoryID else { continue }
                    do {
                        try await moveCategory(id: sourceID, toParent: targetCategoryID)
                    } catch {
                        show(LogicalCategoryErrorFormatter.describe(error))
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
                        await assignTask(id, to: nil)
                    }
                case .category(let sourceID):
                    do {
                        try await moveCategory(id: sourceID, toParent: nil)
                    } catch {
                        show(LogicalCategoryErrorFormatter.describe(error))
                    }
                }
            }
        }
        return true
    }

    private func handleCategoryNameSubmit(prompt: LogicalCategoryNamePrompt, name: String) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw UIError.databaseUnavailable
        }
        switch prompt.mode {
        case .createRoot:
            categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                _ = try tree.createCategory(name: name, parentId: nil)
            }
        case .createChild(let parentID, _):
            categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                _ = try tree.createCategory(name: name, parentId: parentID)
            }
            revealCategoryInTree(parentID)
        case .createAndAssign(let itemKeys, _):
            let updated = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                let created = try tree.createCategory(name: name, parentId: nil)
                try tree.assignMany(itemKeys, to: created.id, for: .scheduled)
            }
            categoryTree = updated
            if let first = itemKeys.first, let createdID = updated.categoryID(for: first) {
                revealCategoryInTree(createdID)
            }
        case .rename(let categoryID, _):
            categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                try tree.renameCategory(id: categoryID, name: name)
            }
        }
    }

    private func moveCategory(id: UUID, toParent targetParent: UUID?) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw UIError.databaseUnavailable
        }
        categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
            try tree.moveCategory(id: id, toParent: targetParent)
        }
        if let targetParent { revealCategoryInTree(targetParent) }
    }

    private func reorderCategory(id: UUID, earlier: Bool) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                    try tree.reorderCategory(id: id, earlier: earlier)
                }
            } catch {
                show(LogicalCategoryErrorFormatter.describe(error))
            }
        }
    }

    private func deleteCategory(_ category: LogicalCategory) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                let updated = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                    try tree.deleteCategory(id: category.id)
                }
                categoryTree = updated
                if case .category(let selectedID) = selectedRow,
                   !updated.categories.contains(where: { $0.id == selectedID }) {
                    selectedRow = selectedTaskID.map { .item($0.uuidString) }
                }
            } catch {
                show(LogicalCategoryErrorFormatter.describe(error))
            }
        }
    }

    private func assignTask(_ taskID: UUID, to categoryID: UUID?, reportErrors: Bool = true) async {
        do {
            guard let preferences = spaceScope.makeProductPreferencesService() else { return }
            categoryTree = try await preferences.mutateCategoryTree(for: .scheduled) { tree in
                try tree.assign(taskID.uuidString, to: categoryID, for: .scheduled)
            }
            if let categoryID { revealCategoryInTree(categoryID) }
        } catch {
            if reportErrors { show(LogicalCategoryErrorFormatter.describe(error)) }
        }
    }

    private func setCategoryTasksEnabled(_ targetTasks: [ScheduledTask], enabled: Bool) {
        Task {
            guard let store = spaceScope.makeScheduledTaskStore() else {
                show(L.string("scheduled.error.database_unavailable"))
                return
            }
            do {
                let now = Date()
                for task in targetTasks where task.enabled != enabled {
                    try await store.setEnabled(id: task.id, enabled: enabled, recalculateAt: now)
                }
                await load()
                center.refreshNow()
            } catch {
                show(error is ScheduledTaskValidationError ? L.errorDescription(error) : L.string("scheduled.error.toggle_failed"))
                await load()
            }
        }
    }

    private func loadRuns() async {
        guard let selectedTaskID, let runStore = spaceScope.makeScheduledRunStore() else {
            runs = []
            return
        }
        do {
            var loaded = try await runStore.runs(taskID: selectedTaskID, limit: 50)
            if source?.taskID == selectedTaskID, let id = source?.runID, !loaded.contains(where: { $0.id == id }),
               let older = try await runStore.run(id: id), older.taskID == selectedTaskID { loaded.append(older) }
            guard !Task.isCancelled, self.selectedTaskID == selectedTaskID else { return }
            runs = loaded
            if source?.taskID == selectedTaskID, let id = source?.runID, !loaded.contains(where: { $0.id == id }) {
                show(L.string("product.tasks.source_unavailable"))
            }
        } catch {
            guard self.selectedTaskID == selectedTaskID, !Task.isCancelled else { return }
            runs = []
            HubLogger.shared.error("Scheduled run load failed: \(HubLogger.safeErrorSummary(error))")
        }
    }

    private func save(_ task: ScheduledTask, isNew: Bool) async throws {
        guard spaceScope.isCurrent, !Task.isCancelled else { throw ScheduledExperienceError.changed }
        guard let store = spaceScope.makeScheduledTaskStore() else {
            throw UIError.databaseUnavailable
        }
        if isNew {
            let targetCategory = activeSelectedCategoryID
            try await store.insert(task)
            if let targetCategory {
                await assignTask(task.id, to: targetCategory, reportErrors: false)
            }
        } else {
            try await store.update(task)
            guard try await store.task(id: task.id) != nil else {
                throw UIError.notFound
            }
        }
        revealTaskInTree(task.id)
        selectedTaskID = task.id
        selectedRow = .item(task.id.uuidString)
        await load()
        if observeHostServices { center.refreshNow() }
    }

    private func updateEnabled(_ task: ScheduledTask, enabled: Bool) {
        Task {
            guard let store = spaceScope.makeScheduledTaskStore() else {
                show(L.string("scheduled.error.database_unavailable"))
                return
            }
            do {
                try await store.setEnabled(id: task.id, enabled: enabled, recalculateAt: Date())
                await load()
                center.refreshNow()
            } catch {
                show(error is ScheduledTaskValidationError ? L.errorDescription(error) : L.string("scheduled.error.toggle_failed"))
                await load()
            }
        }
    }

    private func delete(_ task: ScheduledTask) {
        isDeleting = true
        center.cancel(taskID: task.id, space: space)
        Task {
            defer { isDeleting = false }
            guard let store = spaceScope.makeScheduledTaskStore() else {
                show(L.string("scheduled.error.database_unavailable"))
                return
            }
            do {
                try await store.delete(id: task.id)
                if let preferences = spaceScope.makeProductPreferencesService() {
                    _ = try? await preferences.mutateCategoryTree(for: .scheduled) {
                        _ = $0.removeAssignment(task.id.uuidString)
                    }
                }
                selectedTaskID = nil
                if selectedRow == .item(task.id.uuidString) { selectedRow = nil }
                await load()
                center.refreshNow()
            } catch {
                show(L.string("scheduled.error.delete_failed"))
            }
        }
    }

    private func runNow(_ task: ScheduledTask) {
        Task {
            do {
                try await center.runNow(taskID: task.id, space: space)
                await load()
            } catch {
                show(centerErrorText(error))
            }
        }
    }

    private func newTask() {
        let now = Date()
        let task = ScheduledTask(
            name: "",
            enabled: true,
            prompt: "",
            schedule: ScheduledTaskSchedule(
                rule: .daily(hour: 9, minute: 0),
                timeZoneIdentifier: TimeZone.current.identifier
            ),
            createdAt: now,
            updatedAt: now
        )
        editorRequest = EditorRequest(id: task.id, task: task, isNew: true)
    }

    private func edit(_ task: ScheduledTask) {
        editorRequest = EditorRequest(id: task.id, task: task, isNew: false)
    }

    /// 近 24 小时内最近一次执行成功的任务集合，用于一键汇总为「今日简报」。
    private var recentSucceededTasks: [ScheduledTask] {
        let cutoff = Date().addingTimeInterval(-86_400)
        return tasks.filter { task in
            task.lastRunStatus == .succeeded && (task.lastRunAt ?? .distantPast) >= cutoff
        }
    }

    private func openDailyDigestInChat() async {
        guard !isBuildingDigest, let runStore = spaceScope.makeScheduledRunStore() else { return }
        isBuildingDigest = true
        defer { isBuildingDigest = false }
        var sections: [String] = []
        for task in recentSucceededTasks.prefix(8) {
            guard let latest = try? await runStore.runs(taskID: task.id, limit: 1).first,
                  let output = latest.outputText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !output.isEmpty else { continue }
            let excerpt = output.count > 1_200 ? String(output.prefix(1_200)) + "…" : output
            let timeLabel = (latest.finishedAt ?? latest.startedAt ?? Date()).formatted(date: .abbreviated, time: .shortened)
            sections.append("### \(task.name) (\(timeLabel))\n\(excerpt)")
        }
        guard !sections.isEmpty, spaceScope.isCurrent else { return }
        let header = L.format("scheduled.digest.prompt", sections.count)
        let body = sections.joined(separator: "\n\n---\n\n")
        let draft = "\(header)\n\n\(body)"
        ProductRoute.open(space: space, page: "chat", draft: draft)
    }

    // MARK: - Text

    private func show(_ message: String) {
        errorMessage = message
        showError = true
    }

    private func centerErrorText(_ error: Error) -> String {
        guard let error = error as? ScheduledTaskCenterError else {
            return L.string("scheduled.error.start_failed")
        }
        switch error {
        case .disabled: return L.string("scheduled.error.disabled")
        case .busy: return L.string("scheduled.error.busy")
        case .notFound: return L.string("scheduled.error.not_found")
        case .databaseUnavailable: return L.string("scheduled.error.database_unavailable")
        case .unsupportedProfile: return L.string("scheduled.error.unsupported_profile")
        case .startFailed: return L.string("scheduled.error.start_failed")
        }
    }

    private func scheduleSummary(_ schedule: ScheduledTaskSchedule) -> String {
        switch schedule.rule {
        case .once(let date):
            return L.format("scheduled.summary.once", date.formatted(date: .abbreviated, time: .shortened))
        case .daily(let hour, let minute):
            return L.format("scheduled.summary.daily", timeText(hour: hour, minute: minute))
        case .weekly(let weekdays, let hour, let minute):
            let days = weekdays.sorted().map { L.string("scheduled.weekday.\($0)") }
                .joined(separator: L.string("scheduled.weekday.separator"))
            return L.format("scheduled.summary.weekly", days, timeText(hour: hour, minute: minute))
        case .interval(let minutes, _):
            return L.format("scheduled.summary.interval", minutes)
        }
    }

    private func timeText(hour: Int, minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    private func nextRunText(_ task: ScheduledTask) -> String {
        guard let next = task.nextFireAt, task.enabled else {
            return L.string("scheduled.no_next_run")
        }
        return next.formatted(date: .abbreviated, time: .shortened)
    }

    private func lastRunText(_ task: ScheduledTask) -> String {
        guard let status = task.lastRunStatus else {
            return L.string("scheduled.never_run")
        }
        return runStatusText(status)
    }

    private func lastRunValue(_ task: ScheduledTask) -> String {
        guard let date = task.lastRunAt else {
            return L.string("scheduled.never_run")
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func runStatusText(_ status: ScheduledRunStatus) -> String {
        L.string("scheduled.status.\(status.rawValue)")
    }

    private func triggerText(_ trigger: ScheduledRunTrigger) -> String {
        L.string("scheduled.trigger.\(trigger.rawValue)")
    }

    private func statusColor(_ status: ScheduledRunStatus?) -> Color {
        guard let status else { return .secondary }
        switch status {
        case .succeeded: return .green
        case .failed: return .red
        case .missed: return .orange
        case .skipped, .cancelled, .interrupted: return .secondary
        case .pending, .running: return .blue
        }
    }
}

// MARK: - Execution Display

@MainActor
struct ScheduledExecutionDisplay {
    enum ModelUnavailableReason {
        case taskProvider
        case agentProvider
        case noDefaultProvider
    }

    let agentLabel: String
    let agentUnavailable: Bool
    let modelLabel: String
    let modelUnavailable: Bool
    let modelUnavailableReason: ModelUnavailableReason?
    let effectiveProvider: LLMProviderConfig?
    let effectiveModelName: String

    static func resolve(
        options: ScheduledTaskOptions,
        agents: [Agent],
        providers: [LLMProviderConfig],
        defaultProviderID: UUID?
    ) -> ScheduledExecutionDisplay {
        let resolvedAgent: Agent?
        let agentLabel: String
        let agentUnavailable: Bool
        if let agentID = options.agentID {
            if let found = agents.first(where: { $0.id == agentID }) {
                resolvedAgent = found
                if found.isEnabled {
                    agentLabel = "\(found.icon) \(found.displayName)"
                    agentUnavailable = false
                } else {
                    agentLabel = "\(found.icon) \(found.displayName) · \(L.string("agents.disabled"))"
                    agentUnavailable = true
                }
            } else {
                resolvedAgent = nil
                agentLabel = L.string("scheduled.execution.agent.unavailable")
                agentUnavailable = true
            }
        } else {
            resolvedAgent = nil
            agentLabel = L.string("scheduled.execution.agent.default")
            agentUnavailable = false
        }

        let enabledProviders = providers.filter(\.isEnabled)
        if let pinnedID = options.providerID {
            if let provider = enabledProviders.first(where: { $0.id == pinnedID }) {
                let custom = options.modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let model = custom.isEmpty ? provider.model : custom
                return ScheduledExecutionDisplay(
                    agentLabel: agentLabel,
                    agentUnavailable: agentUnavailable,
                    modelLabel: "\(provider.name) · \(model)",
                    modelUnavailable: model.isEmpty,
                    modelUnavailableReason: model.isEmpty ? .taskProvider : nil,
                    effectiveProvider: provider,
                    effectiveModelName: model
                )
            }
            return ScheduledExecutionDisplay(
                agentLabel: agentLabel,
                agentUnavailable: agentUnavailable,
                modelLabel: L.string("agents.model.unavailable"),
                modelUnavailable: true,
                modelUnavailableReason: .taskProvider,
                effectiveProvider: nil,
                effectiveModelName: ""
            )
        }

        if let agent = resolvedAgent, let agentProviderID = agent.providerID {
            if let provider = enabledProviders.first(where: { $0.id == agentProviderID }) {
                let custom = agent.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
                let model = custom.isEmpty ? provider.model : custom
                return ScheduledExecutionDisplay(
                    agentLabel: agentLabel,
                    agentUnavailable: agentUnavailable,
                    modelLabel: L.format("scheduled.execution.model.auto_resolved", "\(provider.name) · \(model)"),
                    modelUnavailable: model.isEmpty,
                    modelUnavailableReason: model.isEmpty ? .agentProvider : nil,
                    effectiveProvider: provider,
                    effectiveModelName: model
                )
            }
            return ScheduledExecutionDisplay(
                agentLabel: agentLabel,
                agentUnavailable: agentUnavailable,
                modelLabel: L.string("agents.model.unavailable"),
                modelUnavailable: true,
                modelUnavailableReason: .agentProvider,
                effectiveProvider: nil,
                effectiveModelName: ""
            )
        }

        if let provider = enabledProviders.first(where: { $0.id == defaultProviderID }) ?? enabledProviders.first {
            let agentCustom = resolvedAgent?.modelName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let model = agentCustom.isEmpty ? provider.model : agentCustom
            return ScheduledExecutionDisplay(
                agentLabel: agentLabel,
                agentUnavailable: agentUnavailable,
                modelLabel: L.format("scheduled.execution.model.auto_resolved", "\(provider.name) · \(model)"),
                modelUnavailable: model.isEmpty,
                modelUnavailableReason: model.isEmpty ? .noDefaultProvider : nil,
                effectiveProvider: provider,
                effectiveModelName: model
            )
        }

        return ScheduledExecutionDisplay(
            agentLabel: agentLabel,
            agentUnavailable: agentUnavailable,
            modelLabel: L.string("agents.model.unavailable"),
            modelUnavailable: true,
            modelUnavailableReason: .noDefaultProvider,
            effectiveProvider: nil,
            effectiveModelName: ""
        )
    }
}

// MARK: - Editor

@MainActor
struct ScheduledTaskEditor: View {
    let original: ScheduledTask
    let isNew: Bool
    let space: AppSpace
    let masterEnabled: Bool
    let price: ProductModelPrice?
    let agents: [Agent]
    let providers: [LLMProviderConfig]
    let prices: [ProductModelPrice]
    let isCurrent: @MainActor () -> Bool
    var onEnableMaster: (@MainActor () -> Void)? = nil
    let onSave: @MainActor (ScheduledTask) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("agroom.chat.providerId") private var globalDefaultProviderID = ""
    @State private var draft: ScheduledTask
    @State private var kind: RuleKind
    @State private var time: Date
    @State private var weekdays: Set<Int>
    @State private var intervalMinutes: Int
    @State private var intervalAnchor: Date
    @State private var onceDate: Date
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var options: ScheduledTaskOptions
    @State private var selectedAgentID: String
    @State private var selectedProviderID: String
    @State private var customModelName: String
    @State private var zoneIdentifier: String
    @State private var editorTimeZone: TimeZone
    @State private var alsoEnableMaster = false

    private enum RuleKind: String, CaseIterable, Identifiable {
        case daily
        case weekly
        case interval
        case once

        var id: String { rawValue }
    }

    init(
        original: ScheduledTask,
        isNew: Bool, space: AppSpace, masterEnabled: Bool, price: ProductModelPrice? = nil,
        agents: [Agent] = [], providers: [LLMProviderConfig] = [], prices: [ProductModelPrice] = [],
        isCurrent: @escaping @MainActor () -> Bool = { true },
        onEnableMaster: (@MainActor () -> Void)? = nil,
        onSave: @escaping @MainActor (ScheduledTask) async throws -> Void
    ) {
        self.original = original
        self.isNew = isNew; self.space = space; self.masterEnabled = masterEnabled; self.price = price
        self.agents = agents; self.providers = providers; self.prices = prices
        self.isCurrent = isCurrent
        self.onEnableMaster = onEnableMaster
        self.onSave = onSave
        let initialOptions = original.effectiveOptions
        _options = State(initialValue: initialOptions)
        _selectedAgentID = State(initialValue: initialOptions.agentID?.uuidString ?? "")
        _selectedProviderID = State(initialValue: initialOptions.providerID?.uuidString ?? "")
        _customModelName = State(initialValue: initialOptions.modelName ?? "")
        _zoneIdentifier = State(initialValue: original.schedule.timeZoneIdentifier)
        _editorTimeZone = State(initialValue: original.schedule.timeZone)
        _draft = State(initialValue: original)

        var kind: RuleKind = .daily
        var time = Self.makeTime(hour: 9, minute: 0, zone: original.schedule.timeZone)
        var weekdays: Set<Int> = [1, 2, 3, 4, 5]
        var intervalMinutes = 60
        var intervalAnchor = Date()
        var onceDate = Date().addingTimeInterval(3_600)
        switch original.schedule.rule {
        case .once(let date):
            kind = .once
            onceDate = date
        case .daily(let hour, let minute):
            kind = .daily
            time = Self.makeTime(hour: hour, minute: minute, zone: original.schedule.timeZone)
        case .weekly(let days, let hour, let minute):
            kind = .weekly
            weekdays = Set(days)
            time = Self.makeTime(hour: hour, minute: minute, zone: original.schedule.timeZone)
        case .interval(let minutes, let anchor):
            kind = .interval
            intervalMinutes = minutes
            intervalAnchor = anchor
        }
        _kind = State(initialValue: kind)
        _time = State(initialValue: time)
        _weekdays = State(initialValue: weekdays)
        _intervalMinutes = State(initialValue: intervalMinutes)
        _intervalAnchor = State(initialValue: intervalAnchor)
        _onceDate = State(initialValue: onceDate)
    }

    private var currentOptions: ScheduledTaskOptions {
        var copy = options
        copy.agentID = UUID(uuidString: selectedAgentID)
        copy.providerID = UUID(uuidString: selectedProviderID)
        let trimmed = customModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.modelName = (copy.providerID != nil && !trimmed.isEmpty) ? trimmed : nil
        return copy
    }

    private var executionDisplay: ScheduledExecutionDisplay {
        ScheduledExecutionDisplay.resolve(
            options: currentOptions,
            agents: agents,
            providers: providers,
            defaultProviderID: UUID(uuidString: globalDefaultProviderID)
        )
    }

    private var effectivePrice: ProductModelPrice? {
        if let provider = executionDisplay.effectiveProvider, !executionDisplay.effectiveModelName.isEmpty, !prices.isEmpty {
            return prices.first { $0.model == executionDisplay.effectiveModelName && $0.applies(to: provider) }
        }
        return price
    }

    private var modelSuggestions: [String] {
        guard !selectedProviderID.isEmpty,
              let selected = providers.first(where: { $0.id.uuidString == selectedProviderID && $0.isEnabled }) else {
            return []
        }
        return Array(Set(
            providers.filter { $0.isEnabled && $0.endpoint == selected.endpoint }
                .map(\.model)
                .filter { !$0.isEmpty }
        )).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L.string(isNew ? "scheduled.editor.title.new" : "scheduled.editor.title.edit"))
                    .font(.headline)
                Spacer()
                Text(L.string(space.nameKey)).foregroundStyle(space.tint)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            VStack(alignment: .leading, spacing: 5) {
                Text(L.format("scheduled.next_run_value", nextPreviewText) + " · " + zoneIdentifier)
                if options.budget.isValid {
                    Text(L.format("scheduled.budget.summary", options.budget.maxTokens, options.budget.maxToolCalls, options.budget.seconds))
                } else { Text(L.string("scheduled.budget.range")).foregroundStyle(.orange) }
                Text(L.string("scheduled.app_running_note"))
                if isNew {
                    Text(L.string("scheduled.editor.readonly_scope_note"))
                        .foregroundStyle(.secondary)
                }
                if !masterEnabled { Text(L.string("scheduled.disabled.banner")).foregroundStyle(.orange) }
            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.bottom, 10)
            Divider()

            Form {
                Section {
                    TextField(L.string("scheduled.editor.name_placeholder"), text: $draft.name)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L.string("scheduled.editor.prompt"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextEditor(text: $draft.prompt)
                            .font(.system(size: 13))
                            .frame(minHeight: 130)
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                            )
                    }
                }

                Section {
                    Picker(L.string("scheduled.editor.schedule"), selection: $kind) {
                        ForEach(RuleKind.allCases) { kind in
                            Text(L.string("scheduled.editor.\(kind.rawValue)")).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch kind {
                    case .daily:
                        DatePicker(
                            L.string("scheduled.editor.time"),
                            selection: $time,
                            displayedComponents: .hourAndMinute
                        )
                    case .weekly:
                        DatePicker(
                            L.string("scheduled.editor.time"),
                            selection: $time,
                            displayedComponents: .hourAndMinute
                        )
                        HStack(spacing: 5) {
                            ForEach(1...7, id: \.self) { day in
                                Button {
                                    if weekdays.contains(day) {
                                        weekdays.remove(day)
                                    } else {
                                        weekdays.insert(day)
                                    }
                                } label: {
                                    Text(L.string("scheduled.weekday.\(day)"))
                                        .font(.caption)
                                        .frame(width: 30, height: 26)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(weekdays.contains(day)
                                                      ? Color.accentColor.opacity(0.2)
                                                      : Color.secondary.opacity(0.1))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 0)
                        }
                    case .interval:
                        Stepper(
                            L.format("scheduled.editor.interval_value", intervalMinutes),
                            value: $intervalMinutes,
                            in: 5...1_440,
                            step: 5
                        )
                    case .once:
                        DatePicker(
                            L.string("scheduled.editor.once_at"),
                            selection: $onceDate,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                    }

                    TextField(L.string("scheduled.editor.timezone.label"), text: $zoneIdentifier)
                    Text(L.format("scheduled.editor.timezone", zoneIdentifier))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(L.string("scheduled.execution.section")) {
                    Picker(L.string("scheduled.execution.agent"), selection: $selectedAgentID) {
                        Text(L.string("scheduled.execution.agent.default")).tag("")
                        if !selectedAgentID.isEmpty, !agents.contains(where: { $0.id.uuidString == selectedAgentID }) {
                            Text(L.string("scheduled.execution.agent.unavailable")).tag(selectedAgentID)
                        }
                        ForEach(agents) { agent in
                            Text("\(agent.icon) \(agent.displayName)" + (agent.isEnabled ? "" : " · " + L.string("agents.disabled")))
                                .tag(agent.id.uuidString)
                                .disabled(!agent.isEnabled)
                        }
                    }
                    if executionDisplay.agentUnavailable {
                        Text(L.string("scheduled.execution.agent.unavailable.help"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    Picker(L.string("scheduled.execution.model"), selection: Binding(
                        get: { selectedProviderID },
                        set: { next in
                            selectedProviderID = next
                            customModelName = ""
                        }
                    )) {
                        Text(L.string("scheduled.execution.model.auto")).tag("")
                        if !selectedProviderID.isEmpty, !providers.contains(where: { $0.id.uuidString == selectedProviderID }) {
                            Text(L.string("agents.model.unavailable")).tag(selectedProviderID)
                        }
                        ForEach(providers) { provider in
                            Text(provider.name + " · " + provider.model + (provider.isEnabled ? "" : " · " + L.string("agents.disabled")))
                                .tag(provider.id.uuidString)
                                .disabled(!provider.isEnabled)
                        }
                    }

                    if !selectedProviderID.isEmpty {
                        HStack {
                            TextField(L.string("agents.form.model.placeholder"), text: $customModelName)
                            Menu(L.string("agents.model.choose")) {
                                Button(L.string("agents.model.provider_default")) { customModelName = "" }
                                ForEach(modelSuggestions, id: \.self) { model in
                                    Button(model) { customModelName = model }
                                }
                            }
                        }
                    }

                    if executionDisplay.modelUnavailable {
                        let warningKey: String = switch executionDisplay.modelUnavailableReason {
                        case .taskProvider: "scheduled.execution.provider.unavailable.help"
                        case .agentProvider: "scheduled.execution.agent_provider.unavailable.help"
                        case .noDefaultProvider, .none: "scheduled.execution.provider.unavailable.help"
                        }
                        Text(L.string(warningKey))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text(L.format("scheduled.execution.effective_model", executionDisplay.modelLabel))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(L.string("scheduled.execution.help"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section(L.string("product.budget.title")) {
                    TextField(L.string("product.budget.tokens"), value: $options.budget.maxTokens, format: .number)
                    TextField(L.string("scheduled.budget.output_tokens"), value: $options.budget.maxOutputTokens, format: .number)
                    TextField(L.string("scheduled.budget.steps"), value: $options.budget.maxSteps, format: .number)
                    TextField(L.string("product.budget.tools"), value: $options.budget.maxToolCalls, format: .number)
                    TextField(L.string("scheduled.budget.seconds"), value: $options.budget.seconds, format: .number)
                    Text(L.string("scheduled.budget.range")).font(.caption).foregroundStyle(.secondary)
                    if options.budget.isValid, let activePrice = effectivePrice, activePrice.isValid {
                        let estimate = Double(options.budget.maxTokens) * max(activePrice.inputPerMillion, activePrice.outputPerMillion) / 1_000_000
                        Text(L.format("product.budget.price", activePrice.currency + " " + String(format: "%.4f", estimate)))
                    } else { Text(L.string("product.budget.price.unknown")).font(.caption) }
                    Text(L.string("scheduled.price.help")).font(.caption).foregroundStyle(.secondary)
                }

                Section(L.string("scheduled.notification.conditions")) {
                    Toggle(L.string("scheduled.attention.enabled"), isOn: Binding(
                        get: { draft.usesAttentionNotifications },
                        set: { value in
                            draft.notificationPolicy.successCondition = value ? .attention : .always
                            if value { options.notifyOnlyOnChange = false; draft.notificationPolicy.notifyOnSuccess = true }
                        }
                    ))
                    if draft.usesAttentionNotifications {
                        Text(L.string("scheduled.attention.help")).font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(L.string("scheduled.comparison.enabled"), isOn: Binding(
                        get: { options.notifyOnlyOnChange },
                        set: { value in
                            options.notifyOnlyOnChange = value
                            if value { draft.notificationPolicy.successCondition = .always }
                        }
                    ))
                    if options.notifyOnlyOnChange {
                        TextField(L.string("scheduled.comparison.criterion"), text: $options.comparisonInstructions, axis: .vertical).lineLimit(2...5)
                        Text(L.string("scheduled.comparison.policy")).font(.caption).foregroundStyle(.secondary)
                    }
                    if draft.hasNotificationCapabilityConflict {
                        Text(L.string("scheduled.attention.conflict")).font(.caption).foregroundStyle(.orange)
                    }
                }

                Section {
                    Toggle(L.string("scheduled.editor.enabled"), isOn: $draft.enabled)
                    Toggle(
                        L.string(draft.usesAttentionNotifications ? "scheduled.attention.notify" :
                            (options.notifyOnlyOnChange ? "scheduled.editor.notify_changed" : "scheduled.editor.notify_success")),
                        isOn: $draft.notificationPolicy.notifyOnSuccess
                    )
                    Toggle(
                        L.string("scheduled.editor.notify_failure"),
                        isOn: $draft.notificationPolicy.notifyOnFailure
                    )
                    Toggle(
                        L.string("scheduled.editor.notify_missed"),
                        isOn: $draft.notificationPolicy.notifyOnMissed
                    )
                    Text(L.format(
                        "scheduled.editor.profile_note",
                        options.budget.maxSteps,
                        options.budget.maxOutputTokens,
                        options.budget.seconds
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section(L.string("scheduled.editor.review")) {
                    Text(L.string(space.nameKey)).bold()
                    Text(L.format("scheduled.execution.agent.summary", executionDisplay.agentLabel))
                    Text(L.format("scheduled.execution.model.summary", executionDisplay.modelLabel))
                    if let next = ScheduleCalculator.nextFireDate(for: buildSchedule(), after: Date()), draft.enabled {
                        Text(L.format("scheduled.next_run_value", next.formatted(date: .abbreviated, time: .shortened)))
                    } else { Text(L.string("scheduled.no_next_run")) }
                    Text(L.string("scheduled.misfire.help"))
                    Text(L.string("scheduled.app_running_note"))
                    if !masterEnabled { Text(L.string("scheduled.disabled.banner")).foregroundStyle(.orange) }
                    Text(L.string("scheduled.draft.confirm.help"))
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .environment(\.timeZone, editorTimeZone)
            .disabled(isSaving)
            .onChange(of: zoneIdentifier) { _, next in
                guard let zone = TimeZone(identifier: next), zone != editorTimeZone else { return }
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = editorTimeZone
                let parts = calendar.dateComponents([.hour,.minute], from: time)
                time = Self.makeTime(hour: parts.hour ?? 9, minute: parts.minute ?? 0, zone: zone)
                editorTimeZone = zone
            }

            Divider()
            HStack(spacing: 10) {
                if !masterEnabled && draft.enabled && onEnableMaster != nil {
                    Toggle(L.string("scheduled.editor.enable_master"), isOn: $alsoEnableMaster)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                }
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(isSaving)
                if !masterEnabled && draft.enabled && onEnableMaster != nil && !alsoEnableMaster {
                    Button(L.string("scheduled.editor.save_and_enable")) {
                        alsoEnableMaster = true
                        Task { await save() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSaving)
                }
                Button {
                    Task { await save() }
                } label: {
                    if isSaving {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(L.string("scheduled.draft.confirm"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSaving)
            }
            .padding(16)
        }
        .resizableSheet(minWidth: 580, idealWidth: 700, minHeight: 540, idealHeight: 720)
        .interactiveDismissDisabled(isSaving)
    }

    private func save() async {
        guard !isSaving, isCurrent(), !Task.isCancelled else { return }
        isSaving = true
        defer { isSaving = false }

        var candidate = draft
        candidate.schedule = buildSchedule()
        candidate.options = currentOptions
        candidate.updatedAt = Date()
        candidate.nextFireAt = candidate.enabled
            ? ScheduleCalculator.nextFireDate(for: candidate.schedule, after: Date())
            : nil

        if let validation = candidate.validate() {
            if validation == .onceInPast && !candidate.enabled {
                // 已停用的一次任务允许保留历史日期；启用时才要求未来时间。
            } else {
                errorMessage = localized(validation)
                return
            }
        }
        if candidate.enabled && candidate.nextFireAt == nil {
            errorMessage = L.string("scheduled.error.once_in_past")
            return
        }

        do {
            try await onSave(candidate)
            if !masterEnabled && candidate.enabled && alsoEnableMaster {
                onEnableMaster?()
            }
            dismiss()
        } catch {
            errorMessage = L.string("scheduled.error.save_failed")
        }
    }

    private func buildSchedule() -> ScheduledTaskSchedule {
        let rule: ScheduledTaskSchedule.ScheduledRule
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = editorTimeZone
        switch kind {
        case .daily:
            let components = calendar.dateComponents([.hour, .minute], from: time)
            rule = .daily(hour: components.hour ?? 9, minute: components.minute ?? 0)
        case .weekly:
            let components = calendar.dateComponents([.hour, .minute], from: time)
            rule = .weekly(
                weekdays: weekdays.sorted(),
                hour: components.hour ?? 9,
                minute: components.minute ?? 0
            )
        case .interval:
            rule = .interval(minutes: intervalMinutes, anchor: intervalAnchor)
        case .once:
            rule = .once(onceDate)
        }
        return ScheduledTaskSchedule(
            rule: rule,
            timeZoneIdentifier: zoneIdentifier
        )
    }

    private var nextPreviewText: String {
        guard draft.enabled, let next = ScheduleCalculator.nextFireDate(for: buildSchedule(), after: Date()) else { return L.string("scheduled.no_next_run") }
        let formatter = DateFormatter(); formatter.timeZone = editorTimeZone
        formatter.locale = Locale(identifier: LanguageManager.shared.activeLanguageCode)
        formatter.dateStyle = .medium; formatter.timeStyle = .short
        return formatter.string(from: next)
    }

    private static func makeTime(hour: Int, minute: Int, zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        return calendar.date(
            bySettingHour: hour,
            minute: minute,
            second: 0,
            of: Date()
        ) ?? Date()
    }

    private func localized(_ error: ScheduledTaskValidationError) -> String {
        L.string("scheduled.error." + error.code)
    }
}
