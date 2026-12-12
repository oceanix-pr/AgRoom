import SwiftUI
import AgRoomCore

// MARK: - Memory Category Presentation

extension MemoryCategory {
    /// 类别展示名（三语本地化；数据库里仍存英文 slug）。
    /// `L.string` 是主线程隔离的，故与其它本地化展示点一样限定 MainActor
    @MainActor
    var localizedLabel: String { L.string("memory.category.\(rawValue)") }
}

/// 新增记忆时的类别选择：「自动判断」表示交给模型判定，不是可落库的类别值
enum MemoryCategoryChoice: Hashable, Identifiable {
    case auto
    case value(MemoryCategory)

    var id: String {
        switch self {
        case .auto: return "auto"
        case .value(let category): return category.rawValue
        }
    }

    @MainActor
    var label: String {
        switch self {
        case .auto: return L.string("memory.category.auto")
        case .value(let category): return category.localizedLabel
        }
    }

    static let all: [MemoryCategoryChoice] = MemoryCategory.allCases.map(MemoryCategoryChoice.value) + [.auto]
    static let initial = MemoryCategoryChoice.value(.other)

    func category(for text: String, recipient: CloudProvider?) async -> MemoryCategory? {
        switch self {
        case .value(let category): return category
        case .auto:
            guard let recipient else { return nil }
            return await MemoryDistiller.classify(text, provider: recipient)
        }
    }
}

/// 记忆作用域筛选：全部 / 仅空间级 / 指定工作区
enum MemoryScopeFilter: Hashable {
    case all
    case spaceOnly
    case workspace(UUID)
}

/// 记忆启用状态筛选：全部 / 已启用 / 已停用
enum MemoryStatusFilter: String, CaseIterable, Identifiable {
    case all
    case enabledOnly
    case disabledOnly

    var id: String { rawValue }

    var titleKey: String { "memory.status_filter.\(rawValue)" }
}

/// 纯本地记忆健康度体检结果（零 Token 消耗）：检测重复/高度相似项与超 90 天长期记忆。
struct MemoryHealthReport: Sendable {
    struct DuplicatePair: Identifiable, Sendable {
        var id: String { "\(primary.id.uuidString):\(duplicate.id.uuidString)" }
        let primary: MemoryItem
        let duplicate: MemoryItem
        let similarity: Double
    }

    let duplicates: [DuplicatePair]
    let stale: [MemoryItem]

    var issueCount: Int { duplicates.count + stale.count }

    static func analyze(_ memories: [MemoryItem], now: Date = Date()) -> MemoryHealthReport {
        let enabled = memories.filter(\.isEnabled).sorted { $0.createdAt > $1.createdAt }
        let staleCutoff = now.addingTimeInterval(-90 * 86_400)
        let stale = enabled.filter { $0.createdAt < staleCutoff }

        var duplicates: [DuplicatePair] = []
        var flaggedDuplicateIDs = Set<UUID>()
        let normalized = enabled.map { normalize($0.content) }
        let bigrams = normalized.map { charBigrams($0) }

        for i in 0..<enabled.count {
            guard !flaggedDuplicateIDs.contains(enabled[i].id), !normalized[i].isEmpty else { continue }
            for j in (i + 1)..<enabled.count {
                guard !flaggedDuplicateIDs.contains(enabled[j].id), !normalized[j].isEmpty else { continue }
                let sim: Double
                if normalized[i] == normalized[j] {
                    sim = 1.0
                } else {
                    sim = jaccard(bigrams[i], bigrams[j])
                }
                if sim >= 0.72 {
                    duplicates.append(DuplicatePair(primary: enabled[i], duplicate: enabled[j], similarity: sim))
                    flaggedDuplicateIDs.insert(enabled[j].id)
                }
            }
        }
        return MemoryHealthReport(duplicates: duplicates, stale: stale)
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func charBigrams(_ text: String) -> Set<String> {
        let chars = Array(text)
        guard chars.count >= 2 else { return Set([text]) }
        var result = Set<String>()
        result.reserveCapacity(chars.count - 1)
        for idx in 0..<(chars.count - 1) {
            result.insert(String([chars[idx], chars[idx + 1]]))
        }
        return result
    }

    private static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty || !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.count + b.count - intersection
        return union > 0 ? Double(intersection) / Double(union) : 0
    }
}

