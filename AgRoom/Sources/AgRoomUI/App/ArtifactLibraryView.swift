import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import AgRoomCore

enum TaskArtifactFormatting {
    @MainActor static func size(_ bytes: Int64) -> String {
        guard bytes >= 1024 else { return L.format("product.artifact.bytes", Int(bytes)) }
        var value = Double(bytes) / 1024, unit = "KiB"
        for next in ["MiB", "GiB", "TiB", "PiB", "EiB"] where value >= 1024 { value /= 1024; unit = next }
        return String(format: "%.1f %@", value, unit)
    }
    @MainActor static func error(_ error: Error) -> String {
        if error is TaskArtifactError || error is MaintenanceError { return L.errorDescription(error) }
        return L.string("product.artifact.error.storage")
    }
}

struct ArtifactLibraryView: View {
    let store: TaskArtifactStore
    var includeHidden = false
    var embedded = false
    var roots: (TaskArtifactVersion) -> [URL] = { _ in [] }
    var onOpenSource: (TaskArtifactVersion) -> Void = { _ in }
    var onUse: (TaskArtifactVersion) -> Void = { _ in }
    var onContinue: (TaskArtifact, URL, TaskArtifactVersion) -> Void = { _, _, _ in }
    var onSaveToKnowledge: ((TaskArtifactVersion, @escaping @MainActor (String) -> Void) -> Void)? = nil
    var knowledgeService: (@MainActor () -> KnowledgeService?)? = nil
    var onKnowledgeSaved: ((UUID) -> Void)? = nil
    var noteStore: (@MainActor () -> NoteStore?)? = nil
    var onDraftMail: ((TaskArtifactVersion, @escaping @MainActor (String) -> Void) -> Void)? = nil
    var onCreateApp: ((TaskArtifactVersion, @escaping @MainActor (String) -> Void) -> Void)? = nil
    var initialVersionID: UUID? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var filter = TaskArtifactContentFilter.all
    @State private var items: [TaskArtifactVersion] = []
    @State private var categoryTree = LogicalCategoryTree()
    @State private var listPresentation = CategoryListPresentation(viewMode: .flat)
    @State private var collapsedCategories: Set<UUID> = []
    @State private var isUncategorizedCollapsed = false
    @State private var categoryNamePrompt: LogicalCategoryNamePrompt?
    @State private var categoryMoveRequest: LogicalCategoryMoveRequest?
    @State private var categoryPendingDeletion: LogicalCategory?
    @State private var dropTargetRow: LogicalTreeRowID?
    @State private var next: TaskArtifactLibraryPage.Cursor?

    private var dragCodec: LogicalCategoryDragCodec {
        LogicalCategoryDragCodec(domain: .artifacts, space: store.space)
    }

