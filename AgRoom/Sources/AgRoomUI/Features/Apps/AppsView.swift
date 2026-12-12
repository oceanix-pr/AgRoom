import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AgRoomCore

public struct AppsView: View {
    let spaceScope: SpaceScope
    private let space: AppSpace
    private let sourceID: String?
    @Environment(\.globalSearchText) private var search
    @State private var apps: [NativeAppSummary] = []
    @State private var retainedApps: [NativeAppSummary] = []
    @State private var categoryTree = LogicalCategoryTree()
    @State private var listPresentation = CategoryListPresentation()
    @State private var collapsedCategories: Set<UUID> = []
    @State private var isUncategorizedCollapsed = false
    @State private var categoryNamePrompt: LogicalCategoryNamePrompt?
    @State private var categoryMoveRequest: LogicalCategoryMoveRequest?
    @State private var categoryPendingDeletion: LogicalCategory?
    @State private var dropTargetRow: LogicalTreeRowID?
    @State private var pendingDrafts: [NativeAppPendingDraft] = []

    private var dragCodec: LogicalCategoryDragCodec {
        LogicalCategoryDragCodec(domain: .apps, space: space)
    }
    @State private var invalidDraftIDs: [UUID] = []
    @State private var discardingDraft: UUID?
    @State private var invalidIDs: [String] = []
    @State private var loading = false
    @State private var error: String?
    @State private var draft: NativeAppDraft?
    @State private var dataRestore: NativeAppRestoreDraft?
    @State private var mutation: CatalogMutation?
    @State private var busy = false
    @State private var pinnedRevision = 0
    @State private var showingTemplateGallery = false
    @State private var draftCenter = NativeAppDraftCenter.shared

    public init(hub: Hub, sourceID: String? = nil) {
        self.init(spaceScope: hub.scope(for: hub.spaceStore.current), sourceID: sourceID)
    }

    public init(spaceScope: SpaceScope, sourceID: String? = nil) {
        self.spaceScope = spaceScope
        self.space = spaceScope.space
        self.sourceID = sourceID
    }

