import AppKit
import SwiftUI
import AgRoomCore

/// Shared by both task surfaces. The subscription exists only while this run is on screen.
struct TeamLiveProgressSection: View {
    let run: TeamProgressCenter.Run
    @State private var displayedRun: TeamProgressCenter.Run?
    @State private var entries: [TeamProgressEntry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if displayedRun == run, !entries.isEmpty {
                Text(L.string("team.progress.title")).font(.headline)
                ForEach(entries) { entry in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L.teamMessage(entry.subtaskTitle)).font(.subheadline.weight(.medium))
                            Text(verbatim: entry.agentName).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(entry.toolName == "starting" ? L.string("team.progress.starting") : entry.toolName)
                                .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            Text(entry.updatedAt, style: .relative).font(.caption2).foregroundStyle(NavigationAppearance.supportingText)
                        }
                    }.padding(8).meetCard()
                }
            }
        }
        .task(id: run) {
            await TeamProgressCenter.shared.observe(run) { @MainActor snapshot in
                guard !Task.isCancelled else { return }
                displayedRun = run
                entries = snapshot
            }
        }
    }
}

// MARK: - Team Tasks View

/// 多智体协作任务板：左侧任务列表，右侧计划、子任务、验证结论与产物。
/// 只读展示；P1 不支持从任务板恢复运行中的任务。
public struct TeamTasksView: View {
    let spaceScope: SpaceScope
    private let space: AppSpace
    private let source: ProductRoute?
    private let embedded: Bool
    private let externalSelectedTaskID: UUID?
    private let initialShowDiscussions: Bool
    private let initialDiscussionSeed: DiscussionComposerSeed?
    private let onDismissParent: (() -> Void)?
    @Environment(\.globalSearchText) private var searchText
    @AppStorage(DispatcherSettings.teamTasksEnabledKey) private var teamEnabled = false

    enum CollaborationMode: String, CaseIterable {
        case tasks, discussions
    }
    enum TaskQuickFilter: String, CaseIterable, Identifiable {
        case all, pendingApproval, running, failed, completed
        var id: String { rawValue }
    }

    @State private var collaborationMode: CollaborationMode = .tasks
    @State private var localSearchText = ""
    @State private var statusFilter: TaskQuickFilter = .all
    @State private var tasks: [TeamTaskRecord] = []
    @State private var selectedTaskID: UUID?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var artifactFeedback: String?
    @State private var taskPendingDeletion: TeamTaskRecord?
    @State private var pendingApprovals: [TeamApprovalRequest] = []
    @State private var writeRecords: [TeamWriteRecord] = []
    @State private var revertingRecordID: UUID?
    @State private var isRevertingAll = false
    @State private var revertPrompt: RevertPrompt?
    @State private var taskPendingRetry: TeamTaskRecord?
    @State private var retryingTaskID: UUID?
    @State private var refreshTickets: [UUID: UUID] = [:]
    @State private var knowledgeDraft: KnowledgeItem?
    @State private var showFullWritePreviewIDs: Set<UUID> = []
    @State private var modelPrices: [ProductModelPrice] = []

    private enum RevertPrompt {
        case single(TeamWriteRecord)
        case all(taskID: UUID, count: Int)
    }

    public init(hub: Hub) {
        self.init(spaceScope: hub.scope(for: hub.spaceStore.current))
    }

    public init(spaceScope: SpaceScope) {
        self.init(spaceScope: spaceScope, source: nil, embedded: false)
    }