struct MemoryScopePicker: View {
    @Binding var selection: UUID?
    let workspaces: [ChatWorkspace]

    var body: some View {
        Picker(L.string("memory.scope"), selection: $selection) {
            Text(L.string("memory.scope.space")).tag(UUID?.none)
            ForEach(workspaces) { workspace in Text(workspace.name).tag(Optional(workspace.id)) }
            if let selection, !workspaces.contains(where: { $0.id == selection }) {
                Text(L.string("memory.scope.missing")).tag(Optional(selection))
            }
        }
    }
}

// MARK: - Memory View

/// 管理当前空间的长期记忆，可按类别/作用域/启用状态筛选、逐条启用或停用，并支持本地健康度体检。
public struct MemoryView: View {
    private let spaceScope: SpaceScope
    private let space: AppSpace
    private let sourceID: UUID?
    /// 工具栏搜索使用与聊天相同的本地记忆索引。
    @Environment(\.globalSearchText) private var searchText

    @State private var memories: [MemoryItem] = []
    @State private var editingMemory: MemoryItem?
    @State private var newContent = ""
    @State private var newCategory = MemoryCategoryChoice.initial
    @State private var newWorkspaceID: UUID?
    @State private var workspaces: [ChatWorkspace] = []
    @State private var classificationProvider: CloudProvider?
    @State private var providerVersion = 0
    /// nil = 全部类别
    @State private var categoryFilter: MemoryCategory?
    @State private var scopeFilter: MemoryScopeFilter = .all
    @State private var statusFilter: MemoryStatusFilter = .all
    @State private var listPresentation = MemoryListPresentation()
    @State private var collapsedGroupIDs: Set<String> = []
    @State private var showingFiltersPopover = false
    @State private var showingHealthSheet = false
    @State private var isAddingMemory = false
    @State private var updatingEnabledIDs: Set<UUID> = []
    @State private var memoryPendingDeletion: MemoryItem?
    @State private var knowledgeDraftToPromote: KnowledgeItem?
    @State private var promotedKnowledgeID: UUID?
    @State private var errorMessage: String?
    @State private var showErrorAlert = false

    public init(hub: Hub, sourceID: UUID? = nil) {
        self.init(scope: hub.scope(for: hub.spaceStore.current), sourceID: sourceID)
    }

    public init(scope spaceScope: SpaceScope, sourceID: UUID? = nil) {
        self.space = spaceScope.space; self.sourceID = sourceID
        self.spaceScope = spaceScope
    }

    private var healthReport: MemoryHealthReport {
        MemoryHealthReport.analyze(memories)
    }