    static func supportsMiniAppGeneration(_ artifact: TaskArtifact) -> Bool {
        let ext = URL(fileURLWithPath: artifact.name).pathExtension.lowercased()
        return ["csv", "tsv", "json", "md", "markdown", "txt", "yaml", "yml"].contains(ext)
    }
    @State private var selectedID: UUID?
    @State private var selectedVersion: TaskArtifactVersion?
    @State private var summary: TaskArtifactLibrarySummary?
    @State private var cache: TaskArtifactCacheSummary?
    @State private var generation = UUID()
    @State private var visible = false
    @State private var loading = false
    @State private var mutating = false
    @State private var removing: TaskArtifact?
    @State private var clearingCache = false
    @State private var pruned = false
    @State private var appliedInitialVersion = false
    @State private var sourceAvailable: [UUID: Bool] = [:]
    @State private var errorText: String?
    @State private var knowledgeDraft: KnowledgeItem?
    @State private var savedKnowledgeID: UUID?
    @State private var savedNoteFeedback: String?
    private var key: String { "\(store.space.rawValue):\(filter.rawValue):\(includeHidden):\(search)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !embedded {
                HStack {
                    Text(L.string("product.artifact.library")).font(.title2.bold())
                    Text(L.string(store.space.nameKey)).foregroundStyle(store.space.tint)
                    Spacer()
                    Button(L.string("common.refresh")) { Task { await load(reset: true) } }.disabled(loading || mutating)
                    Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            if let summary {
                Text(L.format("product.artifact.library.summary", summary.versions, summary.retainedVersions, TaskArtifactFormatting.size(summary.retainedBytes)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField(L.string("product.artifact.library.search"), text: $search)
                    .accessibilityIdentifier("product.artifact.library.search")
                Picker(L.string("product.artifact.library.filter"), selection: $filter) {
                    ForEach(TaskArtifactContentFilter.allCases, id: \.self) { value in
                        Text(L.string("product.artifact.library.filter." + value.rawValue)).tag(value)
                    }
                }.frame(width: 220)
                Button {
                    categoryNamePrompt = LogicalCategoryNamePrompt(mode: .createRoot)
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
                .help(L.string("skills.category.new"))
                .accessibilityIdentifier("artifacts.category.new")

                Button {
                    let nextMode: CategoryListViewMode = listPresentation.viewMode == .tree ? .flat : .tree
                    let nextPresentation = CategoryListPresentation(viewMode: nextMode)
                    listPresentation = nextPresentation
                    Task { try? await store.saveListPresentation(nextPresentation) }
                } label: {
                    Image(systemName: listPresentation.viewMode == .tree ? "list.bullet" : "list.bullet.indent")
                }
                .buttonStyle(.borderless)
                .help(L.string(listPresentation.viewMode == .tree ? "skills.view.switch_flat" : "skills.view.switch_tree"))
                .accessibilityIdentifier("artifacts.view.toggle")
            }.disabled(mutating)
            HSplitView {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if listPresentation.viewMode == .tree && !categoryTree.categories.isEmpty {
                            let rows = artifactTreeRows
                            ForEach(rows) { treeRow in
                                switch treeRow.kind {
                                case .category(let category, let itemCount, let isExpanded, let hasChildren):
                                    let rowID = LogicalTreeRowID.category(category.id)
                                    LogicalCategoryRowView(
                                        category: category,
                                        itemCount: itemCount,
                                        isExpanded: isExpanded,
                                        hasChildren: hasChildren,
                                        depth: treeRow.depth,
                                        isFiltered: !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                        isDropTargeted: dropTargetRow == rowID,
                                        accessibilityPrefix: "artifacts",
                                        onToggleExpand: {
                                            if collapsedCategories.contains(category.id) { collapsedCategories.remove(category.id) }
                                            else { collapsedCategories.insert(category.id) }
                                        },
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
                                                onReorderEarlier: { reorderArtifactCategory(id: category.id, earlier: true) },
                                                onReorderLater: { reorderArtifactCategory(id: category.id, earlier: false) },
                                                onDelete: { categoryPendingDeletion = category }
                                            )
                                        }
                                    )
                                    .draggable(dragCodec.encodeCategory(category.id))
                                    .dropDestination(for: String.self) { values, _ in
                                        handleArtifactDrop(values, ontoCategory: category.id)
                                    } isTargeted: { targeted in
                                        if targeted { dropTargetRow = rowID }
                                        else if dropTargetRow == rowID { dropTargetRow = nil }
                                    }
                                case .uncategorized(let itemCount, let isExpanded):
                                    let rowID = LogicalTreeRowID.uncategorized
                                    LogicalUncategorizedRowView(
                                        itemCount: itemCount,
                                        isExpanded: isExpanded,
                                        isFiltered: !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                        isDropTargeted: dropTargetRow == rowID,
                                        accessibilityPrefix: "artifacts",
                                        onToggleExpand: { isUncategorizedCollapsed.toggle() }
                                    )
                                    .dropDestination(for: String.self) { values, _ in
                                        handleArtifactDropOntoUncategorized(values)
                                    } isTargeted: { targeted in
                                        if targeted { dropTargetRow = rowID }
                                        else if dropTargetRow == rowID { dropTargetRow = nil }
                                    }
                                case .monthHeader:
                                    EmptyView()
                                case .item(let record):
                                    artifactRowButton(record, depth: treeRow.depth, showCategoryBadge: false)
                                }
                            }
                        } else {
                            ForEach(items) { record in
                                artifactRowButton(record, depth: 0, showCategoryBadge: true)
                            }
                        }
                        if next != nil {
                            Button(L.string("product.artifact.more")) { Task { await load(reset: false) } }.disabled(loading || mutating)
                        }
                        if items.isEmpty && !loading && (listPresentation.viewMode == .flat || categoryTree.categories.isEmpty) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L.string("product.artifact.library.empty")).foregroundStyle(.secondary)
                                if filter != .all || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Button(L.string("filter.reset")) {
                                        filter = .all
                                        search = ""
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding()
                        }
                    }.padding(.trailing, 6)
                }.frame(minWidth: 230, idealWidth: 290, maxWidth: 350)
                ScrollView {
                    if let record = selectedVersion ?? items.first(where: { $0.id == selectedID }) {
                        VStack(alignment: .leading, spacing: 12) {
                            TaskArtifactsView(artifacts: [record.artifact], roots: roots(record), store: store,
                                onUse: { _ in onUse(record) }, onContinueSnapshot: { artifact, url in onContinue(artifact, url, record) },
                                onSelectVersion: { version in selectedVersion = version; selectedID = version.id }, onContinue: { _ in })
                                .id(record.id.uuidString + ":" + String(record.artifact.contentRetained == true))
                            Text(record.artifact.path).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                if sourceAvailable[record.id] == true {
                                    Button(L.string("product.tasks.open_source")) { openSource(record) }
                                } else {
                                    Text(L.string("product.artifact.library.source_missing")).font(.caption).foregroundStyle(.secondary)
                                }
                                if knowledgeService != nil || onSaveToKnowledge != nil {
                                    Button {
                                        errorText = nil
                                        if knowledgeService != nil {
                                            Task {
                                                do {
                                                    let draft = try await ArtifactLibraryHandoff.makeKnowledgeDraft(
                                                        record: record,
                                                        store: store,
                                                        roots: roots(record)
                                                    )
                                                    guard visible else { return }
                                                    knowledgeDraft = draft
                                                } catch {
                                                    if visible { errorText = ArtifactLibraryHandoff.errorMessage(for: error) }
                                                }
                                            }
                                        } else {
                                            onSaveToKnowledge?(record) { message in errorText = message }
                                        }
                                    } label: {
                                        Label(L.string("product.artifact.save_to_knowledge"), systemImage: "books.vertical")
                                    }
                                }
                                if let noteStore {
                                    Button {
                                        errorText = nil
                                        savedNoteFeedback = nil
                                        Task {
                                            do {
                                                guard let storeForNote = noteStore() else { throw ArtifactLibraryHandoff.HandoffError.unavailable }
                                                let body = try await ArtifactLibraryHandoff.makeNoteBody(
                                                    record: record,
                                                    store: store,
                                                    roots: roots(record)
                                                )
                                                _ = try await storeForNote.createQuickNote(text: body, image: nil, imageName: "", imageTitle: "")
                                                guard visible else { return }
                                                let message = L.string("team.artifacts.saved_to_note")
                                                savedNoteFeedback = message
                                                Task {
                                                    try? await Task.sleep(for: .seconds(3))
                                                    if savedNoteFeedback == message { savedNoteFeedback = nil }
                                                }
                                            } catch {
                                                if visible { errorText = ArtifactLibraryHandoff.errorMessage(for: error) }
                                            }
                                        }
                                    } label: {
                                        Label(L.string("product.artifact.save_to_note"), systemImage: "note.text")
                                    }
                                }
                                if let onDraftMail {
                                    Button {
                                        errorText = nil
                                        onDraftMail(record) { message in errorText = message }
                                    } label: {
                                        Label(L.string("product.artifact.draft_mail"), systemImage: "envelope")
                                    }
                                }
                                if let onCreateApp, Self.supportsMiniAppGeneration(record.artifact) {
                                    Button {
                                        errorText = nil
                                        onCreateApp(record) { message in errorText = message }
                                    } label: {
                                        Label(L.string("chat.action.create_app"), systemImage: "square.grid.3x3")
                                    }
                                }
                            }
                            if record.artifact.contentRetained == true {
                                Button(L.string("product.artifact.library.remove"), role: .destructive) { removing = record.artifact }
                                    .disabled(mutating).accessibilityIdentifier("product.artifact.library.remove")
                            }
                        }.padding(.leading, 8)
                            .task(id: record.id) {
                                do {
                                    let found = try await store.sourceSessionExists(for: record)
                                    guard visible, !Task.isCancelled else { return }
                                    sourceAvailable[record.id] = found
                                } catch { if visible, !Task.isCancelled { errorText = TaskArtifactFormatting.error(error) } }
                            }
                    } else { Text(L.string("product.artifact.library.select")).foregroundStyle(.secondary).padding(30) }
                }.frame(minWidth: 390)
            }
            HStack {
                if loading || mutating { ProgressView().controlSize(.small) }
                if let cache { Text(L.format("product.artifact.library.cache_summary", cache.files, TaskArtifactFormatting.size(cache.bytes))).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button(L.string("product.artifact.library.clear_cache")) { clearingCache = true }.disabled(mutating || loading)
            }
            Text(L.string("product.artifact.library.help")).font(.caption).foregroundStyle(.secondary)
            if let savedID = savedKnowledgeID {
                HStack(spacing: 8) {
                    Label(L.string("chat.knowledge.saved.toast"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                    if let onKnowledgeSaved {
                        Button(L.string("chat.knowledge.saved.open")) {
                            savedKnowledgeID = nil
                            onKnowledgeSaved(savedID)
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    Spacer()
                }
            }
            if let savedNoteFeedback {
                Label(savedNoteFeedback, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if let errorText { Text(errorText).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(embedded ? 0 : 20).resizableSheet(enabled: !embedded, minWidth: 840, idealWidth: 960, minHeight: 540, idealHeight: 680)
        .sheet(item: $knowledgeDraft) { draft in
            KnowledgeFormSheet(
                item: draft,
                sourceContext: .scoped(to: store.space),
                imageService: knowledgeService?(),
                space: store.space,
                isNewDraft: true
            ) { savedItem, assets in
                guard let service = knowledgeService?() else { throw SpaceServiceError.encodingFailed }
                try await service.saveWithAssets(savedItem, assets: assets)
                savedKnowledgeID = savedItem.id
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; generation = UUID() }
        .task(id: key) {
            do { try await Task.sleep(for: .milliseconds(180)); await load(reset: true) } catch {}
        }
        .onReceive(NotificationCenter.default.publisher(for: TaskArtifactStore.didChange).receive(on: RunLoop.main)) { notification in
            guard notification.object as? String == store.space.rawValue, !mutating, !loading, items.count <= 40 else { return }
            Task { await load(reset: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .agroomSpaceRestored).receive(on: RunLoop.main)) { _ in
            Task { await load(reset: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task {
                if let tree = try? await store.categoryTree() { categoryTree = tree }
                if let presentation = try? await store.listPresentation() { listPresentation = presentation }
            }
        }
        .sheet(item: $categoryNamePrompt) { prompt in
            LogicalCategoryNameSheet(prompt: prompt) { name in
                try await handleArtifactCategoryNameSubmit(prompt: prompt, name: name)
            }
        }
        .sheet(item: $categoryMoveRequest) { request in
            LogicalCategoryMoveSheet(tree: categoryTree, category: request.category) { targetParent in
                try await moveArtifactCategory(id: request.category.id, toParent: targetParent)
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
                if let category = categoryPendingDeletion { deleteArtifactCategory(category) }
                categoryPendingDeletion = nil
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: {
            if let category = categoryPendingDeletion {
                Text(LogicalCategoryErrorFormatter.deleteMessage(
                    for: category,
                    in: categoryTree,
                    itemPluralKey: "product.artifact.library"
                ))
            }
        }
        .confirmationDialog(L.string("product.artifact.library.remove"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(L.string("product.artifact.library.remove"), role: .destructive) {
                guard let artifact = removing else { return }
                removing = nil
                mutate { try await store.removeRetainedContents([artifact]) }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.artifact.library.remove_help")) }
        .confirmationDialog(L.string("product.artifact.library.clear_cache"), isPresented: $clearingCache) {
            Button(L.string("product.artifact.library.clear_cache"), role: .destructive) { mutate { try await store.clearPreviewCache() } }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.artifact.library.cache_help")) }
    }

    private func load(reset: Bool) async {
        guard visible else { return }
        let ticket = UUID(); generation = ticket; loading = true
        defer { if generation == ticket { loading = false } }
        do {
            let page = try await store.libraryPage(search: search, filter: filter, before: reset ? nil : next, includeHidden: includeHidden)
            let initial: TaskArtifactVersion?
            if !appliedInitialVersion, let initialVersionID { initial = try await store.version(id: initialVersionID, includeHidden: includeHidden) }
            else { initial = nil }
            let retainedSelection: TaskArtifactVersion?
            if reset, let selectedVersion { retainedSelection = try await store.version(id: selectedVersion.id, includeHidden: includeHidden) }
            else { retainedSelection = nil }
            let summary = try await store.librarySummary()
            let loadedTree = (try? await store.categoryTree()) ?? categoryTree
            let loadedPresentation = (try? await store.listPresentation()) ?? listPresentation
            var cache: TaskArtifactCacheSummary?
            var cacheError: String?
            if reset && !pruned {
                pruned = true
                do { try await store.pruneOrphanedPreviews() }
                catch TaskArtifactError.previewInUse { /* Active previews stay pinned. */ }
                catch { cacheError = TaskArtifactFormatting.error(error) }
            }
            do { cache = try await store.previewCacheSummary() }
            catch { cacheError = TaskArtifactFormatting.error(error) }
            guard visible, generation == ticket, !Task.isCancelled else { return }
            if reset { items = page.items; selectedVersion = retainedSelection }
            else { let existing = Set(items.map(\.id)); items += page.items.filter { !existing.contains($0.id) } }
            next = page.next; self.summary = summary; self.cache = cache
            categoryTree = loadedTree; listPresentation = loadedPresentation
            if !appliedInitialVersion {
                appliedInitialVersion = true
                if let initial { selectedVersion = initial; selectedID = initial.id }
                else if initialVersionID != nil { cacheError = L.string("product.artifact.error.unavailable") }
            }
            if selectedID == nil || (selectedVersion == nil && !items.contains(where: { $0.id == selectedID })) { selectedID = items.first?.id }
            errorText = cacheError
        } catch {
            guard visible, generation == ticket, !Task.isCancelled else { return }
            errorText = TaskArtifactFormatting.error(error)
        }
    }

    private var artifactTreeRows: [LogicalTreeRow<TaskArtifactVersion>] {
        categoryTree.visibleRows(
            items: items,
            itemKey: { $0.id.uuidString },
            collapsedCategories: collapsedCategories,
            isUncategorizedCollapsed: isUncategorizedCollapsed,
            searchQuery: search,
            matchesSearch: { record, query in
                record.artifact.name.localizedCaseInsensitiveContains(query)
                    || record.artifact.path.localizedCaseInsensitiveContains(query)
            },
            sort: { lhs, rhs in
                let lDate = lhs.artifact.createdAt ?? .distantPast
                let rDate = rhs.artifact.createdAt ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        )
    }

    private func artifactRowButton(_ record: TaskArtifactVersion, depth: Int, showCategoryBadge: Bool) -> some View {
        let categoryBreadcrumb: String? = if showCategoryBadge, let catID = categoryTree.categoryID(for: record.id) {
            categoryTree.breadcrumb(of: catID)
        } else {
            nil
        }
        return Button { selectedID = record.id; selectedVersion = nil } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(record.artifact.name).font(.headline).lineLimit(2)
                    Spacer()
                    Text(L.format("product.artifact.version", record.artifact.version ?? 1)).font(.caption)
                }
                Text(record.artifact.path).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                HStack(spacing: 6) {
                    if let date = record.artifact.createdAt { Text(date, format: .dateTime.year().month().day().hour().minute()) }
                    if let categoryBreadcrumb {
                        Label(categoryBreadcrumb, systemImage: "folder")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: record.artifact.contentRetained == true ? "doc.fill" : "link")
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(selectedID == record.id ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .padding(.leading, CGFloat(depth) * 14)
        .buttonStyle(.plain)
        .accessibilityIdentifier("product.artifact.library.select." + record.id.uuidString)
        .draggable(dragCodec.encodeItem(record.id.uuidString))
        .contextMenu {
            LogicalAssignCategoryMenu(
                tree: categoryTree,
                currentCategoryID: categoryTree.categoryID(for: record.id),
                onSelect: { target in
                    Task { await assignArtifact(record.id, to: target) }
                },
                onCreateNew: {
                    categoryNamePrompt = LogicalCategoryNamePrompt(
                        mode: .createAndAssign(itemKeys: [record.id.uuidString], displayLabel: record.artifact.name)
                    )
                }
            )
        }
    }

    private func handleArtifactCategoryNameSubmit(prompt: LogicalCategoryNamePrompt, name: String) async throws {
        switch prompt.mode {
        case .createRoot:
            categoryTree = try await store.mutateCategoryTree { tree in
                _ = try tree.createCategory(name: name, parentId: nil)
            }
            if listPresentation.viewMode != .tree {
                let next = CategoryListPresentation(viewMode: .tree)
                listPresentation = next
                try? await store.saveListPresentation(next)
            }
        case .createChild(let parentID, _):
            categoryTree = try await store.mutateCategoryTree { tree in
                _ = try tree.createCategory(name: name, parentId: parentID)
            }
            collapsedCategories.remove(parentID)
        case .createAndAssign(let itemKeys, _):
            let updated = try await store.mutateCategoryTree { tree in
                let created = try tree.createCategory(name: name, parentId: nil)
                try tree.assignMany(itemKeys, to: created.id, for: .artifacts)
            }
            categoryTree = updated
            if let first = itemKeys.first, let createdID = updated.categoryID(for: first) {
                collapsedCategories.remove(createdID)
            }
        case .rename(let categoryID, _):
            categoryTree = try await store.mutateCategoryTree { tree in
                try tree.renameCategory(id: categoryID, name: name)
            }
        }
    }

    private func moveArtifactCategory(id: UUID, toParent targetParent: UUID?) async throws {
        categoryTree = try await store.mutateCategoryTree { tree in
            try tree.moveCategory(id: id, toParent: targetParent)
        }
        if let targetParent { collapsedCategories.remove(targetParent) }
    }

    private func reorderArtifactCategory(id: UUID, earlier: Bool) {
        Task {
            do {
                categoryTree = try await store.mutateCategoryTree { tree in
                    try tree.reorderCategory(id: id, earlier: earlier)
                }
            } catch {
                errorText = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func deleteArtifactCategory(_ category: LogicalCategory) {
        Task {
            do {
                categoryTree = try await store.mutateCategoryTree { tree in
                    try tree.deleteCategory(id: category.id)
                }
            } catch {
                errorText = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func assignArtifact(_ id: UUID, to categoryID: UUID?) async {
        do {
            categoryTree = try await store.mutateCategoryTree { tree in
                try tree.assign(id.uuidString, to: categoryID, for: .artifacts)
            }
            if let categoryID { collapsedCategories.remove(categoryID) }
        } catch {
            errorText = LogicalCategoryErrorFormatter.describe(error)
        }
    }

    private func handleArtifactDrop(_ values: [String], ontoCategory targetCategoryID: UUID) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) { await assignArtifact(id, to: targetCategoryID) }
                case .category(let sourceID):
                    guard sourceID != targetCategoryID else { continue }
                    do { try await moveArtifactCategory(id: sourceID, toParent: targetCategoryID) }
                    catch { errorText = LogicalCategoryErrorFormatter.describe(error) }
                }
            }
        }
        return true
    }

    private func handleArtifactDropOntoUncategorized(_ values: [String]) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) { await assignArtifact(id, to: nil) }
                case .category(let sourceID):
                    do { try await moveArtifactCategory(id: sourceID, toParent: nil) }
                    catch { errorText = LogicalCategoryErrorFormatter.describe(error) }
                }
            }
        }
        return true
    }

    private func mutate(_ operation: @escaping @Sendable () async throws -> Void) {
        guard visible, !mutating else { return }
        mutating = true; errorText = nil
        Task {
            let failure: String?
            do { try await operation(); failure = nil }
            catch { failure = TaskArtifactFormatting.error(error) }
            guard visible else { return }
            mutating = false
            await load(reset: true)
            if let failure { errorText = failure }
        }
    }

    private func openSource(_ record: TaskArtifactVersion) {
        Task {
            do {
                let found = try await store.sourceSessionExists(for: record)
                guard visible, selectedID == record.id, !Task.isCancelled else { return }
                guard found else { sourceAvailable[record.id] = false; errorText = L.string("product.artifact.library.source_missing"); return }
                onOpenSource(record)
            } catch { if visible { errorText = TaskArtifactFormatting.error(error) } }
        }
    }
}

/// 产物库二次流转助手：通过 TaskArtifactStore 不可变快照读取内容，支持存入知识库或起草邮件（严格限定当前空间）。
@MainActor
enum ArtifactLibraryHandoff {
    enum HandoffError: Error {
        case unavailable
        case binaryForKnowledge
        case tooLargeForMail
    }

    static func errorMessage(for error: Error) -> String {
        switch error {
        case HandoffError.binaryForKnowledge:
            return L.string("product.artifact.handoff.binary_knowledge")
        case HandoffError.tooLargeForMail:
            return L.string("product.artifact.handoff.too_large_mail")
        case HandoffError.unavailable:
            return L.string("product.artifact.error.unavailable")
        default:
            return TaskArtifactFormatting.error(error)
        }
    }

    static func makeKnowledgeDraft(
        record: TaskArtifactVersion,
        store: TaskArtifactStore? = nil,
        roots: [URL] = []
    ) async throws -> KnowledgeItem {
        let payload = try await readPayload(for: record, store: store, roots: roots, maxCharacters: 60_000)
        guard case .text(let body) = payload else { throw HandoffError.binaryForKnowledge }
        let artifact = record.artifact
        return KnowledgeItem(
            title: artifact.name.isEmpty ? URL(fileURLWithPath: artifact.path).lastPathComponent : artifact.name,
            content: body,
            kind: .document,
            tags: ["Artifact"]
        )
    }

    static func makeNoteBody(
        record: TaskArtifactVersion,
        store: TaskArtifactStore? = nil,
        roots: [URL] = []
    ) async throws -> String {
        let payload = try await readPayload(for: record, store: store, roots: roots, maxCharacters: 40_000)
        guard case .text(let body) = payload else { throw HandoffError.binaryForKnowledge }
        let artifact = record.artifact
        let title = artifact.name.isEmpty ? URL(fileURLWithPath: artifact.path).lastPathComponent : artifact.name
        return title.isEmpty ? body : "# \(title)\n\n\(body)"
    }

    static func saveToKnowledge(
        record: TaskArtifactVersion,
        spaceScope: SpaceScope,
        store: TaskArtifactStore? = nil,
        roots: [URL] = [],
        onComplete: @escaping @MainActor (UUID) -> Void,
        onError: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        let space = spaceScope.space
        Task {
            guard spaceScope.selectedSpace == space,
                  let service = spaceScope.makeKnowledgeService() else {
                onError(L.string("product.artifact.save_to_knowledge.failed"))
                return
            }
            let effectiveStore = store ?? spaceScope.makeArtifactStore()
            do {
                let item = try await makeKnowledgeDraft(record: record, store: effectiveStore, roots: roots)
                try await service.save(item)
                guard !Task.isCancelled, spaceScope.selectedSpace == space else { return }
                onComplete(item.id)
            } catch {
                HubLogger.shared.warning("Artifact save to knowledge failed: \(HubLogger.safeErrorSummary(error))")
                if spaceScope.selectedSpace == space {
                    onError(errorMessage(for: error))
                }
            }
        }
    }

    static func draftMail(
        record: TaskArtifactVersion,
        spaceScope: SpaceScope,
        store: TaskArtifactStore? = nil,
        roots: [URL] = [],
        onError: @escaping @MainActor (String) -> Void = { _ in }
    ) {
        let space = spaceScope.space
        let artifact = record.artifact
        Task {
            guard spaceScope.selectedSpace == space,
                  let accounts = try? await spaceScope.makeMailAccountService()?.getAll(),
                  let account = accounts.first(where: { $0.isEnabled && !$0.isLocalArchive }) else {
                if spaceScope.selectedSpace == space {
                    onError(L.string("product.artifact.draft_mail.no_account"))
                }
                return
            }
            let effectiveStore = store ?? spaceScope.makeArtifactStore()
            let subject = artifact.name.isEmpty ? URL(fileURLWithPath: artifact.path).lastPathComponent : artifact.name
            let draft: MailDraft
            do {
                let payload = try await readPayload(for: record, store: effectiveStore, roots: roots, maxCharacters: 6_000)
                switch payload {
                case .text(let body):
                    draft = MailDraft(accountId: account.id, subject: subject, bodyText: body)
                case .binary(let filename, let mimeType, let data):
                    guard data.count <= MailDraftAttachment.maximumFileBytes else { throw HandoffError.tooLargeForMail }
                    let attachment = MailDraftAttachment(filename: filename, mimeType: mimeType, data: data)
                    try MailDraftAttachment.validate([attachment])
                    draft = MailDraft(accountId: account.id, subject: subject, bodyText: "", attachments: [attachment])
                }
            } catch {
                if spaceScope.selectedSpace == space {
                    onError(errorMessage(for: error))
                }
                return
            }
            guard !Task.isCancelled, spaceScope.selectedSpace == space else { return }
            let fromDesc = account.displayName.isEmpty ? account.emailAddress : "\(account.displayName) <\(account.emailAddress)>"
            MailComposeWindowCoordinator.shared.open(
                draft: draft,
                space: space,
                spaceScope: spaceScope,
                fromDescription: fromDesc,
                showAIPanel: true
            )
        }
    }

    private enum ArtifactPayload {
        case text(String)
        case binary(filename: String, mimeType: String, data: Data)
    }

    private static func readPayload(
        for record: TaskArtifactVersion,
        store: TaskArtifactStore?,
        roots: [URL],
        maxCharacters: Int
    ) async throws -> ArtifactPayload {
        let artifact = record.artifact
        let url: URL
        var pin: TaskArtifactPreviewPin?
        if artifact.versionID != nil {
            guard let store else { throw HandoffError.unavailable }
            let materialized = try await store.materialize(artifact)
            pin = try store.pinPreview(artifact, at: materialized)
            url = materialized
        } else {
            let candidate = URL(fileURLWithPath: artifact.path).standardizedFileURL.resolvingSymlinksInPath()
            let inRoots = roots.isEmpty || roots.contains {
                FileAreaService.isInside(candidate, root: $0.standardizedFileURL.resolvingSymlinksInPath())
            }
            guard inRoots,
                  let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else {
                throw HandoffError.unavailable
            }
            url = candidate
        }
        defer { pin?.release() }

        let data = try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: url, options: .mappedIfSafe)
        }.value
        let fallbackName = URL(fileURLWithPath: artifact.path).lastPathComponent
        let rawName = artifact.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = (rawName.isEmpty ? fallbackName : rawName)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        if data.count <= 2_000_000,
           !data.contains(0),
           let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            let excerpt = text.count > maxCharacters ? String(text.prefix(maxCharacters)) + "…" : text
            return .text(excerpt)
        }
        guard !data.isEmpty else { throw HandoffError.unavailable }
        let ext = URL(fileURLWithPath: filename).pathExtension
        let mime = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        return .binary(filename: filename.isEmpty ? "artifact" : filename, mimeType: mime, data: data)
    }
}