    init(
        spaceScope: SpaceScope,
        source: ProductRoute?,
        embedded: Bool = false,
        externalSelectedTaskID: UUID? = nil,
        initialShowDiscussions: Bool = false,
        initialDiscussionSeed: DiscussionComposerSeed? = nil,
        onDismissParent: (() -> Void)? = nil
    ) {
        self.spaceScope = spaceScope; self.space = spaceScope.space
        self.source = source?.space == spaceScope.selectedSpace ? source : nil
        self.embedded = embedded
        self.externalSelectedTaskID = externalSelectedTaskID
        self.initialShowDiscussions = initialShowDiscussions || source?.discussionDraft != nil
        self.initialDiscussionSeed = initialDiscussionSeed ?? source?.discussionDraft
        self.onDismissParent = onDismissParent
        _collaborationMode = State(initialValue: (initialShowDiscussions || source?.discussionDraft != nil) ? .discussions : .tasks)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $collaborationMode) {
                    Text(L.string("team.section.tasks")).tag(CollaborationMode.tasks)
                    Text(L.string("team.section.discussions")).tag(CollaborationMode.discussions)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 260)
                Spacer()
                if !pendingApprovals.isEmpty && collaborationMode == .discussions {
                    Button {
                        collaborationMode = .tasks
                    } label: {
                        Label(L.format("team.approval.chat.pending_count", pendingApprovals.count), systemImage: "checkmark.shield")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()

            if collaborationMode == .discussions {
                TeamDiscussionView(
                    spaceScope: spaceScope,
                    space: space,
                    requestedID: source?.taskID,
                    seed: initialDiscussionSeed
                )
            } else {
                if !teamEnabled {
                    teamDisabledBanner
                    Divider()
                }
                if !pendingApprovals.isEmpty {
                    approvalInbox
                    Divider()
                }
                HStack(spacing: 0) {
                    listColumn
                        .frame(width: 310)
                    Divider()
                    detailColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task(id: source?.id) {
            if let requested = source?.taskID ?? externalSelectedTaskID { selectedTaskID = requested }
            await load()
            guard !Task.isCancelled, let requested = source?.taskID else { return }
            if tasks.contains(where: { $0.id == requested }) { selectedTaskID = requested }
            else { selectedTaskID = nil; presentError(L.string("product.tasks.source_unavailable")) }
        }
        .task(id: space) {
            let loaded = (try? await spaceScope.makeProductPreferencesService()?.load([ProductModelPrice].self, key: "model-prices")) ?? []
            guard !Task.isCancelled else { return }
            modelPrices = loaded
        }
        .onChange(of: externalSelectedTaskID) { _, newValue in
            guard let newValue else { return }
            selectedTaskID = newValue
            if !tasks.contains(where: { $0.id == newValue }) {
                Task { await refreshTask(newValue) }
            }
        }
        .task { await pollApprovals() }
        .onReceive(NotificationCenter.default.publisher(for: TeamTaskStore.didChange)) { notification in
            if let id = notification.object as? UUID { Task { await refreshTask(id) } }
        }
        .sheet(item: $knowledgeDraft) { draft in
            KnowledgeFormSheet(
                item: draft,
                sourceContext: .scoped(to: space),
                imageService: spaceScope.makeKnowledgeService(),
                space: space,
                isNewDraft: true,
                isCurrentSpace: { spaceScope.isCurrent && spaceScope.space == space }
            ) { savedItem, assets in
                guard spaceScope.isCurrent, spaceScope.space == space,
                      let service = spaceScope.makeKnowledgeService() else {
                    throw SpaceServiceError.encodingFailed
                }
                try await service.saveWithAssets(savedItem, assets: assets)
                showArtifactFeedback(L.string("team.artifacts.saved_to_knowledge"))
            }
        }
        .task(id: selectedTaskID) { await loadWriteRecords() }
        .confirmationDialog(
            L.string("team.delete_confirm.title"),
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
                Text(L.format("team.delete_confirm.message", task.goal))
            }
        }
        .confirmationDialog(
            L.string(taskPendingRetry.map { retryKey($0) + ".confirm.title" } ?? "team.retry.confirm.title"),
            isPresented: Binding(
                get: { taskPendingRetry != nil },
                set: { if !$0 { taskPendingRetry = nil } }
            ),
            titleVisibility: .visible,
            presenting: taskPendingRetry
        ) { task in
            Button(L.string(retryKey(task))) { retry(task) }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { task in
            Text(L.format(retryKey(task) + ".confirm.message", task.goal))
            if let scope = task.plan.retryScope {
                Text(L.format("team.retry.workspace", scope.workspaceName.isEmpty ? L.string("workspace.default.name") : scope.workspaceName))
            }
        }
        .confirmationDialog(
            revertTitle,
            isPresented: Binding(
                get: { revertPrompt != nil },
                set: { if !$0 { revertPrompt = nil } }
            ),
            titleVisibility: .visible
        ) {
            switch revertPrompt {
            case .single(let record):
                Button(L.string("team.writes.revert"), role: .destructive) {
                    revert(record)
                    revertPrompt = nil
                }
            case .all(let taskID, _):
                Button(L.string("team.writes.revert_all"), role: .destructive) {
                    revertAll(taskID: taskID)
                    revertPrompt = nil
                }
            case nil:
                EmptyView()
            }
            Button(L.string("common.cancel"), role: .cancel) { revertPrompt = nil }
        } message: {
            switch revertPrompt {
            case .single(let record):
                Text(record.oldContent == nil
                    ? L.format("team.writes.revert_confirm.message_new", record.path)
                    : L.format("team.writes.revert_confirm.message", record.path))
            case .all(_, let count):
                Text(L.format("team.writes.revert_all_confirm.message", count))
            case nil:
                EmptyView()
            }
        }
        .alert(L.string("common.error"), isPresented: $showError) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Data

    private var store: TeamTaskStore? {
        spaceScope.makeTeamTaskStore()
    }

    private var selectedTask: TeamTaskRecord? {
        tasks.first { $0.id == selectedTaskID }
    }

    private var effectiveSearchQuery: String {
        let local = localSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return local.isEmpty ? searchText.trimmingCharacters(in: .whitespacesAndNewlines) : local
    }

    private var filteredTasks: [TeamTaskRecord] {
        let pendingTaskIDs = Set(pendingApprovals.map(\.taskID))
        let statusMatched = tasks.filter { task in
            switch statusFilter {
            case .all: return true
            case .pendingApproval:
                return task.status == .waitingForApproval || pendingTaskIDs.contains(task.id)
            case .running:
                return !task.status.isTerminal && task.status != .waitingForApproval
            case .failed:
                return task.status == .failed || task.status == .interrupted || task.status == .cancelled
            case .completed:
                return task.status == .completed
            }
        }
        let query = effectiveSearchQuery
        guard !query.isEmpty else { return statusMatched }
        return statusMatched.filter {
            $0.goal.localizedCaseInsensitiveContains(query)
                || statusText($0.status).localizedCaseInsensitiveContains(query)
        }
    }

    private func load() async {
        refreshTickets.removeAll()
        guard let store else {
            presentError(L.string("team.load_failed"))
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            var loaded = try await store.listTasks(limit: 200)
            let requested = source?.taskID ?? selectedTaskID
            if let requested, !loaded.contains(where: { $0.id == requested }), let older = try await store.task(id: requested) {
                loaded.append(older)
            }
            // 重启/切空间后没有本进程运行宿主的非终态任务：标记中断，不能长期显示运行中。
            for task in loaded where !task.status.isTerminal {
                let running = await TeamRunRegistry.shared.isRunning(
                    taskID: task.id, space: space
                )
                if !running {
                    try? await store.markInterrupted(id: task.id)
                }
            }
            let selectedOlder = loaded.first { $0.id == requested }
            loaded = try await store.listTasks(limit: 200)
            if let selectedOlder, !loaded.contains(where: { $0.id == selectedOlder.id }),
               let refreshed = try await store.task(id: selectedOlder.id) { loaded.append(refreshed) }
            guard !Task.isCancelled else { return }
            tasks = loaded
            if selectedTaskID == nil || !tasks.contains(where: { $0.id == selectedTaskID }) {
                selectedTaskID = source?.taskID == nil ? tasks.first?.id : nil
            }
            await loadWriteRecords()
        } catch {
            presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
        }
    }

    private func canRetry(_ task: TeamTaskRecord) -> Bool {
        task.retryAction != nil && task.plan.retryScope != nil && !writeRecords.contains { $0.taskID == task.id }
    }

    private func refreshTask(_ id: UUID) async {
        guard let store else { return }
        let ticket = UUID()
        refreshTickets[id] = ticket
        defer {
            if refreshTickets[id] == ticket { refreshTickets[id] = nil }
        }
        do {
            let updated = try await store.task(id: id)
            guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space, refreshTickets[id] == ticket else { return }
            if let updated {
                if let index = tasks.firstIndex(where: { $0.id == id }) {
                    guard tasks[index].updatedAt <= updated.updatedAt else { return }
                    tasks[index] = updated
                } else {
                    tasks.append(updated)
                }
                tasks.sort { $0.updatedAt > $1.updatedAt }
                if selectedTaskID == nil { selectedTaskID = id }
                if selectedTaskID == id { await loadWriteRecords() }
            } else {
                tasks.removeAll { $0.id == id }
                if selectedTaskID == id { selectedTaskID = tasks.first?.id }
            }
        } catch {
            guard !Task.isCancelled, refreshTickets[id] == ticket else { return }
            presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
        }
    }

    private func retry(_ task: TeamTaskRecord) {
        guard retryingTaskID == nil, canRetry(task) else { return }
        retryingTaskID = task.id
        Task {
            defer { retryingTaskID = nil }
            do {
                let result = try await EngineAssembly.retryTeamPlan(
                    scope: spaceScope,
                    plan: task.plan,
                    parentTaskID: task.id,
                    workspacePath: task.plan.retryScope?.directories.first?.canonicalPath ?? "",
                    revisionTitle: L.string("team.revise.subtask")
                )
                await load()
                if selectedTaskID == task.id, tasks.contains(where: { $0.id == result.taskID }) {
                    selectedTaskID = result.taskID
                }
            } catch {
                presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
            }
        }
    }

    private func delete(_ task: TeamTaskRecord) {
        guard let store else { return }
        refreshTickets[task.id] = nil
        Task {
            do {
                await TeamApprovalCenter.shared.cancel(taskID: task.id)
                // 先阻止新调用并等待运行收尾，再删除记录；避免删除后迟到回调复活任务。
                _ = await TeamRunRegistry.shared.cancel(
                    taskID: task.id, space: space
                )
                try await store.delete(id: task.id)
                // 写快照不随任务记录级联删除：仍有恢复价值的失败/未确认写历史
                // 不能被“删除任务”静默丢弃；清理需要独立的保留期与对账入口。
                writeRecords = []
                await load()
            } catch {
                presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
            }
        }
    }

    private func presentError(_ message: String) {
        errorMessage = message
        showError = true
    }

    private var revertTitle: String {
        switch revertPrompt {
        case .single:
            return L.string("team.writes.revert_confirm.title")
        case .all:
            return L.string("team.writes.revert_all_confirm.title")
        case nil:
            return L.string("team.writes.revert_confirm.title")
        }
    }

    // MARK: - Approvals

    private var approvalInbox: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(L.string("team.approvals.title"), systemImage: "checkmark.shield")
                    .font(.headline)
                Spacer(minLength: 0)
                Text("\(pendingApprovals.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(pendingApprovals) { request in
                        TeamWriteApprovalCard(request: request) { approved in
                            resolve(request, approved: approved)
                        }
                    }
                }
            }
            .frame(maxHeight: 280)
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
    }

    private func resolve(_ request: TeamApprovalRequest, approved: Bool) {
        Task {
            _ = await TeamApprovalCenter.shared.resolve(
                id: request.id,
                space: request.space,
                approved: approved
            )
            await loadApprovals()
            await load()
        }
    }

    private func loadApprovals() async {
        pendingApprovals = await TeamApprovalCenter.shared.pendingRequests(
            space: space.rawValue
        )
    }

    private var teamDisabledBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.3")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(L.string("team.disabled.title"))
                    .font(.subheadline.weight(.semibold))
                Text(L.string("team.disabled.desc"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(L.string("team.disabled.enable")) {
                teamEnabled = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.08))
    }

    /// 订阅当前空间审批计数流：状态变化即拉取最新待审批请求，替代固定轮询。
    private func pollApprovals() async {
        for await _ in await TeamApprovalCenter.shared.counts(space: space.rawValue) {
            guard !Task.isCancelled else { break }
            await loadApprovals()
        }
    }

    // MARK: - List

    private var listColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !embedded {
                    Button {
                        ProductRoute.open(space: space, page: "chat")
                    } label: {
                        Image(systemName: "chevron.left")
                            .meetIcon(.inline, weight: .semibold)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("team.back_to_chat"))
                    .accessibilityLabel(L.string("team.back_to_chat"))
                }
                Text(L.string("nav.team"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                Button { openArrangementInChat() } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .help(L.string("team.create"))
                .accessibilityLabel(L.string("team.create"))
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help(L.string("team.refresh"))
                .disabled(isLoading)
            }
            .padding(.horizontal, 12)
            .columnHeader()

            Divider()

            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .meetIcon(.inline)
                        .foregroundStyle(.secondary)
                    TextField(L.string("team.search.placeholder"), text: $localSearchText)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .accessibilityIdentifier("team.tasks.search")
                    if !localSearchText.isEmpty {
                        Button { localSearchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .meetIcon(.inline)
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L.string("filter.reset"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(TaskQuickFilter.allCases) { item in
                            let selected = statusFilter == item
                            Button {
                                statusFilter = item
                            } label: {
                                Text(L.string("team.filter." + item.rawValue))
                                    .font(.caption2.weight(selected ? .semibold : .regular))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08))
                                    )
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if tasks.isEmpty {
                VStack(spacing: 6) {
                    Text(L.string("team.empty"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button(L.string("team.create")) { openArrangementInChat() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredTasks.isEmpty {
                VStack(spacing: 8) {
                    ContentUnavailableView.search(text: effectiveSearchQuery)
                    if statusFilter != .all || !localSearchText.isEmpty {
                        Button(L.string("filter.reset")) {
                            statusFilter = .all
                            localSearchText = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredTasks) { task in
                            taskRow(task)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func taskRow(_ task: TeamTaskRecord) -> some View {
        let isSelected = selectedTaskID == task.id
        return Button {
            selectedTaskID = task.id
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(task.goal)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 6) {
                    StatusBadge(
                        text: statusText(task.status),
                        color: statusColor(task.status),
                        isSelected: isSelected
                    )
                    Text(task.updatedAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(isSelected ? .white.opacity(0.7) : .secondary)
                    Spacer(minLength: 0)
                    if let report = task.report {
                        Text("\(report.usage.tokens) tokens")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isSelected ? .white.opacity(0.7) : .secondary)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? Color.accentColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? .white : .primary)
        .contextMenu {
            Button(L.string("common.delete"), role: .destructive) {
                taskPendingDeletion = task
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailColumn: some View {
        if let task = selectedTask {
            taskDetail(task).id(task.id)
        } else {
            ContentUnavailableView {
                Label(L.string("team.empty"), systemImage: "person.3")
            } description: {
                Text(L.string("team.empty.desc"))
            } actions: {
                Button(L.string("team.create")) { openArrangementInChat() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func openArrangementInChat() {
        onDismissParent?()
        ProductRoute.post(.init(
            space: space,
            page: "chat",
            suggestedWorkflow: .parallel,
            openArrangementEditor: true
        ))
    }

    private func taskDetail(_ task: TeamTaskRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(task)
                if task.status == .verifying {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L.string("team.verifying.live"))
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.purple)
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.purple.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                workflowCard(task)
                if !task.plan.acceptance.isEmpty {
                    acceptanceCard(task.plan.acceptance)
                }
                if let verification = task.report?.verification {
                    verificationCard(verification)
                }
                if let checks = task.report?.checks, !checks.isEmpty { checksCard(checks) }
                if task.report?.reuseInvalidated == true {
                    Text(L.string("team.resume.invalidated")).font(.callout).foregroundStyle(.secondary)
                }
                if !task.status.isTerminal {
                    TeamLiveProgressSection(run: .init(space: space, taskID: task.id))
                }
                subtasksSection(task)
                writeChangesSection(task)
                artifactsSection(task)
                issuesSection(task)
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
        }
    }

    private func header(_ task: TeamTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text(task.goal)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                if let sourceSessionID = task.plan.sourceSessionID {
                    Button {
                        onDismissParent?()
                        ProductRoute.open(space: space, page: "chat", sessionID: sourceSessionID)
                    } label: {
                        Label(L.string("team.open_source_chat"), systemImage: "bubble.left.and.bubble.right")
                    }
                    .controlSize(.small)
                }
                Button(L.string("team.discussion.from_task")) { discuss(task) }.controlSize(.small)
                retryButton(task)
                StatusBadge(text: statusText(task.status), color: statusColor(task.status))
            }
            HStack(spacing: 12) {
                Label(
                    task.startedAt.formatted(date: .abbreviated, time: .shortened),
                    systemImage: "calendar"
                )
                if let estimated = task.report?.estimatedTokens ?? task.plan.estimatedTokens, estimated > 0 {
                    Label(
                        L.format("team.usage.estimated", estimated),
                        systemImage: "gauge"
                    )
                }
                if let report = task.report {
                    Label(
                        L.format(
                            "team.usage.value",
                            report.usage.tokens,
                            report.usage.toolCalls
                        ),
                        systemImage: "chart.bar"
                    )
                    if let costText = conservativeCostText(for: task) {
                        Text(costText)
                            .monospacedDigit()
                    }
                    Label(
                        String(format: "%.1fs", report.usage.duration),
                        systemImage: "clock"
                    )
                }
                Spacer(minLength: 0)
                Button(L.string("common.delete"), role: .destructive) {
                    taskPendingDeletion = task
                }
                .controlSize(.small)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .meetCard()
    }

    private func conservativeCostText(for task: TeamTaskRecord) -> String? {
        guard let subtasks = task.report?.subtasks, !subtasks.isEmpty, !modelPrices.isEmpty else { return nil }
        var currency: String?
        var totalUpperBound = 0.0
        var matchedAny = false
        for subtask in subtasks where subtask.usage.tokens > 0 {
            guard let model = subtask.assignment?.model,
                  let price = modelPrices.first(where: { $0.model == model && $0.isValid && !CloudProvider.isImageGenerationModel($0.model) }) else {
                return nil
            }
            if let existing = currency, existing != price.currency { return nil }
            currency = price.currency
            let rate = max(price.inputPerMillion, price.outputPerMillion)
            totalUpperBound += Double(subtask.usage.tokens) * rate / 1_000_000
            matchedAny = true
        }
        guard matchedAny, let currency else { return nil }
        return "≤ \(currency) \(String(format: "%.4f", totalUpperBound))"
    }

    private func workflowCard(_ task: TeamTaskRecord) -> some View {
        let plan = task.plan
        let layers = Self.topologicalLayers(for: plan.subtasks)
        let reportsByID = Dictionary(uniqueKeysWithValues: (task.report?.subtasks ?? []).map { ($0.id, $0) })
        let indexByID = Dictionary(uniqueKeysWithValues: plan.subtasks.enumerated().map { ($0.element.id, $0.offset + 1) })
        return VStack(alignment: .leading, spacing: 10) {
            Label(plan.effectiveWorkflow.displayName, systemImage: plan.effectiveWorkflow.symbol).font(.headline)
            Text(plan.effectiveWorkflow.explanation).font(.caption).foregroundStyle(.secondary)
            if let reason = plan.collaborationReason { Text(reason).font(.callout).textSelection(.enabled) }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(layers.enumerated()), id: \.offset) { layerIndex, layer in
                    if layerIndex > 0 {
                        Image(systemName: "arrow.down")
                            .meetIcon(.micro, weight: .semibold)
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(layer) { subtask in
                            let report = reportsByID[subtask.id]
                            let number = indexByID[subtask.id] ?? 0
                            let statusTint: Color = report.map { outcomeColor($0.outcome) } ?? .secondary
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(statusTint)
                                        .frame(width: 7, height: 7)
                                    Text("\(number). \(subtaskName(subtask))")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                }
                                HStack(spacing: 4) {
                                    Text(subtask.role.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if let name = report?.assignment?.name {
                                        Text("· @\(name)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                if let report {
                                    HStack(spacing: 6) {
                                        Text(outcomeText(report.outcome))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(statusTint)
                                        if report.usage.tokens > 0 {
                                            Text("\(report.usage.tokens) tok")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(NavigationAppearance.supportingText)
                                        }
                                    }
                                } else {
                                    Text(L.string("team.status.pending"))
                                        .font(.caption2)
                                        .foregroundStyle(NavigationAppearance.supportingText)
                                }
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(statusTint.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(statusTint.opacity(0.28), lineWidth: 1)
                            )
                        }
                    }
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).meetCard()
    }

    /// 按依赖深度将 DAG 子任务分为拓扑层级：同层并行展示，下游居于下方以箭头衔接。
    private static func topologicalLayers(for subtasks: [TeamSubtask]) -> [[TeamSubtask]] {
        let byID = Dictionary(uniqueKeysWithValues: subtasks.map { ($0.id, $0) })
        var depthCache: [UUID: Int] = [:]
        func depth(of id: UUID, visiting: Set<UUID>) -> Int {
            if let cached = depthCache[id] { return cached }
            guard let node = byID[id], !visiting.contains(id) else { return 0 }
            let nextVisiting = visiting.union([id])
            let d = node.dependsOn.map { depth(of: $0, visiting: nextVisiting) + 1 }.max() ?? 0
            depthCache[id] = d
            return d
        }
        let maxDepth = subtasks.map { depth(of: $0.id, visiting: []) }.max() ?? 0
        var layers = Array(repeating: [TeamSubtask](), count: maxDepth + 1)
        for subtask in subtasks {
            let d = depth(of: subtask.id, visiting: [])
            layers[d].append(subtask)
        }
        return layers.filter { !$0.isEmpty }
    }

    @ViewBuilder
    private func retryButton(_ task: TeamTaskRecord) -> some View {
        if canRetry(task) {
            let revises = task.retryAction == .revise
            Button {
                taskPendingRetry = task
            } label: {
                Label {
                    Text(L.string(retryKey(task)))
                } icon: {
                    if retryingTaskID == task.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: revises ? "pencil" : "arrow.clockwise")
                    }
                }
            }
            .buttonStyle(.bordered)
            .disabled(retryingTaskID != nil)
        } else if task.retryAction != nil && task.plan.retryScope == nil {
            Text(L.string("team.retry.legacy")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func acceptanceCard(_ criteria: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L.string("team.acceptance"))
                .font(.headline)
            ForEach(Array(criteria.enumerated()), id: \.offset) { _, criterion in
                Text("• \(criterion)")
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    private func verificationCard(_ verification: TeamVerification) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L.string("team.verification"))
                    .font(.headline)
                StatusBadge(
                    text: L.string(verification.passed ? "team.verification.passed" : "team.verification.failed"),
                    color: verification.passed ? .green : .red
                )
            }
            Text(L.teamMessage(verification.summary))
                .font(.subheadline)
                .textSelection(.enabled)
            if !verification.issues.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L.string("team.verification.issues"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(verification.issues.enumerated()), id: \.offset) { _, issue in
                        Text("• \(L.teamMessage(issue))")
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    private func subtasksSection(_ task: TeamTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.string("team.subtasks"))
                .font(.headline)
            ForEach(task.plan.subtasks) { subtask in
                let report = task.report?.subtasks.first { $0.id == subtask.id }
                subtaskRow(subtask, report: report)
            }
        }
    }

    private func subtaskRow(
        _ subtask: TeamSubtask,
        report: TeamSubtaskReport?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(subtaskName(subtask))
                    .font(.subheadline.weight(.medium))
                StatusBadge(
                    text: report.map { outcomeText($0.outcome) } ?? L.string("team.status.pending"),
                    color: report.map { outcomeColor($0.outcome) } ?? .secondary
                )
                Spacer(minLength: 0)
                Text(subtask.role.displayName)
                    .font(.caption2)
                    .foregroundStyle(NavigationAppearance.supportingText)
            }
            DisclosureGroup(L.string("team.subtask.instructions")) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(subtask.objective).textSelection(.enabled)
                    ForEach(Array(subtask.acceptance.enumerated()), id: \.offset) { _, criterion in
                        Text("• \(criterion)").textSelection(.enabled)
                    }
                }
                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption)
            if let report {
                if let assignment = report.assignment {
                    Text(L.format("team.assignment", assignment.name, assignment.model,
                        L.string("team.assignment.\(assignment.reason.rawValue)"))).font(.caption).foregroundStyle(.secondary)
                }
                if let sourceID = report.reusedFromTaskID {
                    HStack {
                        Text(L.format("team.resume.observed", report.observedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—"))
                        Button(L.string("team.resume.source")) { ProductRoute.open(space: space, page: "team", taskID: sourceID) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Text(L.teamMessage(report.summary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if !report.evidence.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L.string("team.evidence"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(NavigationAppearance.supportingText)
                        ForEach(Array(report.evidence.prefix(4).enumerated()), id: \.offset) { _, item in
                            Text("• \(item)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
            } else {
                Text(L.string("team.subtask.pending_hint"))
                    .font(.caption)
                    .foregroundStyle(NavigationAppearance.supportingText)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    @ViewBuilder
    private func writeChangesSection(_ task: TeamTaskRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L.string("team.writes"))
                    .font(.headline)
                Spacer(minLength: 0)
                if writeRecords.contains(where: { !$0.isReverted }) {
                    Button(isRevertingAll
                        ? L.string("team.writes.reverting")
                        : L.string("team.writes.revert_all")) {
                        revertPrompt = .all(
                            taskID: task.id,
                            count: writeRecords.filter { !$0.isReverted }.count
                        )
                    }
                    .controlSize(.small)
                    .disabled(revertingRecordID != nil || isRevertingAll)
                }
            }
            if writeRecords.isEmpty {
                Text(L.string("team.writes.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(writeRecords) { record in
                    writeRow(record)
                }
            }
        }
    }

    private func writeRow(_ record: TeamWriteRecord) -> some View {
        let diffText = record.oldContent.flatMap { FileChangePreviewBuilder.textDiff(old: $0, new: record.newContent) }
        let lineDelta = diffText.map(Self.diffLineCounts)
        let showFull = showFullWritePreviewIDs.contains(record.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(record.path)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .textSelection(.enabled)
                if let delta = lineDelta {
                    HStack(spacing: 4) {
                        if delta.added > 0 {
                            Text("+\(delta.added)").foregroundStyle(.green)
                        }
                        if delta.removed > 0 {
                            Text("-\(delta.removed)").foregroundStyle(.red)
                        }
                    }
                    .font(.caption2.monospacedDigit().weight(.medium))
                } else if record.oldContent == nil {
                    Text(L.string("team.approvals.new_file"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
                Spacer(minLength: 0)
                StatusBadge(
                    text: L.string(record.isReverted ? "team.writes.reverted" : "team.writes.available"),
                    color: record.isReverted ? .secondary : .orange
                )
            }
            Text(record.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(NavigationAppearance.supportingText)
            DisclosureGroup(L.string("team.writes.preview")) {
                VStack(alignment: .leading, spacing: 6) {
                    if let diffText, !diffText.isEmpty {
                        HStack {
                            Spacer()
                            Toggle(L.string("coding.review.full"), isOn: Binding(
                                get: { showFull },
                                set: { enabled in
                                    if enabled { showFullWritePreviewIDs.insert(record.id) }
                                    else { showFullWritePreviewIDs.remove(record.id) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                        }
                    }
                    if let diffText, !diffText.isEmpty, !showFull {
                        ScrollView {
                            DiffTextView(diff: diffText)
                        }
                        .frame(maxHeight: 220)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    } else {
                        Text(L.string("team.writes.previous"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView {
                            Text(record.oldContent ?? L.string("team.writes.new_file"))
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        .frame(maxHeight: 110)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        Text(L.string("team.writes.current"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ScrollView {
                            Text(record.newContent)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }
                        .frame(maxHeight: 140)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(.top, 4)
            }
            .font(.caption)
            if !record.isReverted {
                HStack {
                    Spacer(minLength: 0)
                    Button(revertingRecordID == record.id
                        ? L.string("team.writes.reverting")
                        : L.string("team.writes.revert")) {
                        revertPrompt = .single(record)
                    }
                    .controlSize(.small)
                    .disabled(revertingRecordID != nil || isRevertingAll)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .meetCard()
    }

    private static func diffLineCounts(_ diff: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+") && !line.hasPrefix("+++") { added += 1 }
            else if line.hasPrefix("-") && !line.hasPrefix("---") { removed += 1 }
        }
        return (added, removed)
    }

    private func loadWriteRecords() async {
        guard let taskID = selectedTaskID, let store = spaceScope.makeTeamWriteStore() else {
            writeRecords = []
            return
        }
        do {
            let records = try await store.records(taskID: taskID)
            guard !Task.isCancelled, selectedTaskID == taskID else { return }
            writeRecords = Array(records.reversed())
        } catch {
            guard !Task.isCancelled, selectedTaskID == taskID else { return }
            writeRecords = []
            presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
        }
    }

    private func revert(_ record: TeamWriteRecord) {
        guard let store = spaceScope.makeTeamWriteStore() else { return }
        revertingRecordID = record.id
        Task {
            do {
                _ = try await TeamWriteRevertService(store: store).revert(record)
                await loadWriteRecords()
                await load()
            } catch {
                await loadWriteRecords()
                presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
            }
            revertingRecordID = nil
        }
    }

    private func revertAll(taskID: UUID) {
        guard let store = spaceScope.makeTeamWriteStore() else { return }
        isRevertingAll = true
        Task {
            do {
                _ = try await TeamWriteRevertService(store: store).revertAll(taskID: taskID)
                await loadWriteRecords()
                await load()
            } catch {
                // Applying an already-preflighted batch can fail partway through.
                // Show the persisted per-file states before explaining what remains.
                await loadWriteRecords()
                presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
            }
            isRevertingAll = false
        }
    }

    @ViewBuilder
    private func artifactsSection(_ task: TeamTaskRecord) -> some View {
        let artifacts = task.report?.artifacts ?? []
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L.string("team.artifacts"))
                    .font(.headline)
                if let artifactFeedback {
                    Text(artifactFeedback)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            if artifacts.isEmpty {
                Text(L.string("team.artifacts.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(artifacts) { artifact in
                    VStack(alignment: .leading, spacing: 8) {
                        DisclosureGroup {
                            Text(artifact.excerpt(maxCharacters: 8_000))
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 6)
                        } label: {
                            HStack(spacing: 8) {
                                Text("[\(artifact.kind)]")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                Text(L.teamMessage(artifact.title))
                                    .font(.subheadline.weight(.medium))
                                Spacer(minLength: 0)
                                Text(artifact.producer)
                                    .font(.caption2)
                                    .foregroundStyle(NavigationAppearance.supportingText)
                            }
                        }
                        HStack(spacing: 8) {
                            Button {
                                continueTeamArtifactInChat(artifact, task: task)
                            } label: {
                                Label(L.string("team.artifacts.continue_in_chat"), systemImage: "bubble.left.and.bubble.right")
                            }
                            Button {
                                saveTeamArtifactToNote(artifact)
                            } label: {
                                Label(L.string("product.artifact.save_to_note"), systemImage: "note.text")
                            }
                            Button {
                                saveTeamArtifactToKnowledge(artifact)
                            } label: {
                                Label(L.string("product.artifact.save_to_knowledge"), systemImage: "books.vertical")
                            }
                            Button {
                                exportTeamArtifact(artifact)
                            } label: {
                                Label(L.string("product.artifact.export"), systemImage: "square.and.arrow.up")
                            }
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(artifact.content, forType: .string)
                                showArtifactFeedback(L.string("audio.action.copied"))
                            } label: {
                                Label(L.string("common.copy"), systemImage: "doc.on.doc")
                            }
                            Spacer(minLength: 0)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(12)
                    .meetCard()
                }
            }
        }
    }

    private func showArtifactFeedback(_ text: String) {
        artifactFeedback = text
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            if artifactFeedback == text { artifactFeedback = nil }
        }
    }

    private func exportTeamArtifact(_ artifact: TeamArtifact) {
        let panel = NSSavePanel()
        let cleanTitle = artifact.title
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = (cleanTitle.isEmpty ? "artifact" : cleanTitle) + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try artifact.content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            presentError(L.actionableError(error, fallbackKey: "error.actionable.team"))
        }
    }

    private func continueTeamArtifactInChat(_ artifact: TeamArtifact, task: TeamTaskRecord) {
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawContent = artifact.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let truncated = rawContent.count > 4_000
        let excerpt = truncated ? String(rawContent.prefix(4_000)) : rawContent
        let reference = ChatMessageReference(
            kind: "team",
            title: title.isEmpty ? L.string("team.artifacts") : title,
            content: excerpt,
            truncated: truncated,
            sourceID: task.id.uuidString
        )
        onDismissParent?()
        ProductRoute.open(
            space: space,
            page: "chat",
            sessionID: task.plan.sourceSessionID,
            references: [reference],
            appendToActiveSession: true
        )
    }

    private func saveTeamArtifactToNote(_ artifact: TeamArtifact) {
        let originSpace = space
        guard spaceScope.isCurrent, spaceScope.space == originSpace,
              let noteStore = spaceScope.makeNoteStore() else {
            presentError(L.string("error.database"))
            return
        }
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = title.isEmpty ? artifact.content : "# \(title)\n\n\(artifact.content)"
        Task {
            do {
                _ = try await noteStore.createQuickNote(text: body, image: nil, imageName: "", imageTitle: "")
                guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == originSpace else { return }
                showArtifactFeedback(L.string("team.artifacts.saved_to_note"))
            } catch {
                guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == originSpace else { return }
                presentError(L.actionableError(error, fallbackKey: "error.database"))
            }
        }
    }

    private func saveTeamArtifactToKnowledge(_ artifact: TeamArtifact) {
        let originSpace = space
        guard spaceScope.isCurrent, spaceScope.space == originSpace else {
            presentError(L.string("product.artifact.save_to_knowledge.failed"))
            return
        }
        let title = artifact.title.trimmingCharacters(in: .whitespacesAndNewlines)
        knowledgeDraft = KnowledgeItem(
            title: title.isEmpty ? L.string("team.artifacts") : title,
            content: artifact.content,
            kind: .document,
            tags: ["Team", artifact.kind]
        )
    }

    @ViewBuilder
    private func issuesSection(_ task: TeamTaskRecord) -> some View {
        let report = task.report
        if let report, !report.openQuestions.isEmpty || !report.errors.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !report.openQuestions.isEmpty {
                    Text(L.string("team.open_questions"))
                        .font(.headline)
                    ForEach(Array(report.openQuestions.enumerated()), id: \.offset) { _, question in
                        Text("• \(question)")
                            .font(.caption)
                            .textSelection(.enabled)
                    }
                }
                if !report.errors.isEmpty {
                    Text(L.string("team.errors"))
                        .font(.headline)
                    ForEach(Array(report.errors.enumerated()), id: \.offset) { _, error in
                        Text("• \(L.teamMessage(error))")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                    if task.retryAction == .revise {
                        retryButton(task)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .meetCard()
        }
    }

    // MARK: - Labels

    private func statusText(_ status: TeamTaskStatus) -> String {
        L.string("team.status.\(status.rawValue)")
    }

    private func statusColor(_ status: TeamTaskStatus) -> Color {
        switch status {
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        case .running: return .blue
        case .waitingForUser, .waitingForApproval: return .orange
        case .verifying: return .purple
        case .cancelling: return .orange
        case .interrupted: return .orange
        case .planning: return .secondary
        }
    }

    private func outcomeText(_ outcome: TeamSubtaskOutcome) -> String {
        L.string("team.outcome.\(outcome.rawValue)")
    }

    private func outcomeColor(_ outcome: TeamSubtaskOutcome) -> Color {
        switch outcome {
        case .succeeded: return .green
        case .skipped: return .secondary
        case .needsInput: return .orange
        case .blocked: return .orange
        case .failed: return .red
        }
    }

    private func retryKey(_ task: TeamTaskRecord) -> String {
        switch task.retryAction {
        case .revise: "team.revise"
        case .resume: "team.resume"
        default: "team.retry"
        }
    }
    private func subtaskName(_ task: TeamSubtask) -> String {
        task.revisionRound.map { L.format("team.auto.round", $0) } ?? task.title
    }

    private func checksCard(_ checks: [TeamCheckResult]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L.string("team.checks.title")).font(.headline)
            ForEach(checks, id: \.index) { check in
                HStack {
                    Label(L.string("team.check.\(check.kind.rawValue)"), systemImage: check.passed ? "checkmark.circle" : "xmark.circle")
                    Spacer()
                    Text(L.string(check.passed ? "team.verification.passed" : "team.verification.failed"))
                }.font(.caption)
                if !check.detail.isEmpty {
                    Text(check.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading).meetCard()
    }

    private func discuss(_ task: TeamTaskRecord) {
        Task {
            do {
                guard spaceScope.isCurrent && spaceScope.space == space,
                      let source = try await self.store?.task(id: task.id) else {
                    throw TeamDiscussionError.unavailable
                }
                var summaryParts: [String] = []
                if let verification = source.report?.verification {
                    summaryParts.append(L.teamMessage(verification.summary))
                }
                if let subtasks = source.report?.subtasks, !subtasks.isEmpty {
                    let bullets = subtasks.prefix(4).map { "- \($0.title): \($0.summary.prefix(160))" }
                    summaryParts.append(bullets.joined(separator: "\n"))
                }
                if let questions = source.report?.openQuestions, !questions.isEmpty {
                    summaryParts.append(questions.prefix(3).map { "• \($0)" }.joined(separator: "\n"))
                }
                let compactContext = String(summaryParts.joined(separator: "\n").prefix(1_200))
                let draft = L.format("team.discussion.compact_prompt", source.goal, compactContext)
                let workspaceID = source.plan.retryScope?.resourceContext.workspaceID
                    ?? WorkspaceRegistry.shared.workspaces(for: space).first(where: \.isDefault)?.id
                guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space else { return }
                onDismissParent?()
                ProductRoute.post(.init(space: space, page: "chat", draft: draft,
                                        workspaceID: workspaceID, suggestedWorkflow: .discussion))
            } catch { presentError(L.actionableError(error, fallbackKey: "team.discussion.error")) }
        }
    }
}