    private var visibleMemories: [MemoryItem] {
        memories.filter { item in
            if let categoryFilter, item.category != categoryFilter { return false }
            switch scopeFilter {
            case .all: break
            case .spaceOnly:
                if item.workspaceID != nil { return false }
            case .workspace(let id):
                if item.workspaceID != id { return false }
            }
            switch statusFilter {
            case .all: break
            case .enabledOnly:
                if !item.isEnabled { return false }
            case .disabledOnly:
                if item.isEnabled { return false }
            }
            return true
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 新增输入区
            HStack(alignment: .center, spacing: 8) {
                TextField(L.string("memory.placeholder"), text: $newContent, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
                    .onSubmit { addMemory() }

                Picker("", selection: $newCategory) {
                    ForEach(MemoryCategoryChoice.all) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 110)
                .disabled(isAddingMemory)
                .accessibilityLabel(L.string("memory.filters.category"))

                MemoryScopePicker(selection: $newWorkspaceID, workspaces: workspaces)
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    .disabled(isAddingMemory)
                    .accessibilityLabel(L.string("memory.scope"))
                Button(action: addMemory) {
                    Image(systemName: "arrow.up.circle.fill")
                        .meetIcon(.prominent)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(IconActionButtonStyle(.standard))
                .help(L.string("common.add"))
                .accessibilityLabel(L.string("common.add"))
                .disabled(isAddingMemory
                    || (newCategory == .auto && classificationProvider == nil)
                    || newContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if newCategory == .auto {
                Text(classificationProvider.map { L.format("memory.classify.recipient", $0.displayDestination) }
                     ?? L.string("memory.classify.unavailable"))
                    .font(.caption).foregroundStyle(.secondary)
            }

            Divider()

            // 精简筛选栏：高频作用域外露 + 类别/状态/分组收敛到筛选弹窗，释放横向空间
            let activeFilterCount = (categoryFilter != nil ? 1 : 0)
                + (statusFilter != .all ? 1 : 0)
                + (listPresentation.groupingMode != .flat ? 1 : 0)
            HStack(spacing: 10) {
                Picker("", selection: $scopeFilter) {
                    Text(L.string("memory.scope_filter.all")).tag(MemoryScopeFilter.all)
                    Text(L.string("memory.scope.space")).tag(MemoryScopeFilter.spaceOnly)
                    ForEach(workspaces) { workspace in
                        Text(workspace.name).tag(MemoryScopeFilter.workspace(workspace.id))
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)
                .accessibilityLabel(L.string("memory.scope"))

                Button {
                    showingFiltersPopover.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .foregroundStyle(activeFilterCount > 0 ? Color.accentColor : Color.secondary)
                        Text(L.string("memory.filters.button"))
                        if activeFilterCount > 0 {
                            Text("\(activeFilterCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                        }
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("memory.filters.button")
                .popover(isPresented: $showingFiltersPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L.string("memory.filters.title"))
                            .font(.subheadline.weight(.semibold))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L.string("memory.filters.category"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("", selection: $categoryFilter) {
                                Text(L.string("memory.filter.all")).tag(MemoryCategory?.none)
                                ForEach(MemoryCategory.allCases, id: \.self) { category in
                                    Text(category.localizedLabel).tag(MemoryCategory?.some(category))
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L.string("memory.filters.status"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("", selection: $statusFilter) {
                                ForEach(MemoryStatusFilter.allCases) { filter in
                                    Text(L.string(filter.titleKey)).tag(filter)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L.string("memory.filters.grouping"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Picker("", selection: Binding(
                                get: { listPresentation.groupingMode },
                                set: { mode in
                                    let next = MemoryListPresentation(groupingMode: mode)
                                    listPresentation = next
                                    Task {
                                        try? await spaceScope.makeProductPreferencesService()?.saveMemoryListPresentation(next)
                                    }
                                }
                            )) {
                                Text(L.string("memory.group.flat")).tag(MemoryListGroupingMode.flat)
                                Text(L.string("memory.group.byCategory")).tag(MemoryListGroupingMode.byCategory)
                                Text(L.string("memory.group.byScope")).tag(MemoryListGroupingMode.byScope)
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .accessibilityIdentifier("memory.grouping.picker")
                        }
                        if activeFilterCount > 0 || scopeFilter != .all {
                            Divider()
                            Button(L.string("memory.filters.reset")) {
                                categoryFilter = nil
                                scopeFilter = .all
                                statusFilter = .all
                                let next = MemoryListPresentation(groupingMode: .flat)
                                listPresentation = next
                                Task {
                                    try? await spaceScope.makeProductPreferencesService()?.saveMemoryListPresentation(next)
                                }
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                    .padding(14)
                    .frame(width: 240)
                }

                if categoryFilter != nil || statusFilter != .all {
                    if let cat = categoryFilter {
                        StatusBadge(text: cat.localizedLabel, color: .accentColor)
                    }
                    if statusFilter != .all {
                        StatusBadge(text: L.string(statusFilter.titleKey), color: .secondary)
                    }
                }

                Spacer()

                let report = healthReport
                Button {
                    showingHealthSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: report.issueCount > 0 ? "stethoscope.circle.fill" : "checkmark.shield")
                            .foregroundStyle(report.issueCount > 0 ? Color.orange : Color.secondary)
                        Text(L.string("memory.health.button"))
                        if report.issueCount > 0 {
                            Text("\(report.issueCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                        }
                    }
                    .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(memories.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)

            Divider()

            if healthReport.issueCount >= 5 {
                HStack(spacing: 10) {
                    Label(L.format("memory.health.banner", healthReport.issueCount), systemImage: "stethoscope")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button(L.string("memory.health.button")) {
                        showingHealthSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            let filtered = visibleMemories
            if filtered.isEmpty {
                ContentUnavailableView(
                    L.string("memory.empty"),
                    systemImage: "brain.head.profile",
                    description: Text(L.string("memory.empty.desc")
                        + (searchText.isEmpty ? "" : " · " + L.string("search.no_match")))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if listPresentation.groupingMode == .flat {
                List {
                    ForEach(filtered) { memory in
                        memoryRow(memory)
                    }
                }
            } else {
                let groups = groupedMemories(from: filtered)
                let forceExpand = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                List {
                    ForEach(groups, id: \.id) { group in
                        let isCollapsed = !forceExpand && collapsedGroupIDs.contains(group.id)
                        Section {
                            if !isCollapsed {
                                ForEach(group.items) { memory in
                                    memoryRow(memory)
                                }
                            }
                        } header: {
                            Button {
                                if collapsedGroupIDs.contains(group.id) { collapsedGroupIDs.remove(group.id) }
                                else { collapsedGroupIDs.insert(group.id) }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                        .meetIcon(.micro, weight: .semibold)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 12)
                                    Image(systemName: group.icon)
                                        .meetIcon(.inline)
                                        .foregroundStyle(.secondary)
                                    Text(group.title)
                                        .font(MeetTypography.sectionTitle)
                                    Spacer()
                                    Text(group.items.count.formatted())
                                        .font(MeetTypography.secondary)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                                .foregroundStyle(.primary)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .task(id: searchText) { await load() }
        .task {
            if let loaded = try? await spaceScope.makeProductPreferencesService()?.memoryListPresentation() {
                listPresentation = loaded
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task {
                guard spaceScope.isCurrent else { return }
                if let loaded = try? await spaceScope.makeProductPreferencesService()?.memoryListPresentation() {
                    listPresentation = loaded
                }
            }
        }
        .task(id: sourceID) {
            workspaces = WorkspaceRegistry.shared.workspaces(for: space)
            guard let sourceID else { return }
            let target = try? await spaceScope.makeMemoryService()?.fetch(id: sourceID)
            guard !Task.isCancelled, spaceScope.isCurrent else { return }
            if let target {
                categoryFilter = nil
                scopeFilter = .all
                statusFilter = .all
                editingMemory = target
            } else {
                errorMessage = L.errorDescription(SpaceSearchError.missing)
                showErrorAlert = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: WorkspaceRegistry.didChange)) { _ in
            workspaces = WorkspaceRegistry.shared.workspaces(for: space)
        }
        .onReceive(NotificationCenter.default.publisher(for: ProviderConfigService.configurationDidChange)) { _ in
            classificationProvider = nil
            providerVersion += 1
        }
        .task(id: newCategory == .auto ? providerVersion : nil) {
            classificationProvider = nil
            guard newCategory == .auto else { return }
            let provider = try? await spaceScope.makeAuxiliaryProvider(source: "memory-classification")
            guard !Task.isCancelled, newCategory == .auto, spaceScope.isCurrent else { return }
            classificationProvider = provider
        }
        .sheet(item: $editingMemory) { memory in
            if let service = spaceScope.makeMemoryService() {
                MemoryEditorSheet(memory: memory, service: service, sessionService: spaceScope.makeSessionService(), workspaces: workspaces) { Task { await load() } }
            }
        }
        .sheet(item: $knowledgeDraftToPromote) { draft in
            let originSpace = space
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
                promotedKnowledgeID = savedItem.id
                let savedID = savedItem.id
                Task {
                    try? await Task.sleep(for: .seconds(5))
                    if promotedKnowledgeID == savedID { promotedKnowledgeID = nil }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let savedID = promotedKnowledgeID {
                HStack(spacing: 10) {
                    Label(L.string("memory.promoted.toast"), systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                    Button(L.string("chat.knowledge.saved.open")) {
                        promotedKnowledgeID = nil
                        ProductRoute.post(.init(space: space, page: "knowledge", contentID: savedID.uuidString))
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.green.opacity(0.35), lineWidth: 1))
                .padding(.bottom, 14)
            }
        }
        .sheet(isPresented: $showingHealthSheet) {
            MemoryHealthSheet(
                report: healthReport,
                updatingIDs: updatingEnabledIDs,
                onDisable: { memory in toggleEnabled(memory) },
                onDisableAllDuplicates: { items in disableMemories(items) },
                onEdit: { memory in
                    showingHealthSheet = false
                    editingMemory = memory
                }
            )
        }
        .confirmationDialog(
            L.string("chat.delete_confirm.title"),
            isPresented: Binding(
                get: { memoryPendingDeletion != nil },
                set: { if !$0 { memoryPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(L.string("common.delete"), role: .destructive) {
                if let memory = memoryPendingDeletion { delete(memory) }
                memoryPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L.string("memory.delete_confirm.message"))
        }
        .alert(L.string("common.error"), isPresented: $showErrorAlert) {
            Button(L.string("common.ok"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func groupedMemories(from items: [MemoryItem]) -> [(id: String, title: String, icon: String, items: [MemoryItem])] {
        switch listPresentation.groupingMode {
        case .flat:
            return [("all", "", "list.bullet", items)]
        case .byCategory:
            let grouped = Dictionary(grouping: items, by: \.category)
            return MemoryCategory.allCases.compactMap { category in
                guard let bucket = grouped[category], !bucket.isEmpty else { return nil }
                return ("cat:" + category.rawValue, category.localizedLabel, "tag", bucket)
            }
        case .byScope:
            var result: [(String, String, String, [MemoryItem])] = []
            let spaceItems = items.filter { $0.workspaceID == nil }
            if !spaceItems.isEmpty {
                result.append(("scope:space", L.string("memory.scope.space"), "globe", spaceItems))
            }
            let byWorkspace = Dictionary(grouping: items.filter { $0.workspaceID != nil }, by: { $0.workspaceID! })
            var handled = Set<UUID>()
            for workspace in workspaces {
                if let bucket = byWorkspace[workspace.id], !bucket.isEmpty {
                    result.append(("scope:" + workspace.id.uuidString, workspace.name, "folder", bucket))
                    handled.insert(workspace.id)
                }
            }
            let orphaned = byWorkspace
                .filter { !handled.contains($0.key) }
                .sorted { $0.key.uuidString < $1.key.uuidString }
                .flatMap(\.value)
            if !orphaned.isEmpty {
                result.append(("scope:missing", L.string("memory.scope.missing"), "questionmark.folder", orphaned))
            }
            return result
        }
    }

    private func memoryRow(_ memory: MemoryItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(memory.content)
                        .font(MeetTypography.listTitle)
                        .lineLimit(3)
                        .foregroundStyle(memory.isEnabled ? Color.primary : .secondary)
                    StatusBadge(
                        text: L.string(memory.isEnabled ? "memory.status.enabled" : "memory.status.disabled"),
                        color: memory.isEnabled ? MeetStatusColor.positive : .secondary
                    )
                    if listPresentation.groupingMode != .byCategory {
                        StatusBadge(text: memory.category.localizedLabel, color: .secondary)
                    }
                }
                Text(AppDate.string(from: memory.createdAt))
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            let toggleTint: Color = memory.isEnabled ? .secondary : MeetStatusColor.positive
            Button {
                toggleEnabled(memory)
            } label: {
                Text(L.string(memory.isEnabled ? "memory.disable" : "memory.enable"))
                    .foregroundStyle(toggleTint)
            }
            .buttonStyle(.bordered)
            .tint(toggleTint)
            .controlSize(.small)
            .fixedSize()
            .accessibilityLabel(L.format(memory.isEnabled ? "memory.disable.label" : "memory.enable.label", memory.content))
            .disabled(updatingEnabledIDs.contains(memory.id))
            Button {
                quoteMemoryInChat(memory)
            } label: {
                Image(systemName: "bubble.left.and.bubble.right")
            }
            .buttonStyle(.plain)
            .help(L.string("memory.action.quote_in_chat"))
            .accessibilityLabel(L.string("memory.action.quote_in_chat"))
            Button {
                promoteToKnowledge(memory)
            } label: {
                Image(systemName: "books.vertical")
            }
            .buttonStyle(.plain)
            .help(L.string("memory.promote_knowledge"))
            Button { editingMemory = memory } label: { Image(systemName: "square.and.pencil") }
                .buttonStyle(.plain).help(L.string("product.memory.edit"))
            Button(role: .destructive, action: { memoryPendingDeletion = memory }) {
                Image(systemName: "trash")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, MeetSpacing.xs)
    }

    private func quoteMemoryInChat(_ memory: MemoryItem) {
        let trimmed = memory.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let titleSeed = trimmed.components(separatedBy: .newlines).first ?? trimmed
        let title = titleSeed.count > 42 ? String(titleSeed.prefix(42)) + "…" : titleSeed
        let truncated = trimmed.count > 4_000
        let reference = ChatMessageReference(
            kind: "memory",
            title: "\(memory.category.localizedLabel) · \(title)",
            content: truncated ? String(trimmed.prefix(4_000)) : trimmed,
            truncated: truncated,
            sourceID: memory.id.uuidString
        )
        ProductRoute.open(space: space, page: "chat", references: [reference], appendToActiveSession: true)
    }

    private func load() async {
        guard let service = spaceScope.makeMemoryService() else {
            errorMessage = L.string("error.actionable.memory_load")
            showErrorAlert = true
            return
        }
        do {
            let query = searchText
            let loaded = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? try await service.getAll() : try await service.search(query, limit: Int.max, includeDisabled: true)
            guard !Task.isCancelled, spaceScope.isCurrent, query == searchText else { return }
            memories = loaded
        } catch {
            if !Task.isCancelled, spaceScope.isCurrent {
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.memory_load")
                showErrorAlert = true
            }
        }
    }

    private func addMemory() {
        let content = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !isAddingMemory else { return }
        let choice = newCategory
        let recipient = classificationProvider
        guard choice != .auto || recipient != nil else { return }
        let scope = newWorkspaceID
        isAddingMemory = true
        Task {
            defer { isAddingMemory = false }
            do {
                guard let service = spaceScope.makeMemoryService() else {
                    errorMessage = L.string("error.actionable.memory_change")
                    showErrorAlert = true
                    return
                }
                guard let category = await choice.category(for: content, recipient: recipient) else { return }
                guard !Task.isCancelled, spaceScope.isCurrent else { return }
                var item = MemoryItem(content: content, category: category)
                item.workspaceID = scope
                try await service.save(item)
                if newContent.trimmingCharacters(in: .whitespacesAndNewlines) == content {
                    newContent = ""
                }
                await load()
            } catch {
                if spaceScope.isCurrent {
                    errorMessage = L.actionableError(error, fallbackKey: "error.actionable.memory_change")
                    showErrorAlert = true
                }
            }
        }
    }

    private func promoteToKnowledge(_ memory: MemoryItem) {
        let trimmed = memory.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let firstLine = trimmed.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? trimmed
        let title = firstLine.count > 44 ? String(firstLine.prefix(44)) + "…" : firstLine
        knowledgeDraftToPromote = KnowledgeItem(
            title: title,
            content: trimmed,
            kind: .document,
            tags: ["Memory", memory.category.localizedLabel]
        )
    }

    private func toggleEnabled(_ memory: MemoryItem) {
        guard spaceScope.isCurrent else { return }
        guard let service = spaceScope.makeMemoryService() else {
            errorMessage = L.string("error.actionable.memory_change")
            showErrorAlert = true
            return
        }
        guard updatingEnabledIDs.insert(memory.id).inserted else { return }
        Task {
            defer { updatingEnabledIDs.remove(memory.id) }
            do {
                try await service.setEnabled(id: memory.id, enabled: !memory.isEnabled)
                await load()
            } catch {
                if spaceScope.isCurrent {
                    errorMessage = L.actionableError(error, fallbackKey: "error.actionable.memory_change")
                    showErrorAlert = true
                }
            }
        }
    }

    private func disableMemories(_ items: [MemoryItem]) {
        guard spaceScope.isCurrent else { return }
        guard let service = spaceScope.makeMemoryService() else {
            errorMessage = L.string("error.actionable.memory_change")
            showErrorAlert = true
            return
        }
        var seen = Set<UUID>()
        let targets = items.filter { $0.isEnabled && seen.insert($0.id).inserted && !updatingEnabledIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        let ids = targets.map(\.id)
        for id in ids { updatingEnabledIDs.insert(id) }
        Task {
            defer { for id in ids { updatingEnabledIDs.remove(id) } }
            do {
                for id in ids {
                    try await service.setEnabled(id: id, enabled: false)
                }
                await load()
            } catch {
                if spaceScope.isCurrent {
                    errorMessage = L.actionableError(error, fallbackKey: "error.actionable.memory_change")
                    showErrorAlert = true
                }
            }
        }
    }

    private func delete(_ memory: MemoryItem) {
        let service = spaceScope.makeMemoryService()
        Task {
            do {
                guard let service else {
                    errorMessage = L.string("error.actionable.memory_change")
                    showErrorAlert = true
                    return
                }
                try await service.delete(id: memory.id)
                await load()
            } catch {
                if spaceScope.isCurrent {
                    errorMessage = L.actionableError(error, fallbackKey: "error.actionable.memory_change")
                    showErrorAlert = true
                }
            }
        }
    }
}

// MARK: - Memory Health Sheet

private struct MemoryHealthSheet: View {
    let report: MemoryHealthReport
    let updatingIDs: Set<UUID>
    let onDisable: (MemoryItem) -> Void
    let onDisableAllDuplicates: ([MemoryItem]) -> Void
    let onEdit: (MemoryItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showingDisableAllConfirm = false

    private var uniqueDuplicates: [MemoryItem] {
        var seen = Set<UUID>()
        return report.duplicates.map(\.duplicate).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L.string("memory.health.title"), systemImage: "stethoscope")
                    .font(.title3.bold())
                Spacer()
                Button(L.string("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(L.string("memory.health.subtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)

            if report.issueCount == 0 {
                ContentUnavailableView(
                    L.string("memory.health.clean.title"),
                    systemImage: "checkmark.seal.fill",
                    description: Text(L.string("memory.health.clean.desc"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !report.duplicates.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(L.format("memory.health.duplicates.title", report.duplicates.count))
                                        .font(.headline)
                                    Spacer()
                                    if uniqueDuplicates.count > 1 {
                                        Button(L.string("memory.health.duplicates.disable_all")) {
                                            showingDisableAllConfirm = true
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                        .disabled(uniqueDuplicates.contains { updatingIDs.contains($0.id) })
                                    }
                                }
                                ForEach(report.duplicates) { pair in
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 6) {
                                            StatusBadge(text: pair.duplicate.category.localizedLabel, color: .orange)
                                            Text(AppDate.string(from: pair.duplicate.createdAt))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(pair.duplicate.content)
                                            .font(.callout)
                                            .lineLimit(3)
                                        Text(L.format("memory.health.duplicates.similar_to", Int((pair.similarity * 100).rounded()), pair.primary.content))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                        HStack(spacing: 8) {
                                            Button(L.string("memory.disable")) { onDisable(pair.duplicate) }
                                                .buttonStyle(.borderedProminent)
                                                .controlSize(.small)
                                                .disabled(updatingIDs.contains(pair.duplicate.id))
                                            Button(L.string("product.memory.edit")) { onEdit(pair.duplicate) }
                                                .buttonStyle(.bordered)
                                                .controlSize(.small)
                                        }
                                    }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                        if !report.stale.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L.format("memory.health.stale.title", report.stale.count))
                                    .font(.headline)
                                ForEach(report.stale) { item in
                                    HStack(alignment: .top, spacing: 10) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 6) {
                                                StatusBadge(text: item.category.localizedLabel, color: .secondary)
                                                Text(AppDate.string(from: item.createdAt))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Text(item.content)
                                                .font(.callout)
                                                .lineLimit(3)
                                        }
                                        Spacer()
                                        Button(L.string("memory.disable")) { onDisable(item) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                            .disabled(updatingIDs.contains(item.id))
                                        Button(L.string("product.memory.edit")) { onEdit(item) }
                                            .buttonStyle(.plain)
                                            .controlSize(.small)
                                    }
                                    .padding(10)
                                    .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(20)
        .resizableSheet(minWidth: 520, idealWidth: 600, minHeight: 420, idealHeight: 520)
        .confirmationDialog(
            L.string("memory.health.duplicates.disable_all.title"),
            isPresented: $showingDisableAllConfirm,
            titleVisibility: .visible
        ) {
            Button(L.string("memory.health.duplicates.disable_all.confirm"), role: .destructive) {
                onDisableAllDuplicates(uniqueDuplicates)
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            Text(L.format("memory.health.duplicates.disable_all.message", uniqueDuplicates.count))
        }
    }
}