    private struct CatalogMutation: Identifiable {
        enum Kind { case remove, restore }
        let id = UUID()
        let snapshot: NativeAppSnapshot
        let kind: Kind
    }
    private func emptyTemplateCard(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .meetIcon(.navigation)
                    .foregroundStyle(space.tint)
                    .frame(width: 28, height: 28)
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .meetIcon(.micro, weight: .regular)
                    .foregroundStyle(NavigationAppearance.supportingText)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveCardButtonStyle(cornerRadius: 10))
    }

    private var hasSearchQuery: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func appMatchesQuery(_ app: NativeAppSummary, _ query: String) -> Bool {
        let language = LanguageManager.shared.activeLanguageCode
        if app.name(language: language).localizedCaseInsensitiveContains(query)
            || app.summary(language: language).localizedCaseInsensitiveContains(query) {
            return true
        }
        if let catID = categoryTree.categoryID(for: app.id),
           categoryTree.breadcrumb(of: catID).localizedCaseInsensitiveContains(query) {
            return true
        }
        return false
    }

    private func compareApps(_ lhs: NativeAppSummary, _ rhs: NativeAppSummary) -> Bool {
        let language = LanguageManager.shared.activeLanguageCode
        return lhs.name(language: language).localizedStandardCompare(rhs.name(language: language)) == .orderedAscending
    }

    private var visibleApps: [NativeAppSummary] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return apps.filter { query.isEmpty || appMatchesQuery($0, query) }
            .sorted(by: compareApps)
    }

    public var body: some View {
        content
        .disabled(busy)
        .task(id: sourceID) {
            await reload()
            guard !Task.isCancelled, spaceScope.isCurrent else { return }
            if let sourceID {
                do {
                    guard let store = spaceScope.makeNativeAppStore() else { throw SpaceSearchError.unavailable }
                    let snapshot = try await store.load(id: sourceID)
                    guard !Task.isCancelled, spaceScope.isCurrent else { return }
                    try NativeAppWindowCoordinator.shared.open(snapshot: snapshot, space: space, spaceScope: spaceScope)
                } catch { self.error = L.errorDescription(error) }
            } else { consumeDraft() }
        }
        .onChange(of: draftCenter.version) { _, _ in Task { await reload(); consumeDraft() } }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task { await reloadCategoryPreferences() }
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
                    itemPluralKey: "nav.apps"
                ))
            }
        }
        .sheet(item: $draft, onDismiss: { consumeDraft() }) { draft in
            NativeAppInstallSheet(definition: draft.definition, space: space, store: spaceScope.makeNativeAppStore()) { snapshot, open in
                Task {
                    var cleanupFailed = false
                    if let id = draft.pendingID {
                        do {
                            guard let store = spaceScope.makeNativeAppDraftStore() else { throw NativeAppError(.unavailable) }
                            try await store.discard(id: id)
                        }
                        catch { cleanupFailed = true }
                    }
                    await reload()
                    if open {
                        do { try NativeAppWindowCoordinator.shared.open(snapshot: snapshot, space: space, spaceScope: spaceScope) }
                        catch { self.error = L.errorDescription(error) }
                    }
                    if cleanupFailed { error = L.string("apps.drafts.cleanupFailed") }
                }
            }
        }
        .sheet(item: $dataRestore) { draft in
            if let store = spaceScope.makeNativeAppStore() {
                NativeAppDataRestoreSheet(backup: draft.backup, store: store, space: space) { Task { await reload() } }
            }
        }
        .sheet(isPresented: $showingTemplateGallery) {
            templateGallerySheet
        }
        .confirmationDialog(L.string("apps.drafts.discard"), isPresented: Binding(
            get: { discardingDraft != nil }, set: { if !$0 { discardingDraft = nil } }
        ), titleVisibility: .visible) {
            Button(L.string("apps.drafts.discard"), role: .destructive) {
                guard let id = discardingDraft else { return }
                discardingDraft = nil
                Task {
                    do {
                        guard let store = spaceScope.makeNativeAppDraftStore() else { throw NativeAppError(.unavailable) }
                        try await store.discard(id: id); await reload()
                    }
                    catch { self.error = L.errorDescription(error) }
                }
            }
            Button(L.string("common.cancel"), role: .cancel) { discardingDraft = nil }
        } message: { Text(L.string("apps.drafts.discard.description")) }
        .alert(L.string(mutation?.kind == .remove ? "apps.remove" : "apps.restore"), isPresented: Binding(
            get: { mutation != nil }, set: { if !$0 { mutation = nil } }
        ), presenting: mutation) { operation in
            Button(L.string("common.cancel"), role: .cancel) { mutation = nil }
            if operation.kind == .remove, operation.snapshot.isInstalled {
                Button(L.string("apps.remove.keep")) { mutate(operation, keepData: true) }
            }
            Button(L.string(operation.kind == .remove ? "apps.remove.all" : "apps.restore"), role: .destructive) {
                mutate(operation, keepData: false)
            }
        } message: { operation in
            Text(L.string(operation.kind == .remove ? "apps.remove.message" : "apps.restore.message"))
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(L.string("nav.apps")).font(.headline)
                Text(L.string(space.nameKey)).font(.caption).foregroundStyle(space.tint)
                Spacer()
                if loading || busy { ProgressView().controlSize(.small) }
                Button {
                    categoryNamePrompt = LogicalCategoryNamePrompt(mode: .createRoot)
                } label: {
                    Label(L.string("skills.category.new"), systemImage: "folder.badge.plus")
                        .labelStyle(.iconOnly)
                        .frame(width: MeetLayout.rowActionSize, height: MeetLayout.rowActionSize)
                }
                .buttonStyle(.borderless)
                .help(L.string("skills.category.new"))
                .accessibilityIdentifier("apps.category.new")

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
                .help(L.string(listPresentation.viewMode == .tree ? "skills.view.switch_flat" : "skills.view.switch_tree"))
                .accessibilityIdentifier("apps.view.toggle")

                Button {
                    showingTemplateGallery = true
                } label: {
                    Label(L.string("apps.templates.gallery"), systemImage: "square.grid.2x2")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("apps.templates.gallery")

                Menu(L.string("apps.import"), systemImage: "square.and.arrow.down") {
                    Button(L.string("apps.import")) { importApp() }
                    Button(L.string("apps.data.import")) { importBackup() }
                }
                Button(L.string("apps.generate"), systemImage: "sparkles") {
                    startDesignConversation()
                }.buttonStyle(.borderedProminent)
            }.padding(16)
            Divider()
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(12) }
            if !invalidIDs.isEmpty {
                Text(L.format("apps.catalog.invalid", invalidIDs.joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled).padding(8)
                Button(L.string("apps.folder")) {
                    if let store = spaceScope.makeNativeAppStore() { NSWorkspace.shared.open(store.directoryURL) }
                }.padding(.bottom, 8)
            }
            pendingDraftsSection
            retainedAppsSection
            if apps.isEmpty, !loading {
                ScrollView {
                    VStack(spacing: 22) {
                        VStack(spacing: 10) {
                            Image(systemName: "square.grid.3x3")
                                .meetIcon(.hero, weight: .regular)
                                .foregroundStyle(space.tint)
                            Text(L.string("apps.empty"))
                                .font(.title2.bold())
                            Text(L.string("apps.empty.description"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 480)
                            Button {
                                startDesignConversation()
                            } label: {
                                Label(L.string("apps.empty.hero_cta"), systemImage: "sparkles")
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .padding(.top, 4)
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(L.string("apps.empty.templates_title"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button(L.string("apps.templates.browse_all")) {
                                    showingTemplateGallery = true
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                emptyTemplateCard(icon: "doc.text.magnifyingglass", title: L.string("scenario.app.quote")) {
                                    previewEstimateTemplate(quote: true)
                                }
                                emptyTemplateCard(icon: "clock.badge.checkmark", title: L.string("scenario.app.hours")) {
                                    previewEstimateTemplate(quote: false)
                                }
                                emptyTemplateCard(icon: "books.vertical", title: L.string("apps.template.knowledge")) {
                                    previewTemplate(knowledge: true)
                                }
                                emptyTemplateCard(icon: "note.text", title: L.string("apps.template.note")) {
                                    previewTemplate(knowledge: false)
                                }
                            }
                        }
                        .frame(maxWidth: 560)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            } else if visibleApps.isEmpty && (listPresentation.viewMode == .flat || categoryTree.categories.isEmpty || hasSearchQuery) {
                ContentUnavailableView.search(text: search)
            } else if listPresentation.viewMode == .tree && !categoryTree.categories.isEmpty {
                groupedAppsGrid
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 180), spacing: 28)], spacing: 28) {
                        ForEach(visibleApps) { app in appTile(app, showCategoryBadge: true) }
                    }.padding(32)
                }
            }
            HStack {
                Text(L.string("apps.backup.note")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }.help(L.string("apps.refresh"))
            }.padding(12)
        }
    }

    private var templateGallerySheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(L.string("apps.templates.gallery"), systemImage: "square.grid.2x2")
                    .font(.title3.bold())
                Text(L.string(space.nameKey))
                    .font(.caption)
                    .foregroundStyle(space.tint)
                Spacer()
                Button(L.string("common.close")) { showingTemplateGallery = false }
                    .keyboardShortcut(.cancelAction)
            }
            Text(L.string("apps.templates.gallery.subtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L.string("apps.template.section.productivity"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            emptyTemplateCard(icon: "doc.text.magnifyingglass", title: L.string("scenario.app.quote")) {
                                showingTemplateGallery = false; previewEstimateTemplate(quote: true)
                            }
                            emptyTemplateCard(icon: "clock.badge.checkmark", title: L.string("scenario.app.hours")) {
                                showingTemplateGallery = false; previewEstimateTemplate(quote: false)
                            }
                            emptyTemplateCard(icon: "books.vertical", title: L.string("apps.template.knowledge")) {
                                showingTemplateGallery = false; previewTemplate(knowledge: true)
                            }
                            emptyTemplateCard(icon: "note.text", title: L.string("apps.template.note")) {
                                showingTemplateGallery = false; previewTemplate(knowledge: false)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L.string("apps.template.section.developer"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            emptyTemplateCard(icon: "hammer", title: L.string("apps.template.workbench")) {
                                showingTemplateGallery = false; previewWorkbenchTemplate()
                            }
                            emptyTemplateCard(icon: "terminal", title: L.string("apps.template.python")) {
                                showingTemplateGallery = false; previewPythonTemplate()
                            }
                            emptyTemplateCard(icon: "cylinder.split.1x2", title: L.string("apps.template.database")) {
                                showingTemplateGallery = false; previewDatabaseTemplate()
                            }
                        }
                    }
                    DisclosureGroup(L.string("apps.template.section.examples")) {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            emptyTemplateCard(icon: "plus.forwardslash.minus", title: L.string("apps.template.calculator")) {
                                showingTemplateGallery = false; previewCalculatorTemplate()
                            }
                            emptyTemplateCard(icon: "slider.horizontal.3", title: L.string("apps.template.controls")) {
                                showingTemplateGallery = false; previewControlsTemplate()
                            }
                            emptyTemplateCard(icon: "square.grid.3x3.topleft.filled", title: L.string("apps.template.slidingPuzzle")) {
                                showingTemplateGallery = false; previewSlidingPuzzleTemplate()
                            }
                        }
                        .padding(.top, 8)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(20)
        .resizableSheet(minWidth: 540, idealWidth: 640, minHeight: 420, idealHeight: 520)
    }

    @ViewBuilder
    private var pendingDraftsSection: some View {
        if !pendingDrafts.isEmpty || !invalidDraftIDs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L.string("apps.drafts.title")).font(.headline)
                Text(L.string("apps.drafts.description")).font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(pendingDrafts) { pending in pendingDraftRow(pending) }
                        ForEach(invalidDraftIDs, id: \.self) { id in
                            HStack {
                                Text(L.string("apps.drafts.invalid")).foregroundStyle(.orange)
                                Spacer()
                                Button(L.string("apps.drafts.discard"), role: .destructive) { discardingDraft = id }
                            }
                        }
                    }
                }.frame(maxHeight: 210)
            }.padding(16)
            Divider()
        }
    }

    private func pendingDraftRow(_ pending: NativeAppPendingDraft) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(pending.definition.text(pending.definition.manifest.nameKey,
                    language: LanguageManager.shared.activeLanguageCode)).font(.callout.weight(.medium))
                Text(AppDate.string(from: pending.createdAt)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(L.string("apps.drafts.preview")) {
                draft = NativeAppDraft(definition: pending.definition, pendingID: pending.id)
            }
            if let sessionID = pending.sourceSessionID {
                Button(L.string("apps.drafts.source")) { ProductRoute.open(space: space, page: "chat", sessionID: sessionID) }
            }
            Button(L.string("apps.drafts.discard"), role: .destructive) { discardingDraft = pending.id }
        }
    }

    @ViewBuilder
    private var retainedAppsSection: some View {
        if !retainedApps.isEmpty {
            DisclosureGroup(L.format("apps.retained", retainedApps.count)) {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(retainedApps) { app in
                            HStack {
                                Text(app.name(language: LanguageManager.shared.activeLanguageCode))
                                Spacer()
                                Button(L.string("apps.reinstall")) { load(app.id) { draft = NativeAppDraft(definition: $0.definition) } }
                                Button(L.string("apps.data.export")) { exportBackup(app.id) }
                                Button(L.string("apps.remove.all"), role: .destructive) {
                                    load(app.id) { mutation = CatalogMutation(snapshot: $0, kind: .remove) }
                                }
                            }
                        }
                    }.padding(8)
                }.frame(maxHeight: 150)
            }.padding(.horizontal, 16)
        }
    }

    private var groupedAppsGrid: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty
        let byID = categoryTree.categoriesByID()
        var directApps: [UUID: [NativeAppSummary]] = [:]
        var uncategorized: [NativeAppSummary] = []
        for app in visibleApps {
            if let catID = categoryTree.categoryID(for: app.id), byID[catID] != nil {
                directApps[catID, default: []].append(app)
            } else {
                uncategorized.append(app)
            }
        }
        let orderedCategories = categoryTree.orderedEntries().filter { entry in
            guard isSearching else { return true }
            if categoryTree.breadcrumb(of: entry.category.id).localizedCaseInsensitiveContains(query) {
                return true
            }
            let descendants = categoryTree.descendantIDs(of: entry.category.id)
            return descendants.contains { !(directApps[$0] ?? []).isEmpty }
        }
        let allVisibleKeys = visibleApps.map(\.id)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(orderedCategories, id: \.category.id) { entry in
                    let category = entry.category
                    let ownApps = directApps[category.id] ?? []
                    let totalCount = categoryTree.itemCount(in: category.id, itemKeys: allVisibleKeys, recursive: true)
                    let isExpanded = isSearching || !collapsedCategories.contains(category.id)
                    let hasChildren = !ownApps.isEmpty || !categoryTree.children(of: category.id).isEmpty
                    let rowID = LogicalTreeRowID.category(category.id)
                    VStack(alignment: .leading, spacing: 12) {
                        LogicalCategoryRowView(
                            category: category,
                            itemCount: totalCount,
                            isExpanded: isExpanded,
                            hasChildren: hasChildren,
                            depth: entry.depth,
                            isFiltered: isSearching,
                            isDropTargeted: dropTargetRow == rowID,
                            accessibilityPrefix: "apps",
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

                        if isExpanded && !ownApps.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 180), spacing: 24)], spacing: 24) {
                                ForEach(ownApps) { app in appTile(app, showCategoryBadge: false) }
                            }
                            .padding(.leading, CGFloat(entry.depth + 1) * 14)
                        }
                    }
                }

                if !isSearching || !uncategorized.isEmpty {
                    let rowID = LogicalTreeRowID.uncategorized
                    let isExpanded = isSearching || !isUncategorizedCollapsed
                    VStack(alignment: .leading, spacing: 12) {
                        LogicalUncategorizedRowView(
                            itemCount: uncategorized.count,
                            isExpanded: isExpanded,
                            isFiltered: isSearching,
                            isDropTargeted: dropTargetRow == rowID,
                            accessibilityPrefix: "apps",
                            onToggleExpand: { isUncategorizedCollapsed.toggle() }
                        )
                        .dropDestination(for: String.self) { values, _ in
                            handleDropOntoUncategorized(values)
                        } isTargeted: { targeted in
                            if targeted { dropTargetRow = rowID }
                            else if dropTargetRow == rowID { dropTargetRow = nil }
                        }

                        if isExpanded && !uncategorized.isEmpty {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 180), spacing: 24)], spacing: 24) {
                                ForEach(uncategorized) { app in appTile(app, showCategoryBadge: false) }
                            }
                            .padding(.leading, 14)
                        }
                    }
                }
            }
            .padding(24)
        }
    }

    private func appTile(_ app: NativeAppSummary, showCategoryBadge: Bool = false) -> some View {
        let language = LanguageManager.shared.activeLanguageCode
        let tint = iconTint(app.iconColor)
        let _ = pinnedRevision
        let isPinned = MenuBarPinnedApps.isPinned(app.id, in: space)
        let categoryBreadcrumb: String? = if showCategoryBadge, let catID = categoryTree.categoryID(for: app.id) {
            categoryTree.breadcrumb(of: catID)
        } else {
            nil
        }
        return Button { load(app.id) { snapshot in try NativeAppWindowCoordinator.shared.open(snapshot: snapshot, space: space, spaceScope: spaceScope) } } label: {
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 20).fill(tint.gradient).frame(width: 76, height: 76)
                    .overlay(Image(systemName: NSImage(systemSymbolName: app.icon, accessibilityDescription: nil) != nil ? app.icon : "app")
                        .meetIcon(.hero, weight: .medium).foregroundStyle(.white))
                    .shadow(color: tint.opacity(0.18), radius: 6, y: 3)
                    .overlay(alignment: .topTrailing) {
                        if isPinned {
                            Image(systemName: "pin.circle.fill")
                                .meetIcon(.navigation)
                                .foregroundStyle(.white, space.tint)
                                .offset(x: 4, y: -4)
                                .help(L.string("apps.menubar.pinned"))
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if app.iconColorNeedsReset {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help(L.string("apps.icon.color.reset_needed"))
                        }
                    }
                Text(app.name(language: language)).font(.callout.weight(.medium)).lineLimit(2).multilineTextAlignment(.center)
                if let categoryBreadcrumb {
                    Label(categoryBreadcrumb, systemImage: "folder")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(categoryBreadcrumb)
                }
            }.frame(maxWidth: .infinity, minHeight: 118).contentShape(Rectangle())
        }.buttonStyle(.plain).help(app.summary(language: language))
            .accessibilityLabel(app.name(language: language))
            .draggable(dragCodec.encodeItem(app.id))
            .contextMenu {
                Button(L.string("apps.open")) { load(app.id) { try NativeAppWindowCoordinator.shared.open(snapshot: $0, space: space, spaceScope: spaceScope) } }
                Button(L.string(isPinned ? "apps.menubar.unpin" : "apps.menubar.pin")) {
                    MenuBarPinnedApps.toggle(app.id, in: space)
                    pinnedRevision += 1
                }
                LogicalAssignCategoryMenu(
                    tree: categoryTree,
                    currentCategoryID: categoryTree.categoryID(for: app.id),
                    onSelect: { target in
                        Task { await assignApp(app.id, to: target) }
                    },
                    onCreateNew: {
                        categoryNamePrompt = LogicalCategoryNamePrompt(
                            mode: .createAndAssign(itemKeys: [app.id], displayLabel: app.name(language: language))
                        )
                    }
                )
                Button(L.string("apps.preview")) { load(app.id) { draft = NativeAppDraft(definition: $0.definition) } }
                Button(L.string("apps.update")) { startDesignConversation(updating: app.id) }
                Menu(L.string("apps.icon.color"), systemImage: "paintpalette") {
                    ForEach(NativeAppIconColor.allCases, id: \.self) { color in
                        Button { setIconColor(color, app: app) } label: {
                            Label(L.string("apps.icon.color." + color.rawValue),
                                  systemImage: app.iconColor == color ? "checkmark.circle.fill" : "circle.fill")
                                .foregroundStyle(iconTint(color))
                        }
                    }
                }
                if ["quick-note", "knowledge-browser"].contains(app.id), app.version < 2 {
                    Button(L.string("apps.template.update")) { previewTemplate(knowledge: app.id == "knowledge-browser") }
                }
                Button(L.string("apps.export")) { load(app.id) { export($0.definition) } }
                Button(L.string("apps.data.export")) { exportBackup(app.id) }
                Button(L.string("apps.data.recovery")) { recovery(app.id) }
                Button(L.string("apps.restore")) { load(app.id) {
                    guard $0.hasPrevious else { throw NativeAppError(.missing) }
                    mutation = CatalogMutation(snapshot: $0, kind: .restore)
                } }
                Divider()
                Button(L.string("apps.remove"), role: .destructive) { load(app.id) { mutation = CatalogMutation(snapshot: $0, kind: .remove) } }
            }
    }

    private func iconTint(_ color: NativeAppIconColor) -> Color {
        switch color {
        case .space: space.tint
        case .blue: .blue
        case .teal: .teal
        case .green: .green
        case .orange: .orange
        case .rose: .pink
        case .purple: .purple
        case .gray: .gray
        }
    }

    private func setIconColor(_ color: NativeAppIconColor, app: NativeAppSummary) {
        guard let store = spaceScope.makeNativeAppStore(), !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await store.setIconColor(color, id: app.id); await reload() }
            catch { if spaceScope.isCurrent { self.error = L.errorDescription(error) } }
        }
    }

    private func startDesignConversation(updating id: String? = nil) {
        let prompt = id.map { L.format("apps.update.prompt", $0) } ?? L.string("apps.create.prompt")
        ProductRoute.open(space: space, page: "chat", draft: prompt)
    }

    private func reload() async {
        guard let store = spaceScope.makeNativeAppStore() else { error = L.string("apps.error.unavailable"); return }
        loading = true
        defer { loading = false }
        do {
            let catalog = try await store.catalog()
            guard let drafts = spaceScope.makeNativeAppDraftStore() else { throw NativeAppError(.unavailable) }
            let saved = try await drafts.catalog()
            let preferences = spaceScope.makeProductPreferencesService()
            var loadedTree = (try? await preferences?.categoryTree(for: .apps)) ?? LogicalCategoryTree()
            let loadedPresentation = (try? await preferences?.listPresentation(for: .apps)) ?? CategoryListPresentation()
            let existingIDs = Set(catalog.apps.map(\.id) + catalog.retainedApps.map(\.id))
            if loadedTree.pruneMissing(existingKeys: existingIDs), let preferences {
                if let pruned = try? await preferences.mutateCategoryTree(for: .apps, { _ = $0.pruneMissing(existingKeys: existingIDs) }) {
                    loadedTree = pruned
                }
            }
            guard !Task.isCancelled, spaceScope.isCurrent else { return }
            apps = catalog.apps; retainedApps = catalog.retainedApps; invalidIDs = catalog.invalidIDs; error = nil
            pendingDrafts = saved.drafts; invalidDraftIDs = saved.invalidIDs
            categoryTree = loadedTree; listPresentation = loadedPresentation
        } catch { if !Task.isCancelled { self.error = L.errorDescription(error) } }
    }

    private func reloadCategoryPreferences() async {
        guard spaceScope.isCurrent, let preferences = spaceScope.makeProductPreferencesService() else { return }
        if let loadedTree = try? await preferences.categoryTree(for: .apps) {
            categoryTree = loadedTree
        }
        if let loadedPresentation = try? await preferences.listPresentation(for: .apps) {
            listPresentation = loadedPresentation
        }
    }

    private func toggleViewMode() {
        let next = CategoryListPresentation(viewMode: listPresentation.viewMode == .tree ? .flat : .tree)
        listPresentation = next
        Task {
            do {
                try await spaceScope.makeProductPreferencesService()?.saveListPresentation(next, for: .apps)
            } catch {
                self.error = LogicalCategoryErrorFormatter.describe(error)
            }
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

    private func handleDrop(_ values: [String], ontoCategory targetCategoryID: UUID) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            for payload in payloads {
                switch payload {
                case .item(let key):
                    await assignApp(key, to: targetCategoryID)
                case .category(let sourceID):
                    guard sourceID != targetCategoryID else { continue }
                    do {
                        try await moveCategory(id: sourceID, toParent: targetCategoryID)
                    } catch {
                        self.error = LogicalCategoryErrorFormatter.describe(error)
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
                    await assignApp(key, to: nil)
                case .category(let sourceID):
                    do {
                        try await moveCategory(id: sourceID, toParent: nil)
                    } catch {
                        self.error = LogicalCategoryErrorFormatter.describe(error)
                    }
                }
            }
        }
        return true
    }

    private func handleCategoryNameSubmit(prompt: LogicalCategoryNamePrompt, name: String) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw SpaceServiceError.encodingFailed
        }
        switch prompt.mode {
        case .createRoot:
            categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                _ = try tree.createCategory(name: name, parentId: nil)
            }
        case .createChild(let parentID, _):
            categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                _ = try tree.createCategory(name: name, parentId: parentID)
            }
            revealCategoryInTree(parentID)
        case .createAndAssign(let itemKeys, _):
            let updated = try await preferences.mutateCategoryTree(for: .apps) { tree in
                let created = try tree.createCategory(name: name, parentId: nil)
                try tree.assignMany(itemKeys, to: created.id, for: .apps)
            }
            categoryTree = updated
            if let first = itemKeys.first, let createdID = updated.categoryID(for: first) {
                revealCategoryInTree(createdID)
            }
        case .rename(let categoryID, _):
            categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                try tree.renameCategory(id: categoryID, name: name)
            }
        }
    }

    private func moveCategory(id: UUID, toParent targetParent: UUID?) async throws {
        guard let preferences = spaceScope.makeProductPreferencesService() else {
            throw SpaceServiceError.encodingFailed
        }
        categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
            try tree.moveCategory(id: id, toParent: targetParent)
        }
        if let targetParent { revealCategoryInTree(targetParent) }
    }

    private func reorderCategory(id: UUID, earlier: Bool) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                    try tree.reorderCategory(id: id, earlier: earlier)
                }
            } catch {
                self.error = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func deleteCategory(_ category: LogicalCategory) {
        Task {
            do {
                guard let preferences = spaceScope.makeProductPreferencesService() else { return }
                categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                    try tree.deleteCategory(id: category.id)
                }
            } catch {
                self.error = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func assignApp(_ appID: String, to categoryID: UUID?) async {
        do {
            guard let preferences = spaceScope.makeProductPreferencesService() else { return }
            categoryTree = try await preferences.mutateCategoryTree(for: .apps) { tree in
                try tree.assign(appID, to: categoryID, for: .apps)
            }
            if let categoryID { revealCategoryInTree(categoryID) }
        } catch {
            self.error = LogicalCategoryErrorFormatter.describe(error)
        }
    }

    private func load(_ id: String, perform: @escaping @MainActor (NativeAppSnapshot) throws -> Void) {
        guard let store = spaceScope.makeNativeAppStore(), !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                let snapshot = try await store.loadIncludingRetained(id: id)
                guard spaceScope.isCurrent else { return }
                try perform(snapshot)
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func importApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let definition = try await NativeAppStore.importDefinition(from: url)
                guard spaceScope.isCurrent else { return }
                draft = NativeAppDraft(definition: definition)
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func export(_ definition: NativeAppDefinition) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = definition.id + ".zhiapp.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { try await Task.detached { try definition.encoded().write(to: url, options: .atomic) }.value }
            catch { self.error = L.errorDescription(error) }
        }
    }

    private func exportBackup(_ id: String) {
        guard let store = spaceScope.makeNativeAppStore(), !busy else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = id + ".zhiapp.backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                guard await NativeAppWindowCoordinator.shared.flush(space: space, id: id) else { throw NativeAppError(.storage) }
                let backup = try await store.backup(id: id, space: space)
                try await Task.detached { try backup.encoded().write(to: url, options: .atomic) }.value
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func importBackup() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let backup = try await NativeAppBackup.importSelectedFile(url)
                guard backup.space == space else { throw NativeAppError(.spaceMismatch) }
                guard spaceScope.isCurrent else { return }
                dataRestore = NativeAppRestoreDraft(backup: backup)
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func recovery(_ id: String) {
        guard let store = spaceScope.makeNativeAppStore(), !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            do {
                let backup = try await store.recoveryBackup(id: id, space: space)
                guard spaceScope.isCurrent else { return }
                dataRestore = NativeAppRestoreDraft(backup: backup)
            } catch let issue as NativeAppError where issue.code == .missing {
                do {
                    let url = try await store.rawRecoveryDirectory(id: id)
                    guard spaceScope.isCurrent else { return }
                    NSWorkspace.shared.open(url)
                } catch { self.error = L.errorDescription(error) }
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func previewWorkbenchTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.workbench()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewControlsTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.controls()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewCalculatorTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.calculator()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewSlidingPuzzleTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.slidingPuzzle()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewEstimateTemplate(quote: Bool) {
        do { draft = NativeAppDraft(definition: try quote ? NativeAppTemplates.quoteEstimate() : NativeAppTemplates.workHours()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewPythonTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.textStatistics()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewDatabaseTemplate() {
        do { draft = NativeAppDraft(definition: try NativeAppTemplates.databaseMetadata()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func previewTemplate(knowledge: Bool) {
        do { draft = NativeAppDraft(definition: try knowledge ? NativeAppTemplates.knowledge() : NativeAppTemplates.note()) }
        catch { self.error = L.errorDescription(error) }
    }

    private func consumeDraft() {
        guard draft == nil, dataRestore == nil, spaceScope.isCurrent else { return }
        if let id = draftCenter.request(for: space), let saved = pendingDrafts.first(where: { $0.id == id }) {
            draftCenter.consumeRequest(space: space)
            draft = NativeAppDraft(definition: saved.definition, pendingID: saved.id)
        }
    }

    private func mutate(_ operation: CatalogMutation, keepData: Bool) {
        guard let store = spaceScope.makeNativeAppStore(), !busy else { return }
        busy = true; mutation = nil
        Task {
            defer { busy = false }
            do {
                switch operation.kind {
                case .remove:
                    try await NativeAppWindowCoordinator.shared.pauseForDataChange(space: space, id: operation.snapshot.definition.id)
                    try await store.remove(id: operation.snapshot.definition.id, revision: operation.snapshot.revision, keepData: keepData)
                    NativeAppWindowCoordinator.shared.discard(space: space, id: operation.snapshot.definition.id)
                case .restore:
                    try await store.restore(id: operation.snapshot.definition.id, replacing: operation.snapshot.revision)
                }
                await reload()
            } catch {
                NativeAppWindowCoordinator.shared.resume(space: space, id: operation.snapshot.definition.id)
                self.error = L.errorDescription(error)
            }
        }
    }
}

struct NativeAppDraft: Identifiable {
    let id = UUID()
    let definition: NativeAppDefinition
    var pendingID: UUID? = nil
}

@MainActor
@Observable
final class NativeAppDraftCenter {
    static let shared = NativeAppDraftCenter()
    private var requests: [AppSpace: UUID] = [:]
    private(set) var version = 0
    func requestPreview(id: UUID, space: AppSpace) { requests[space] = id; version += 1 }
    func request(for space: AppSpace) -> UUID? { requests[space] }
    func consumeRequest(space: AppSpace) { requests[space] = nil }
}

struct NativeAppInstallSheet: View {
    let definition: NativeAppDefinition
    let space: AppSpace
    let store: NativeAppStore?
    let onInstall: (NativeAppSnapshot, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var model: NativeAppInstallation

    init(definition: NativeAppDefinition, space: AppSpace, store: NativeAppStore?,
         onInstall: @escaping (NativeAppSnapshot, Bool) -> Void) {
        self.definition = definition; self.space = space; self.store = store; self.onInstall = onInstall
        _model = State(initialValue: NativeAppInstallation(definition: definition, store: store))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(definition.text(definition.manifest.nameKey, language: LanguageManager.shared.activeLanguageCode)).font(.title2.bold())
                    Text(definition.text(definition.manifest.summaryKey, language: LanguageManager.shared.activeLanguageCode)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(L.string(space.nameKey)).foregroundStyle(space.tint)
            }
            Text(L.string("apps.preview.description")).font(.caption).foregroundStyle(.secondary)
            if let capabilities = definition.capabilities, !capabilities.isEmpty {
                DisclosureGroup(L.string("apps.capability.requested")) {
                    ForEach(capabilities.keys.sorted(), id: \.self) { key in
                        if let descriptor = NativeAppCapabilityCatalog.descriptor(capabilities[key]!) {
                            Text(L.string(descriptor.localizationKey)).font(.callout)
                        }
                    }
                    Text(L.string("apps.capability.installNote")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.current?.isInstalled == false { Text(L.string("apps.reinstall.description")).font(.callout).foregroundStyle(.orange) }
            NativeAppPreview(definition: definition, space: space)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            DisclosureGroup(L.string("apps.definition")) {
                ScrollView { Text(String(decoding: (try? definition.encoded()) ?? Data(), as: UTF8.self))
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 120)
            }
            if let current = model.current, !model.unchanged {
                Text(L.format("apps.update.versions", current.definition.manifest.version, definition.manifest.version))
                    .font(.callout).foregroundStyle(.orange)
                Text(L.string("apps.update.windows")).font(.caption).foregroundStyle(.secondary)
                DisclosureGroup(L.string("apps.update.changes")) {
                    ScrollView {
                        if let diff = model.diff { DiffTextView(diff: diff) }
                        else { Text(model.oldDefinitionJSON ?? "").font(.system(size: 11, design: .monospaced)).textSelection(.enabled) }
                    }.frame(height: 140)
                }
            }
            if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if model.saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.saving)
                if !model.unchanged {
                    Button(L.string(model.current == nil ? "apps.install" : "apps.update.install")) { install(open: false) }
                        .disabled(!model.ready || model.saving || model.error != nil)
                }
                Button(L.string(model.unchanged ? "apps.open" : (model.current == nil ? "apps.install.open" : "apps.update.install.open"))) {
                    install(open: true)
                }.buttonStyle(.borderedProminent).disabled(!model.ready || model.saving || model.error != nil)
            }
        }.padding(20).resizableSheet(minWidth: 680, idealWidth: 840, minHeight: 520, idealHeight: 700)
        .interactiveDismissDisabled(model.saving)
        .task { await model.load() }
    }

    private func install(open: Bool) {
        Task {
            do {
                let installed = try await model.confirmInstallation()
                onInstall(installed, open); dismiss()
            } catch { /* The installation model retains the actionable error. */ }
        }
    }
}

// MARK: - Menu Bar Pinned Mini-Apps

/// 原生小应用菜单栏固定管理：严格按空间隔离存储，点击菜单项直接独立窗口拉起，不缓存空间服务。
@MainActor
public enum MenuBarPinnedApps {
    public static let didChangeNotification = Notification.Name("agroom.apps.pinnedMenuBarChanged")

    private static func key(for space: AppSpace) -> String {
        "agroom.apps.pinnedMenuBar.\(space.rawValue)"
    }

    public static func pinnedIDs(for space: AppSpace) -> [String] {
        UserDefaults.standard.stringArray(forKey: key(for: space)) ?? []
    }

    public static func isPinned(_ appID: String, in space: AppSpace) -> Bool {
        pinnedIDs(for: space).contains(appID)
    }

    public static func toggle(_ appID: String, in space: AppSpace) {
        var current = pinnedIDs(for: space)
        if let idx = current.firstIndex(of: appID) {
            current.remove(at: idx)
        } else {
            current.append(appID)
        }
        UserDefaults.standard.set(current, forKey: key(for: space))
        NotificationCenter.default.post(name: didChangeNotification, object: space.rawValue)
    }

    public static func pinnedItems(hub: Hub, space: AppSpace) async -> [(id: String, title: String)] {
        let ids = pinnedIDs(for: space)
        guard !ids.isEmpty, let store = hub.makeNativeAppStore(for: space) else { return [] }
        guard let catalog = try? await store.catalog() else { return [] }
        let language = LanguageManager.shared.activeLanguageCode
        let byID = Dictionary(uniqueKeysWithValues: catalog.apps.map { ($0.id, $0.name(language: language)) })
        return ids.compactMap { id in byID[id].map { (id, $0) } }
    }

    public static func openPinned(appID: String, hub: Hub, space: AppSpace) {
        Task {
            await hub.prepare(space)
            guard hub.spaceStore.current == space,
                  let store = hub.makeNativeAppStore(for: space),
                  let snapshot = try? await store.load(id: appID) else { return }
            try? NativeAppWindowCoordinator.shared.open(
                snapshot: snapshot,
                space: space,
                spaceScope: hub.scope(for: space)
            )
        }
    }
}
