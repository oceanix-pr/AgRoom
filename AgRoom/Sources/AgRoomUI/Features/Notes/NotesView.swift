import SwiftUI
import AVKit
import ImageIO
import UniformTypeIdentifiers
import AgRoomCore
import MeetingDetailKit

struct NotesView: View {
    private struct ListQuery: Equatable { let search: String; let archived: Bool }
    private enum NoteQuickFilter: String, CaseIterable, Identifiable {
        case all, openTodos, meetings, pinned
        var id: String { rawValue }
        var titleKey: String {
            switch self {
            case .all: "notes.filter.all"
            case .openTodos: "notes.filter.todos"
            case .meetings: "notes.filter.meetings"
            case .pinned: "notes.filter.pinned"
            }
        }
    }
    private enum NoteSection: String, CaseIterable, Identifiable {
        case body, summary, todos
        var id: String { rawValue }
    }
    @Bindable var model: NotesModel
    @Environment(\.globalSearchText) private var search
    @Environment(\.clearGlobalSearch) private var clearGlobalSearch
    @State private var quickFilter: NoteQuickFilter = .all
    @State private var settingsPage: NotesSettingsView.Page?
    @State private var showingTools = false
    @State private var showingDataSettings = false
    @State private var removingMedia: NoteMedia?
    @State private var transcriptOptions = NoteTranscriptOptions()
    @State private var showingAttachments = false
    @State private var previewVideo: NoteMedia?
    private let initialSection: String?
    @State private var noteSection: NoteSection = .body
    @State private var meetingSection: MeetingSection = .transcript
    @State private var transcriptJump: NoteTranscriptJump?
    @State private var showingMetadata = false
    @State private var showingLanguages = false
    @State private var previewingFrame: NoteVisualFrame?
    @State private var deletingNote: WorkNote?
    @State private var reminder: NoteTodo?
    @State private var editingTodo: NoteTodo?
    @State private var collapsedMonths = Set<Date>()
    @State private var collapsedCategories = Set<UUID>()
    @State private var isUncategorizedCollapsed = false
    @State private var selectedTreeRow: LogicalTreeRowID?
    @State private var categoryNamePrompt: LogicalCategoryNamePrompt?
    @State private var categoryMoveRequest: LogicalCategoryMoveRequest?
    @State private var categoryPendingDeletion: LogicalCategory?
    @State private var dropTargetRow: LogicalTreeRowID?
    @State private var batchMode = false
    @State private var listWidth = SplitColumnWidth.snapshot(key: "agroom.notes.listWidth", defaultValue: 320, range: 240...480)

    private var dragCodec: LogicalCategoryDragCodec {
        LogicalCategoryDragCodec(domain: .notes, space: model.space)
    }


    init(model: NotesModel, initialTab: String? = nil) {
        self.model = model
        self.initialSection = initialTab
        self._noteSection = State(initialValue: Self.noteTab(initialTab))
        self._meetingSection = State(initialValue: Self.meetingTab(initialTab))
    }

    var body: some View {
        GeometryReader { geo in
            let widths = SplitWidths.resolve(available: Double(geo.size.width), dividers: 1, columns: [
                .init(width: listWidth, range: 240...480),
                .init(width: 0, range: 360...(.infinity), flexible: true)
            ])
            HStack(spacing: 0) {
                noteList.frame(width: widths[0])
                SplitDivider(columnWidth: $listWidth, range: 240...480, persistKey: "agroom.notes.listWidth", direction: 1)
                Group {
                    if model.draft != nil { editor }
                    else {
                        ContentUnavailableView {
                            Label { Text(L.string("nav.notes")).font(MeetTypography.pageTitle) }
                                icon: { Image(systemName: "note.text") }
                        } description: {
                            Text(L.string("notes.empty")).readingBodyFont()
                        } actions: {
                            VStack(spacing: 10) {
                                ViewThatFits(in: .horizontal) {
                                    HStack { recordingActions }.fixedSize()
                                    VStack { recordingActions }
                                }
                                ViewThatFits(in: .horizontal) {
                                    HStack { importActions }.fixedSize()
                                    VStack { importActions }
                                }
                            }.disabled(model.busy || model.recording)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(MeetTypography.control)
        .dropDestination(for: URL.self) { urls, _ in model.importDropped(urls); return !urls.isEmpty }
        .focusedSceneValue(\.notesMenuActions, NotesMenuActions(
            enabled: !model.busy && !model.recording,
            create: { model.captureDraft = QuickNoteCapture() },
            save: { Task { await model.saveCurrentEdits() } },
            importFile: { model.importFile() }, export: { model.export() }))
        .task { await model.loadTranscriptionSettings() }
        .onChange(of: search, initial: true) { _, value in model.search = value }
        .onChange(of: model.draft?.id) {
            showingLanguages = false
            transcriptOptions = NoteTranscriptOptions()
            previewingFrame = nil
            noteSection = Self.noteTab(initialSection)
            if let jump = transcriptJump, jump.noteID == model.draft?.id { meetingSection = .transcript }
            else { meetingSection = Self.meetingTab(initialSection); transcriptJump = nil }
        }
        .task(id: ListQuery(search: model.search, archived: model.archived)) {
            await reloadAndHydrate()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductPreferencesService.didChange)) { _ in
            Task { await model.reloadCategoryPreferences() }
        }
        .onChange(of: model.listPresentation.groupingMode) { _, mode in
            handleGroupingModeChange(mode)
        }
        .onDisappear { model.leave() }
        .sheet(item: $model.captureDraft) { draft in QuickNoteCaptureSheet(model: model, capture: draft) }
        .sheet(item: $model.pendingCleanup) { plan in NoteSourceCleanupPreview(model: model,plan: plan) }
        .sheet(item: $model.pendingMerge) { plan in NoteRecordingMergePreview(model: model,plan: plan) }
        .sheet(item: $model.pendingWorkflow) { plan in NotesWorkflowPreview(model: model, plan: plan) }
        .onChange(of: model.pendingWorkflow?.id) { if model.pendingWorkflow != nil { showingTools = false } }
        .sheet(isPresented: $showingAttachments) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L.string("notes.media")).font(MeetTypography.sectionTitle)
                    Spacer()
                    Button(L.string("notes.import")) { model.importFile() }
                    Button(L.string("notes.close")) { showingAttachments = false }
                }
                attachments
            }.padding(16).resizableSheet(minWidth: 480, idealWidth: 620, minHeight: 320, idealHeight: 440)
            .sheet(item: $previewVideo) { video in
                VStack {
                    if let player = model.player, model.playbackMediaID == video.id { VideoPlayer(player: player) }
                    else if let error = model.error { Text(error) } else { ProgressView() }
                    Button(L.string("notes.close")) { previewVideo = nil }.keyboardShortcut(.cancelAction)
                }.padding().resizableSheet(minWidth: 480, idealWidth: 840, minHeight: 320, idealHeight: 560)
            }
        }
        .sheet(isPresented: $showingMetadata) {
            noteMetadataSheet
        }
        .modifier(NotesCategoryModalsModifier(
            categoryNamePrompt: $categoryNamePrompt,
            categoryMoveRequest: $categoryMoveRequest,
            categoryPendingDeletion: $categoryPendingDeletion,
            tree: model.categoryTree,
            onNameSubmit: { prompt, name in try await handleCategoryNameSubmit(prompt: prompt, name: name) },
            onMove: { id, parent in try await moveCategory(id: id, toParent: parent) },
            onDelete: { deleteCategory($0) }
        ))
        .sheet(isPresented: $model.speechPanel) { NoteSpeechPanel(model: model) }
        .sheet(isPresented: Binding(get: { previewingFrame != nil }, set: { if !$0 { previewingFrame = nil } })) {
            if let frame = previewingFrame, let image = NSImage(data: frame.jpeg) {
                VStack {
                    Image(nsImage: image).resizable().scaledToFit()
                    HStack {
                        Text(Duration.seconds(frame.seconds).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                        Spacer()
                        Button(L.string("notes.close")) { previewingFrame = nil }.keyboardShortcut(.cancelAction)
                    }
                }.padding().resizableSheet(minWidth: 420, idealWidth: 760, minHeight: 280, idealHeight: 500)
            }
        }
        .sheet(item: $editingTodo) { todo in NoteTodoEditor(todo: todo) { updated in
            if let index = model.draft?.todos.firstIndex(where: { $0.id == todo.id }) {
                if let updated { model.draft?.todos[index] = updated } else { model.draft?.todos.remove(at: index) }
                model.scheduleDraftSave(immediate: true)
            }
        } }
        .sheet(isPresented: Binding(get: { settingsPage != nil }, set: { if !$0 { settingsPage = nil } })) {
            VStack(spacing: 0) {
                HStack {
                    Text(L.string("notes.settings.title")).font(MeetTypography.sectionTitle)
                    Spacer()
                    Button(L.string("notes.close")) { settingsPage = nil }
                }.padding(16)
                NotesSettingsView(model: model, page: settingsPage ?? .transcription)
            }.resizableSheet(minWidth: 600, idealWidth: 720, minHeight: 480, idealHeight: 700)
        }
        .sheet(isPresented: $showingDataSettings) { SettingsView(spaceScope: model.spaceScope, notesModel: model, initialTab: .data).resizableSheet(minWidth: 760, idealWidth: 960, minHeight: 560, idealHeight: 720) }
        .sheet(isPresented: $showingTools) { NotesToolsView(model: model, page: .operations) }
        .sheet(item: $model.imageSelection) { item in NoteImageEditor(selection: item, save: model.saveEditedImage, pin: model.pinImage) }
        .sheet(item: Binding(get: { showingTools ? nil : model.pendingImport }, set: { model.pendingImport = $0; if $0 == nil { model.protectedPackages = [] } })) { package in NoteImportPreview(model: model, package: package) }
        .confirmationDialog(L.string("notes.media.delete.confirm"), isPresented: Binding(get: { removingMedia != nil }, set: { if !$0 { removingMedia = nil } }), titleVisibility: .visible) {
            Button(L.string("notes.delete"), role: .destructive) { if let removingMedia { model.removeMedia(removingMedia) }; removingMedia = nil }
        }
        .alert(L.string("notes.error.title"), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button(L.string("notes.ok")) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog(L.string("notes.delete.confirm"), isPresented: Binding(get: { deletingNote != nil }, set: { if !$0 { deletingNote = nil } }), titleVisibility: .visible) {
            if let note = deletingNote {
                Button(L.string("notes.delete"), role: .destructive) {
                    deletingNote = nil
                    Task { await model.remove(note) }
                }
            }
        } message: { Text(deletingNote?.title ?? "") }
        .confirmationDialog(L.string("notes.reminder.confirm"), isPresented: Binding(get: { reminder != nil }, set: { if !$0 { reminder = nil } }), titleVisibility: .visible) {
            if let reminder {
                Button(reminder.title) { model.sendReminder(reminder.id); self.reminder = nil }
            }
        }
    }

    private var noteMetadataSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L.string("notes.metadata.title"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 10)
            Divider()
            Form {
                Section {
                    TextField(L.string("notes.title"), text: binding(\.title))
                    TextField(L.string("notes.tags"), text: binding(\.tags))
                    if let noteID = model.draft?.id {
                        Picker(L.string("category.label"), selection: Binding<UUID?>(
                            get: { model.categoryTree.categoryID(for: noteID) },
                            set: { target in Task { await model.assignNotes([noteID], to: target) } }
                        )) {
                            Text(L.string("skills.category.uncategorized")).tag(UUID?.none)
                            ForEach(model.categoryTree.orderedEntries(), id: \.category.id) { entry in
                                Text(model.categoryTree.breadcrumb(of: entry.category.id))
                                    .tag(Optional(entry.category.id))
                            }
                        }
                    }
                }
                if isMeeting {
                    Section {
                        writtenContent(showHeading: true)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button(L.string("notes.cancel")) { showingMetadata = false }.keyboardShortcut(.cancelAction)
                Button(L.string("notes.save")) { Task { if await model.save() { showingMetadata = false } } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .resizableSheet(
            minWidth: 420,
            idealWidth: isMeeting ? 540 : 440,
            minHeight: isMeeting ? 360 : 250,
            idealHeight: isMeeting ? 460 : 270
        )
    }

    private func reloadAndHydrate() async {
        await model.reload()
        if model.listPresentation.groupingMode == .byCategory {
            await hydrateExpandedCategories()
        }
    }

    private func handleGroupingModeChange(_ mode: NotesListGroupingMode) {
        if mode == .byCategory {
            Task { await hydrateExpandedCategories() }
        } else {
            model.activeCategoryIDForNewNote = nil
        }
    }

    private var filteredNotes: [WorkNote] {
        switch quickFilter {
        case .all:
            model.notes
        case .openTodos:
            model.notes.filter { $0.todos.contains { !$0.completed } }
        case .meetings:
            model.notes.filter { $0.entryType != .note }
        case .pinned:
            model.notes.filter(\.pinned)
        }
    }

    private var monthGroups: [(month: Date, notes: [WorkNote])] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: filteredNotes) { calendar.dateInterval(of: .month, for: $0.createdAt)?.start ?? $0.createdAt }
        return groups.keys.sorted(by: >).map { month in
            (month, groups[month, default: []].sorted {
                if $0.pinned != $1.pinned { return $0.pinned }
                return $0.createdAt > $1.createdAt
            })
        }
    }

    private var hasQuickFilters: Bool {
        quickFilter != .all || model.notes.contains {
            $0.pinned || $0.entryType != .note || $0.todos.contains { !$0.completed }
        }
    }

    private var noteQuickFilterBar: some View {
        let openTodoCount = model.notes.filter { $0.todos.contains { !$0.completed } }.count
        let meetingCount = model.notes.filter { $0.entryType != .note }.count
        let pinnedCount = model.notes.filter(\.pinned).count
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                noteFilterChip(.all, count: nil)
                if openTodoCount > 0 || quickFilter == .openTodos {
                    noteFilterChip(.openTodos, count: openTodoCount)
                }
                if meetingCount > 0 || quickFilter == .meetings {
                    noteFilterChip(.meetings, count: meetingCount)
                }
                if pinnedCount > 0 || quickFilter == .pinned {
                    noteFilterChip(.pinned, count: pinnedCount)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private func noteFilterChip(_ filter: NoteQuickFilter, count: Int?) -> some View {
        let isSelected = quickFilter == filter
        return Button {
            quickFilter = filter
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

    @ViewBuilder private var recordingActions: some View {
        Button(L.string("notes.meeting.online"), systemImage: "video") { Task { await model.startMeeting(.mixed) } }
        Button(L.string("notes.meeting.inPerson"), systemImage: "mic") { Task { await model.startMeeting(.microphone) } }
    }

    @ViewBuilder private var importActions: some View {
        Button(L.string("notes.meeting.import.short"), systemImage: "square.and.arrow.down") { model.importMeetings() }
            .help(L.string("notes.meeting.import"))
        Button(L.string("notes.meeting.write"), systemImage: "square.and.pencil") { model.captureDraft = QuickNoteCapture() }
    }

    private var hasSearchQuery: Bool {
        !model.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isCategoryView: Bool {
        model.listPresentation.groupingMode == .byCategory
    }

    private func compareNotes(_ lhs: WorkNote, _ rhs: WorkNote) -> Bool {
        if lhs.pinned != rhs.pinned { return lhs.pinned }
        return lhs.createdAt > rhs.createdAt
    }

    private var categoryTreeRows: [LogicalTreeRow<WorkNote>] {
        let useExactCounts = !hasSearchQuery && quickFilter == .all
        let exact = useExactCounts ? model.categoryCountsForCurrentView() : nil
        let calendar = Calendar.current
        let monthBucketer: ((WorkNote) -> Date)? = model.listPresentation.groupByMonthWithinCategory
            ? { calendar.dateInterval(of: .month, for: $0.createdAt)?.start ?? $0.createdAt }
            : nil
        return model.categoryTree.visibleRows(
            items: filteredNotes,
            itemKey: { $0.id.uuidString },
            collapsedCategories: collapsedCategories,
            isUncategorizedCollapsed: isUncategorizedCollapsed,
            searchQuery: model.search,
            isFiltered: quickFilter != .all,
            matchesSearch: { note, query in note.searchText.localizedCaseInsensitiveContains(query) },
            sort: compareNotes,
            overrideCounts: exact?.categories,
            overrideUncategorizedCount: exact?.uncategorized,
            monthBucket: monthBucketer,
            showFlatWhenNoCategories: false
        )
    }

    private var noteList: some View {
        let sameTitles = Dictionary(grouping: model.notes, by: \.title).values.filter { $0.count > 1 }
        let numbers = Dictionary(uniqueKeysWithValues: sameTitles.flatMap { group in
            group.sorted { $0.id.uuidString < $1.id.uuidString }.enumerated().map { ($0.element.id, $0.offset + 1) }
        })
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(L.string("nav.notes")).font(MeetTypography.sectionTitle)
                Spacer()
                Button {
                    categoryNamePrompt = LogicalCategoryNamePrompt(mode: .createRoot)
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel(L.string("skills.category.new"))
                .help(L.string("skills.category.new"))
                .accessibilityIdentifier("notes.category.new")

                Button {
                    let nextMode: NotesListGroupingMode = isCategoryView ? .byMonth : .byCategory
                    var next = model.listPresentation
                    next.groupingMode = nextMode
                    Task { await model.saveListPresentation(next) }
                } label: {
                    Image(systemName: isCategoryView ? "calendar" : "list.bullet.indent")
                }
                .accessibilityLabel(L.string(isCategoryView ? "notes.view.switch_month" : "notes.view.switch_category"))
                .help(L.string(isCategoryView ? "notes.view.switch_month" : "notes.view.switch_category"))
                .accessibilityIdentifier("notes.view.toggle")

                Button { model.captureDraft = QuickNoteCapture() } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel(L.string("notes.new")).help(L.string("notes.new"))
                Menu {
                    Button(L.string("notes.meeting.import")) { model.importMeetings() }
                    Button(L.string("notes.portability")) { showingTools = true }
                } label: { Image(systemName: "square.and.arrow.down") }.menuStyle(.borderlessButton).fixedSize().help(L.string("notes.meeting.import"))
                Menu {
                    Button(L.string("notes.import")) { model.importFile() }.disabled(model.draft == nil)
                    Button(L.string("notes.screenshot.selection")) { model.captureSelection() }.disabled(model.draft == nil)
                    Toggle(L.string("notes.archived"), isOn: $model.archived)
                    Toggle(L.string("notes.batch.select"), isOn: $batchMode)
                    if isCategoryView {
                        Toggle(L.string("notes.view.month_within_category"), isOn: Binding(
                            get: { model.listPresentation.groupByMonthWithinCategory },
                            set: { value in
                                var next = model.listPresentation
                                next.groupByMonthWithinCategory = value
                                Task { await model.saveListPresentation(next) }
                            }
                        ))
                    }
                    Button(L.string("notes.paste.new")) { model.pasteNote() }
                    if !model.batchSelection.isEmpty {
                        let selectedIDs = Array(model.batchSelection)
                        LogicalAssignCategoryMenu(
                            tree: model.categoryTree,
                            currentCategoryID: nil,
                            showsCurrentCheckmark: false,
                            titleKey: "notes.batch.move_category",
                            onSelect: { target in
                                Task { await model.assignNotes(selectedIDs, to: target) }
                            },
                            onCreateNew: {
                                categoryNamePrompt = LogicalCategoryNamePrompt(
                                    mode: .createAndAssign(
                                        itemKeys: selectedIDs.map(\.uuidString),
                                        displayLabel: L.format("notes.batch.selected_count", selectedIDs.count)
                                    )
                                )
                            }
                        )
                        Button(L.string("notes.sources.cleanup")) { model.planCleanup(ids: model.notes.filter { model.batchSelection.contains($0.id) }.map(\.id)) }
                        Button(L.string("notes.recordings.merge")) { model.planMerge() }.disabled(model.batchSelection.count < 2)
                    }
                    Button(L.string("notes.operations")) { showingTools = true }
                    Button(L.string("notes.settings.data")) { showingDataSettings = true }
                    Button(L.string("notes.settings.title")) { settingsPage = .transcription }
                    Button(L.string("notes.local.models")) { settingsPage = .models }
                    Button(L.string("notes.refresh")) { Task { await model.reload() } }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }.buttonStyle(.borderless).padding(14)
            if hasQuickFilters {
                noteQuickFilterBar
            }
            if model.archived { Label(L.string("notes.archived"), systemImage: "archivebox").font(MeetTypography.secondary).foregroundStyle(.secondary).padding(.bottom, 8) }
            ZStack {
                if isCategoryView {
                    let rows = categoryTreeRows
                    let hidesTree = rows.isEmpty || (filteredNotes.isEmpty && model.categoryTree.categories.isEmpty && model.allNoteIDsForView.isEmpty)
                    List(selection: Binding<LogicalTreeRowID?>(
                        get: {
                            if let selectedTreeRow { return selectedTreeRow }
                            return model.draft.map { .item($0.id.uuidString) }
                        },
                        set: { value in
                            handleTreeSelectionChange(value)
                        }
                    )) {
                        ForEach(rows) { treeRow in
                            switch treeRow.kind {
                            case .category(let category, let itemCount, let isExpanded, let hasChildren):
                                noteCategoryRow(
                                    category,
                                    itemCount: itemCount,
                                    isExpanded: isExpanded,
                                    hasChildren: hasChildren,
                                    depth: treeRow.depth
                                )
                                .tag(treeRow.id)
                                .listRowSeparator(.hidden)
                            case .uncategorized(let itemCount, let isExpanded):
                                noteUncategorizedRow(itemCount: itemCount, isExpanded: isExpanded)
                                    .tag(treeRow.id)
                                    .listRowSeparator(.hidden)
                            case .monthHeader(let month, let itemCount):
                                HStack(spacing: 6) {
                                    Text(month, format: .dateTime.year().month(.wide))
                                        .font(MeetTypography.secondary.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(itemCount.formatted())
                                        .font(MeetTypography.caption)
                                        .foregroundStyle(.tertiary)
                                        .monospacedDigit()
                                }
                                .padding(.leading, CGFloat(treeRow.depth) * 14 + 4)
                                .padding(.vertical, 3)
                                .listRowSeparator(.hidden)
                            case .item(let note):
                                noteRow(note, number: numbers[note.id], showCategoryBadge: false, depth: treeRow.depth)
                                    .tag(treeRow.id)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                            }
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .disabled(hidesTree)
                    .accessibilityHidden(hidesTree)
                    .accessibilityIdentifier("notes.list")
                    .onMoveCommand { direction in
                        handleTreeMoveCommand(direction)
                    }
                } else {
                    List(selection: Binding<UUID?>(
                        get: { model.draft?.id },
                        set: { id in
                            guard let id, id != model.draft?.id,
                                  let target = filteredNotes.first(where: { $0.id == id }) else { return }
                            selectedTreeRow = .item(id.uuidString)
                            Task { await model.select(target) }
                        }
                    )) {
                        ForEach(monthGroups, id: \.month) { group in
                            Section {
                                if !collapsedMonths.contains(group.month) || !model.search.isEmpty {
                                    ForEach(group.notes) { note in
                                        noteRow(note, number: numbers[note.id], showCategoryBadge: true, depth: 0)
                                            .tag(note.id)
                                            .listRowSeparator(.hidden)
                                            .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
                                    }
                                }
                            } header: {
                                Button {
                                    if collapsedMonths.contains(group.month) { collapsedMonths.remove(group.month) }
                                    else { collapsedMonths.insert(group.month) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: collapsedMonths.contains(group.month) && model.search.isEmpty ? "chevron.right" : "chevron.down")
                                            .meetIcon(.inline)
                                        Text(group.month, format: .dateTime.year().month(.wide))
                                            .font(MeetTypography.sectionTitle)
                                        Spacer()
                                        Text(group.notes.count, format: .number)
                                            .font(MeetTypography.secondary)
                                            .foregroundStyle(.secondary)
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if model.hasMore {
                            Button(L.string("notes.more")) { Task { await model.reload(more: true) } }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .disabled(filteredNotes.isEmpty)
                    .accessibilityHidden(filteredNotes.isEmpty)
                    .accessibilityIdentifier("notes.list")
                }

                if filteredNotes.isEmpty, !model.notes.isEmpty, quickFilter != .all {
                    VStack(spacing: 8) {
                        Text(L.string("notes.filter.empty"))
                            .font(MeetTypography.secondary)
                            .foregroundStyle(.secondary)
                        Button(L.string("notes.filter.all")) { quickFilter = .all }
                            .controlSize(.small)
                    }
                    .padding(24)
                }
                if model.notes.isEmpty, !model.search.isEmpty {
                    VStack(spacing: 8) {
                        Text(L.string("notes.search.empty"))
                            .font(MeetTypography.listTitle)
                            .foregroundStyle(.secondary)
                        Button(L.string("notes.search.clear")) { clearGlobalSearch() }
                            .controlSize(.small)
                    }
                    .padding(24)
                }
            }
        }.background(Color(nsColor: .controlBackgroundColor))
            .disabled(model.busy || model.recording)
            .task(id: model.notes.map(\.id)) { await model.loadListDurations() }

    }

    private func noteCategoryRow(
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
            isFiltered: hasSearchQuery || quickFilter != .all,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "notes",
            onToggleExpand: { toggleNoteCategoryExpanded(category.id) },
            actions: {
                LogicalCategoryActionMenu(
                    category: category,
                    tree: model.categoryTree,
                    onNewSubcategory: {
                        categoryNamePrompt = LogicalCategoryNamePrompt(
                            mode: .createChild(parentID: category.id, parentPath: model.categoryTree.breadcrumb(of: category.id))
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
            handleCategoryDrop(values, ontoCategory: category.id)
        } isTargeted: { targeted in
            if targeted { dropTargetRow = rowID }
            else if dropTargetRow == rowID { dropTargetRow = nil }
        }
    }

    private func noteUncategorizedRow(itemCount: Int, isExpanded: Bool) -> some View {
        let rowID = LogicalTreeRowID.uncategorized
        return LogicalUncategorizedRowView(
            itemCount: itemCount,
            isExpanded: isExpanded,
            isFiltered: hasSearchQuery || quickFilter != .all,
            isDropTargeted: dropTargetRow == rowID,
            accessibilityPrefix: "notes",
            onToggleExpand: {
                isUncategorizedCollapsed.toggle()
                if !isUncategorizedCollapsed {
                    Task { await model.hydrateCategory(nil) }
                }
            }
        )
        .dropDestination(for: String.self) { values, _ in
            handleCategoryDropOntoUncategorized(values)
        } isTargeted: { targeted in
            if targeted { dropTargetRow = rowID }
            else if dropTargetRow == rowID { dropTargetRow = nil }
        }
    }

    private func handleTreeSelectionChange(_ value: LogicalTreeRowID?) {
        guard let value else { return }
        selectedTreeRow = value
        switch value {
        case .category(let id):
            model.activeCategoryIDForNewNote = id
            Task { await model.hydrateCategory(id) }
        case .uncategorized:
            model.activeCategoryIDForNewNote = nil
            Task { await model.hydrateCategory(nil) }
        case .monthHeader:
            break
        case .item(let raw):
            guard let id = UUID(uuidString: raw), id != model.draft?.id,
                  let target = filteredNotes.first(where: { $0.id == id }) else { return }
            Task { await model.select(target) }
        }
    }

    private func handleTreeMoveCommand(_ direction: MoveCommandDirection) {
        guard !hasSearchQuery, quickFilter == .all, isCategoryView, let selectedTreeRow else { return }
        switch selectedTreeRow {
        case .category(let id):
            if direction == .right {
                collapsedCategories.remove(id)
                Task { await model.hydrateCategory(id) }
            }
            if direction == .left { collapsedCategories.insert(id) }
        case .uncategorized:
            if direction == .right {
                isUncategorizedCollapsed = false
                Task { await model.hydrateCategory(nil) }
            }
            if direction == .left { isUncategorizedCollapsed = true }
        case .monthHeader, .item:
            break
        }
    }

    private func toggleNoteCategoryExpanded(_ id: UUID) {
        if collapsedCategories.contains(id) {
            collapsedCategories.remove(id)
            Task { await model.hydrateCategory(id) }
        } else {
            collapsedCategories.insert(id)
        }
    }

    private func revealCategoryInTree(_ id: UUID) {
        for ancestor in model.categoryTree.ancestors(of: id) {
            collapsedCategories.remove(ancestor.id)
        }
    }

    private func hydrateExpandedCategories() async {
        for category in model.categoryTree.categories where !collapsedCategories.contains(category.id) {
            await model.hydrateCategory(category.id)
        }
        if !isUncategorizedCollapsed {
            await model.hydrateCategory(nil)
        }
    }

    private func handleCategoryDrop(_ values: [String], ontoCategory targetCategoryID: UUID) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            var noteIDs: [UUID] = []
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) { noteIDs.append(id) }
                case .category(let sourceID):
                    guard sourceID != targetCategoryID else { continue }
                    do {
                        try await moveCategory(id: sourceID, toParent: targetCategoryID)
                    } catch {
                        model.error = LogicalCategoryErrorFormatter.describe(error)
                    }
                }
            }
            if !noteIDs.isEmpty {
                await model.assignNotes(noteIDs, to: targetCategoryID)
                revealCategoryInTree(targetCategoryID)
            }
        }
        return true
    }

    private func handleCategoryDropOntoUncategorized(_ values: [String]) -> Bool {
        let payloads = values.compactMap { dragCodec.decode($0) }
        guard !payloads.isEmpty else { return false }
        Task {
            var noteIDs: [UUID] = []
            for payload in payloads {
                switch payload {
                case .item(let key):
                    if let id = UUID(uuidString: key) { noteIDs.append(id) }
                case .category(let sourceID):
                    do {
                        try await moveCategory(id: sourceID, toParent: nil)
                    } catch {
                        model.error = LogicalCategoryErrorFormatter.describe(error)
                    }
                }
            }
            if !noteIDs.isEmpty {
                await model.assignNotes(noteIDs, to: nil)
            }
        }
        return true
    }

    private func handleCategoryNameSubmit(prompt: LogicalCategoryNamePrompt, name: String) async throws {
        switch prompt.mode {
        case .createRoot:
            _ = try await model.mutateCategoryTree { tree in
                _ = try tree.createCategory(name: name, parentId: nil)
            }
            if !isCategoryView {
                var next = model.listPresentation
                next.groupingMode = .byCategory
                await model.saveListPresentation(next)
            }
        case .createChild(let parentID, _):
            _ = try await model.mutateCategoryTree { tree in
                _ = try tree.createCategory(name: name, parentId: parentID)
            }
            revealCategoryInTree(parentID)
        case .createAndAssign(let itemKeys, _):
            let updated = try await model.mutateCategoryTree { tree in
                let created = try tree.createCategory(name: name, parentId: nil)
                try tree.assignMany(itemKeys, to: created.id, for: .notes)
            }
            if let first = itemKeys.first, let createdID = updated.categoryID(for: first) {
                revealCategoryInTree(createdID)
            }
        case .rename(let categoryID, _):
            _ = try await model.mutateCategoryTree { tree in
                try tree.renameCategory(id: categoryID, name: name)
            }
        }
    }

    private func moveCategory(id: UUID, toParent targetParent: UUID?) async throws {
        _ = try await model.mutateCategoryTree { tree in
            try tree.moveCategory(id: id, toParent: targetParent)
        }
        if let targetParent { revealCategoryInTree(targetParent) }
    }

    private func reorderCategory(id: UUID, earlier: Bool) {
        Task {
            do {
                _ = try await model.mutateCategoryTree { tree in
                    try tree.reorderCategory(id: id, earlier: earlier)
                }
            } catch {
                model.error = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func deleteCategory(_ category: LogicalCategory) {
        Task {
            do {
                let updated = try await model.mutateCategoryTree { tree in
                    try tree.deleteCategory(id: category.id)
                }
                if case .category(let id) = selectedTreeRow,
                   !updated.categories.contains(where: { $0.id == id }) {
                    selectedTreeRow = model.draft.map { .item($0.id.uuidString) }
                    model.activeCategoryIDForNewNote = nil
                }
            } catch {
                model.error = LogicalCategoryErrorFormatter.describe(error)
            }
        }
    }

    private func noteRow(_ note: WorkNote, number: Int?, showCategoryBadge: Bool = true, depth: Int = 0) -> some View {
        let state = model.state(for: note)
        let status = Self.statusKey(state)
        let files = model.attachments(for: note)
        let recording = model.primaryMedia(files.filter(\.isPlayable), preferred: note.transcriptMediaID)
            ?? model.primaryMedia(files.filter { NoteMedia.isRecording($0.name) }, preferred: note.transcriptMediaID)
        let row = NoteRowPresentation(note: note, files: files, recording: recording, number: number)
        let categoryBreadcrumb: String? = if showCategoryBadge, let catID = model.categoryTree.categoryID(for: note.id) {
            model.categoryTree.breadcrumb(of: catID)
        } else {
            nil
        }
        return HStack(spacing: 6) {
            if batchMode {
                Toggle(L.string("notes.batch.select"), isOn: Binding(get: { model.batchSelection.contains(note.id) }, set: {
                    if $0 { model.batchSelection.insert(note.id) } else { model.batchSelection.remove(note.id) }
                })).labelsHidden().toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: row.icon)
                        .foregroundStyle(Color.accentColor)
                    Text(note.title).font(MeetTypography.listTitle(weight: .semibold)).lineLimit(1)
                    if let disambiguator = row.disambiguator { Text(disambiguator).font(MeetTypography.caption).monospacedDigit() }
                    if note.pinned { Image(systemName: "pin.fill").meetIcon(.inline).foregroundStyle(.secondary) }
                    if let duration = row.duration { Spacer(minLength: 0); Text(duration).font(MeetTypography.secondary).monospacedDigit().foregroundStyle(.secondary) }
                }
                if !row.preview.isEmpty {
                    Text(row.preview)
                        .font(MeetTypography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: 6) {
                    if let status {
                        Text(L.string(status))
                            .font(MeetTypography.secondary.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                    }
                    if let categoryBreadcrumb {
                        Label(categoryBreadcrumb, systemImage: "folder")
                            .font(MeetTypography.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(categoryBreadcrumb)
                    }
                    Spacer(minLength: 2)
                    Text(note.createdAt, format: .dateTime.month().day().hour().minute())
                        .font(MeetTypography.secondary)
                        .foregroundStyle(.secondary)
                }
                if let match = note.matchingSegment(model.search) {
                    Button {
                        Task {
                            await model.select(note)
                            guard model.draft?.id == note.id, model.spaceScope.selectedSpace == model.space,
                                  let segment = model.draft?.matchingSegment(model.search) else { return }
                            meetingSection = .transcript
                            transcriptJump = NoteTranscriptJump(noteID: note.id, segmentID: segment.id, query: model.search)
                            model.playSegment(segment.timestamp, mediaID: model.draft?.transcriptMediaID)
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "waveform")
                            Text(Duration.seconds(match.timestamp).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                            Text(match.text).lineLimit(2)
                        }.font(MeetTypography.secondary).padding(.top, 2)
                    }.buttonStyle(.plain).help(L.string("notes.transcript.seek"))
                }
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .padding(.leading, CGFloat(depth) * 14)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([L.string(row.typeKey), note.title, row.disambiguator, row.duration, row.preview,
                             status.map(L.string), categoryBreadcrumb].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，"))
        .draggable(dragCodec.encodeItem(note.id.uuidString))
        .contextMenu {
            Button(L.string("notes.open")) { Task { await model.select(note) } }
            Button(L.string("notes.pipeline")) {
                Task {
                    await model.select(note)
                    if model.draft?.id == note.id { model.enqueueWorkflow(mediaID: nil) }
                }
            }.disabled(!state.canProcess)
            LogicalAssignCategoryMenu(
                tree: model.categoryTree,
                currentCategoryID: model.categoryTree.categoryID(for: note.id),
                onSelect: { target in
                    Task { await model.assignNotes([note.id], to: target) }
                },
                onCreateNew: {
                    categoryNamePrompt = LogicalCategoryNamePrompt(
                        mode: .createAndAssign(itemKeys: [note.id.uuidString], displayLabel: note.title)
                    )
                }
            )
            Button(L.string(note.pinned ? "notes.unpin" : "notes.pin")) { Task { await model.togglePin(note) } }
            Button(L.string(note.archived ? "notes.unarchive" : "notes.archive")) { Task { await model.toggleArchive(note) } }
            Divider()
            Button(L.string("notes.export")) { model.export(note) }
            Button(L.string("notes.sources.cleanup")) { model.planCleanup(ids: [note.id]) }
            Divider()
            Button(L.string("notes.delete"), role: .destructive) { deletingNote = note }
        }
    }

    private var parsedTags: [String] {
        guard let raw = model.draft?.tags, !raw.isEmpty else { return [] }
        let separators = CharacterSet(charactersIn: ",，、;；\n")
        return raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        if let note = model.draft {
                            let kind = NoteRowPresentation.kind(note.entryType, image: model.attachments(for: note).contains(where: \.isImage))
                            Image(systemName: kind.icon).foregroundStyle(Color.accentColor).accessibilityLabel(L.string(kind.typeKey))
                        }
                        Text(model.draft?.title ?? "")
                            .font(MeetTypography.pageTitle)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    if let note = model.draft {
                        HStack(spacing: 8) {
                            Text(note.createdAt, format: .dateTime.year().month().day().hour().minute())
                                .font(MeetTypography.secondary)
                                .foregroundStyle(.secondary)
                            Menu {
                                Button {
                                    Task { await model.assignNotes([note.id], to: nil) }
                                } label: {
                                    if model.categoryTree.categoryID(for: note.id) == nil {
                                        Label(L.string("skills.category.uncategorized"), systemImage: "checkmark")
                                    } else {
                                        Text(L.string("skills.category.uncategorized"))
                                    }
                                }
                                let ordered = model.categoryTree.orderedEntries()
                                if !ordered.isEmpty {
                                    Divider()
                                    ForEach(ordered, id: \.category.id) { entry in
                                        let path = model.categoryTree.breadcrumb(of: entry.category.id)
                                        Button {
                                            Task { await model.assignNotes([note.id], to: entry.category.id) }
                                        } label: {
                                            if model.categoryTree.categoryID(for: note.id) == entry.category.id {
                                                Label(path, systemImage: "checkmark")
                                            } else {
                                                Text(path)
                                            }
                                        }
                                    }
                                }
                                Divider()
                                Button {
                                    categoryNamePrompt = LogicalCategoryNamePrompt(
                                        mode: .createAndAssign(itemKeys: [note.id.uuidString], displayLabel: note.title)
                                    )
                                } label: {
                                    Label(L.string("skills.category.new_ellipsis"), systemImage: "folder.badge.plus")
                                }
                            } label: {
                                let labelText: String = {
                                    if let catID = model.categoryTree.categoryID(for: note.id) {
                                        return model.categoryTree.breadcrumb(of: catID)
                                    }
                                    return L.string("skills.category.uncategorized")
                                }()
                                Label(labelText, systemImage: "folder")
                                    .font(MeetTypography.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.10), in: Capsule())
                                    .lineLimit(1)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            if !parsedTags.isEmpty {
                                ForEach(parsedTags, id: \.self) { tag in
                                    Button {
                                        showingMetadata = true
                                    } label: {
                                        Text("#\(tag)")
                                            .font(MeetTypography.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.secondary.opacity(0.10), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else {
                                Button {
                                    showingMetadata = true
                                } label: {
                                    Image(systemName: "tag")
                                        .meetIcon(.inline)
                                        .foregroundStyle(.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help(L.string("notes.menu.edit_info"))
                                .accessibilityLabel(L.string("notes.menu.edit_info"))
                            }
                        }
                    }
                }
                Spacer(minLength: 8)
                if model.hasUnsavedDraft {
                    Button {
                        Task { _ = await model.save() }
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(Color.orange).frame(width: 6, height: 6)
                            Text(L.string("notes.save"))
                        }
                    }
                    .controlSize(.small)
                }
                if !isMeeting {
                    Button {
                        model.enqueueWorkflow(mediaID: nil)
                    } label: {
                        Image(systemName: "wand.and.stars")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.selectedState?.canProcess != true || processingDisabled)
                    .help(L.string("notes.pipeline"))
                    .accessibilityLabel(L.string("notes.pipeline"))
                }
                let isPinned = model.draft?.pinned == true
                Button {
                    if let note = model.draft {
                        Task { await model.togglePin(note) }
                    }
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(L.string(isPinned ? "notes.unpin" : "notes.pin"))
                .accessibilityLabel(L.string(isPinned ? "notes.unpin" : "notes.pin"))

                Button {
                    askCurrentNoteInChat()
                } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(L.string("notes.action.askInChat"))
                .accessibilityLabel(L.string("notes.action.askInChat"))

                Menu {
                    Button(L.string("notes.menu.edit_info")) { showingMetadata = true }
                    Button(L.string("notes.save")) { Task { _ = await model.saveCurrentEdits() } }
                    Button(L.string("notes.pipeline")) { model.enqueueWorkflow(mediaID: nil) }
                        .disabled(model.selectedState?.canProcess != true || processingDisabled)
                    Toggle(L.string("notes.archived"), isOn: Binding(
                        get: { model.draft?.archived ?? false },
                        set: { value in
                            guard model.draft != nil else { return }
                            model.draft?.archived = value
                            model.scheduleDraftSave(immediate: true)
                        }
                    ))
                    Divider()
                    Menu(L.string("notes.menu.handoff")) {
                        Button(L.string("notes.action.draftFollowupMail")) { draftFollowupMailForCurrentNote() }
                        Button(L.string("notes.action.scheduleFollowup")) { scheduleFollowupForCurrentNote() }
                        Button(L.string("notes.knowledge")) { model.publishKnowledge() }
                        Divider()
                        Button(L.string("notes.export")) { model.export() }
                        Button(L.string("notes.subtitles")) { model.exportSubtitles() }.disabled(model.draft?.segments.isEmpty != false)
                        Button(L.string("notes.print")) { model.printNote() }
                    }
                    Menu(L.string("notes.menu.media")) {
                        Button(L.string("notes.media")) { showingAttachments = true }
                        Button(L.string("notes.record")) { model.toggleRecording() }
                        Picker(L.string("notes.capture.source"), selection: $model.captureMode) {
                            ForEach(NoteCaptureMode.allCases, id: \.self) { Text(L.string("notes.capture." + $0.rawValue)).tag($0) }
                        }
                        Button(L.string("notes.screenshot")) { model.screenshot() }
                        Divider()
                        Button(L.string("notes.speech.export")) { model.speechPanel = true }
                        Button(L.string("notes.speak")) { model.speak() }
                        Button(L.string("notes.title.polish")) { model.polishTitle() }
                        Button(L.string("notes.sources.cleanup")) { if let id = model.draft?.id { model.planCleanup(ids: [id]) } }
                    }
                    Menu(L.string("notes.menu.settings")) {
                        Button(L.string("notes.entry.languages")) { showingLanguages = true }
                        Button(L.string("notes.transcription.settings")) { settingsPage = .transcription }
                        Button(L.string("notes.settings.prompts")) { settingsPage = .prompts }
                    }
                    Divider()
                    Button(L.string("notes.delete"), role: .destructive) { deletingNote = model.draft }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(L.string("notes.actions"))
                .help(L.string("notes.actions"))
                    .popover(isPresented: $showingLanguages) {
                        let choices = binding(\.languages)
                        NoteEntryLanguagePicker(languages: Binding(get: { choices.wrappedValue ?? NoteEntryLanguages() },
                            set: { choices.wrappedValue = $0 }), systemSpeech: model.transcriptionEngine == "system")
                            .padding().frame(minWidth: 300)
                    }
            }.disabled(model.busy || model.recording).padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if model.recording {
                HStack(spacing: 10) {
                    Button(L.string("notes.stop")) { model.toggleRecording() }
                    Label(L.string("notes.recording"), systemImage: "record.circle").foregroundStyle(.red)
                    Label(L.string(model.space.nameKey), systemImage: model.space.iconName)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(model.space.tint)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(model.space.tint.opacity(0.12), in: Capsule())
                    if model.captureMode != .system {
                        Button(L.string(model.microphoneMuted ? "notes.mic.unmute" : "notes.mic.mute")) { model.toggleMicrophoneMute() }
                    }
                }.padding(8)
            }
            if model.busy {
                HStack { ProgressView().controlSize(.small); Text(model.transcriptionProgress ?? L.string("notes.processing")); Button(L.string("notes.cancel")) { model.cancel() } }.padding(10)
            }
            if isMeeting {
                meetingDetail.id(model.draft?.id)
            } else {
                noteDetail.id(model.draft?.id)
            }
        }.background(.background)
    }

    private var noteDetail: some View {
        VStack(spacing: 0) {
            Picker(L.string("notes.section"), selection: $noteSection) {
                ForEach(NoteSection.allCases) { section in
                    Text(noteSectionTitle(section)).tag(section)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch noteSection {
                    case .body:
                        sourceContent
                    case .summary:
                        summaries
                        noteHandoffStrip
                    case .todos:
                        todos
                        noteHandoffStrip
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .id(noteSection)
        }
    }

    /// 总结与待办页签底部的高频流转条：一键起草跟进邮件、发布到知识库或在对话中追问，无需深钻三级菜单。
    private var noteHandoffStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            WrappingControlsLayout(spacing: 8, rowSpacing: 6) {
                Button {
                    draftFollowupMailForCurrentNote()
                } label: {
                    Label(L.string("notes.action.draftFollowupMail"), systemImage: "envelope.badge")
                }
                Button {
                    model.publishKnowledge()
                } label: {
                    Label(L.string("notes.knowledge"), systemImage: "books.vertical")
                }
                Button {
                    askCurrentNoteInChat()
                } label: {
                    Label(L.string("notes.action.askInChat"), systemImage: "bubble.left.and.bubble.right")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.busy || model.recording)
        }
        .padding(.top, 4)
    }

    private func noteSectionTitle(_ section: NoteSection) -> String {
        switch section {
        case .body:
            return L.string("notes.text")
        case .summary:
            let base = L.string("notes.summary.heading")
            return model.selectedState?.hasSummary == true ? "\(base) ·" : base
        case .todos:
            let base = L.string("notes.todos")
            let count = model.draft?.todos.count ?? 0
            return count > 0 ? "\(base) \(count)" : base
        }
    }

    private func meetingSectionTitle(_ section: MeetingSection) -> String {
        let base = L.string(Self.key(section))
        switch section {
        case .summary:
            return model.selectedState?.hasSummary == true ? "\(base) ·" : base
        case .todos:
            let count = model.draft?.todos.count ?? 0
            return count > 0 ? "\(base) \(count)" : base
        case .transcript, .visual:
            return base
        }
    }

    private var processingDisabled: Bool { model.busy || model.recording || model.selectedState?.isProcessing == true }
    private var isMeeting: Bool { model.draft.map { $0.entryType != .note } ?? false }

    private static func statusKey(_ state: NoteEntryState) -> String? {
        if state.isProcessing { return "notes.processing" }
        if state.hasTodos { return "notes.status.todos" }
        if state.hasSummary { return "notes.status.summary" }
        if state.hasTranscript { return "notes.status.transcribed" }
        return state.entryType == .note ? nil : "notes.status.untranscribed"
    }

    private static func key(_ section: MeetingSection) -> String {
        switch section {
        case .transcript: "notes.transcript"
        case .summary: "notes.summary.heading"
        case .visual: "notes.tab.visual"
        case .todos: "notes.todos"
        }
    }

    private static func noteTab(_ key: String?) -> NoteSection {
        switch key {
        case "notes.summary", "notes.summary.heading": .summary
        case "notes.todos": .todos
        default: .body
        }
    }

    private static func meetingTab(_ key: String?) -> MeetingSection {
        if key == "notes.summary" || key == "notes.summary.heading" { return .summary }
        if key == "notes.todos" { return .todos }
        return MeetingSection.allCases.first { Self.key($0) == key } ?? .transcript
    }

    private var meetingDetail: some View {
        let recordings = model.media.filter(\.isPlayable)
        let source = NoteMedia.playbackSource(model.draft?.transcriptMediaID, in: recordings)
        return MeetingDetail(selection: $meetingSection, professional: model.professionalMode, hasVideoAttachment: model.hasVideoAttachment,
                             navigationLabel: L.string("notes.section"), title: { meetingSectionTitle($0) }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if recordings.count > 1 {
                        Menu(L.string("notes.play")) { ForEach(recordings) { item in Button(item.name) { model.play(item) } } }
                    }
                    if let state = model.selectedState, let status = Self.statusKey(state) {
                        Text(L.string(status)).font(MeetTypography.secondary)
                    }
                    Spacer()
                    oneClickButton
                }
                if let player = model.player { NoteMediaPlayer(player: player, model: model) }
                else if !recordings.isEmpty {
                    if let error = model.error { Text(error).foregroundStyle(.secondary) }
                    else { ProgressView().controlSize(.small) }
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
        } content: { section, proxy in
            switch section {
            case .transcript:
                if source == nil, model.draft?.segments.isEmpty == false {
                    if recordings.isEmpty { Text(L.string("notes.source.unavailable")).foregroundStyle(.secondary) }
                    else {
                        Menu(L.string("notes.source.choose")) {
                            ForEach(recordings) { item in
                                Button(item.name) {
                                    model.draft?.transcriptMediaID = item.id
                                    model.draft?.preserveAudioSources(in: recordings)
                                    Task { if await model.save() { await model.loadFrames() } }
                                }
                            }
                        }.fixedSize().disabled(model.busy || model.recording)
                    }
                }
                NoteTranscriptView(model: model, jump: transcriptJump, scrollTo: { proxy.scrollTo($0, anchor: .center) }, options: $transcriptOptions)
                    .disabled(model.busy || model.recording)
            case .summary:
                summaries
                noteHandoffStrip
            case .todos:
                todos
                noteHandoffStrip
            case .visual:
                if let video = recordings.first(where: { NoteMedia.isVideo($0.name) }) {
                    if model.playbackMediaID == video.id, let player = model.player { VideoPlayer(player: player).frame(height: 200) }
                    else { Button(L.string("notes.play"), systemImage: "play.rectangle") { model.play(video) } }
                    Button(L.string("notes.visual"), systemImage: "film") { model.analyzeVisuals(video) }.disabled(processingDisabled)
                }
                visualNotes
            }
        } footer: { section in
            if section == .transcript {
                Divider()
                NoteTranscriptToolbar(model: model, options: $transcriptOptions).padding(.horizontal, 16).padding(.vertical, 8)
            }
        }.onChange(of: model.media.map(\.id), initial: true) { model.preparePlayback() }
    }

    private var oneClickButton: some View {
        Button(L.string("notes.pipeline"), systemImage: "wand.and.stars") { model.enqueueWorkflow(mediaID: nil) }
            .disabled(model.selectedState?.canProcess != true || processingDisabled)
    }

    private var sourceContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            writtenContent(showHeading: false)
            if model.selectedState?.hasTranscript == true {
                Divider()
                Text(L.string("notes.transcript")).font(MeetTypography.sectionTitle)
                NoteTranscriptView(model: model, jump: transcriptJump, options: $transcriptOptions)
                NoteTranscriptToolbar(model: model, options: $transcriptOptions)
            }
            ForEach(model.media.filter(\.isImage)) { item in
                if let id = model.draft?.id {
                    NoteInlineImage(model: model, noteID: id, media: item)
                }
            }
            ForEach(model.media.filter { !$0.isImage }) { item in
                if item.isPlayable { Button(item.name, systemImage: "play.circle") { model.play(item) } }
                else { Label(item.name, systemImage: "paperclip") }
            }
            if let player = model.player { NoteMediaPlayer(player: player, model: model) }
            if model.draft?.visualNotes?.isEmpty == false || !model.frames.isEmpty { visualNotes }
        }.disabled(model.busy || model.recording)
    }

    @ViewBuilder private func writtenContent(showHeading: Bool) -> some View {
        if let note = model.draft {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if showHeading {
                        Text(L.string("notes.text")).font(MeetTypography.sectionTitle)
                    }
                    Spacer()
                    if model.bodyEdit?.noteID == note.id {
                        Button(L.string("notes.cancel")) { model.bodyEdit = nil }
                        Button(L.string("notes.save")) { Task { await model.saveCurrentEdits() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.bodyEdit?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false && model.media.isEmpty)
                    } else {
                        if !note.text.isEmpty {
                            Button(L.string("notes.copy")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(note.text, forType: .string)
                            }
                        }
                        Button(L.string("common.edit")) { model.beginBodyEdit() }
                    }
                }.controlSize(.small)
                if model.bodyEdit?.noteID == note.id {
                    TextEditor(text: Binding(get: { model.bodyEdit?.text ?? "" }, set: {
                        if model.bodyEdit?.noteID == note.id { model.bodyEdit?.text = $0 }
                    }))
                    .readingBodyFont()
                    .frame(minHeight: showHeading ? 180 : 320)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.22), lineWidth: 1))
                    .accessibilityLabel(L.string("notes.text"))
                } else if !note.text.isEmpty {
                    MarkdownView(text: note.text, documentID: note.id.uuidString, preservesSoftLineBreaks: true)
                }
            }
        }
    }


    private var visualNotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L.string("notes.visual"), systemImage: "film").font(MeetTypography.sectionTitle)
            if !model.frames.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(model.frames.enumerated()), id: \.offset) { _, frame in
                            let file = model.draft?.visualMediaID.flatMap { id in model.media.first { $0.id == id && NoteMedia.isRecording($0.name) } }
                            Button {
                                if let file { model.playSegment(frame.seconds, mediaID: file.id) }
                                else { previewingFrame = frame }
                            } label: {
                                VStack {
                                    if let image = NSImage(data: frame.jpeg) { Image(nsImage: image).resizable().scaledToFit().frame(width: 130,height: 78) }
                                    Text(Duration.seconds(frame.seconds).formatted(.time(pattern: .minuteSecond))).font(.caption)
                                }
                            }.buttonStyle(.plain).help(L.string(file == nil ? "notes.open" : "notes.transcript.seek"))
                        }
                    }
                }
            }
            if let text = model.draft?.visualNotes, !text.isEmpty { MarkdownView(text: text) }
            else { Text(L.string("notes.visual.empty")).foregroundStyle(.secondary) }
        }
    }

    private var summaries: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(L.string("notes.summary.heading"), systemImage: "sparkles").font(MeetTypography.sectionTitle)
                Spacer()
                Button(L.string("notes.summarize")) { model.summarize() }.disabled(model.selectedState?.canSummarize != true || processingDisabled)
            }.controlSize(.small)
            if !model.partialSummary.isEmpty {
                MarkdownView(text: model.partialSummary)
            }
            if let summary = model.draft?.currentSummary {
                MarkdownView(text: summary.text, documentID: summary.id.uuidString)
                Text(summary.date, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.tertiary)
                DisclosureGroup(L.string("notes.summary.history")) {
                    ForEach((model.draft?.summaries ?? []).reversed()) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.date, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.secondary)
                            TextEditor(text: Binding(get: { model.draft?.summaries.first { $0.id == item.id }?.text ?? item.text }, set: { value in
                                if let index = model.draft?.summaries.firstIndex(where: { $0.id == item.id }) {
                                    model.draft?.summaries[index].text = value
                                    model.scheduleDraftSave(immediate: false)
                                }
                            })).readingBodyFont().frame(height: 160)
                        }.padding(.vertical, 8)
                    }
                }
            } else {
                let message = model.selectedState?.canSummarize == true ? "notes.summary.empty" :
                    (isMeeting ? "notes.summary.needsTranscript" : "notes.summary.needsText")
                Text(L.string(message)).readingBodyFont().foregroundStyle(.secondary)
            }


        }.disabled(model.busy || model.recording)
    }

    private var todos: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L.string("notes.todos"), systemImage: "checklist").font(MeetTypography.sectionTitle)
                if let items = model.draft?.todos, !items.isEmpty {
                    Text(L.string("notes.sent") + " \(items.filter { $0.reminderID != nil }.count)/\(items.count)")
                        .font(MeetTypography.secondary).foregroundStyle(.green).help(L.string("notes.sent"))
                }
                Spacer()
                if model.selectedState?.canSplitTodos == true {
                    Button(L.string("notes.extract"), systemImage: "checklist") { model.summarize(todos: true) }
                        .controlSize(.small).disabled(processingDisabled)
                }
                Button {
                    model.draft?.todos.append(NoteTodo(title: L.string("notes.newTodo")))
                    model.scheduleDraftSave(immediate: true)
                } label: { Image(systemName: "plus.circle") }.help(L.string("notes.addTodo")).buttonStyle(.plain)
            }
            if model.draft?.todos.isEmpty != false {
                Text(L.string(model.selectedState?.canSplitTodos == true ? "notes.todos.empty" : "notes.todos.needsSummary"))
                    .readingBodyFont().foregroundStyle(.secondary)
            }
            ForEach(model.draft?.todos ?? []) { todo in
                HStack(alignment: .top, spacing: 12) {
                    Toggle(L.string("notes.todo.completed"), isOn: todoBinding(todo, \.completed, fallback: false, saveImmediately: true)).labelsHidden().toggleStyle(.checkbox).padding(.top, 3)
                    VStack(alignment: .leading, spacing: 6) {
                        TextField(L.string("notes.newTodo"), text: todoBinding(todo, \.title, fallback: "", saveImmediately: false))
                            .textFieldStyle(.plain)
                            .readingBodyFont()
                            .fontWeight(.semibold)
                            .strikethrough(todo.completed)
                            .onSubmit { model.scheduleDraftSave(immediate: true) }
                        if let notes = todo.notes, !notes.isEmpty { Text(notes).readingBodyFont().foregroundStyle(.secondary) }
                        if let quote = todo.evidenceQuote { Text(quote).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                        if let seconds = todo.sourceTimestamp {
                            Button(L.string("notes.todo.source")) { model.playSegment(seconds, mediaID: todo.sourceMediaID) }
                                .font(.caption).disabled(NoteMedia.playbackSource(todo.sourceMediaID, in: model.media) == nil)
                        }
                        if let due = todo.dueDate { Text(due, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.orange) }
                        else if let phrase = todo.datePhrase { Text(phrase).font(MeetTypography.secondary).foregroundStyle(.orange) }
                        HStack {
                            if let owner = todo.owner, !owner.isEmpty { Label(owner, systemImage: "person").font(MeetTypography.secondary).foregroundStyle(.secondary) }
                            Spacer()
                            Button(L.string(todo.reminderID == nil ? "notes.reminder" : "notes.sent")) { reminder = model.draft?.todos.first { $0.id == todo.id } }.disabled(todo.reminderID != nil).controlSize(.small)
                        }
                    }
                    Button { editingTodo = model.draft?.todos.first { $0.id == todo.id } } label: { Image(systemName: "slider.horizontal.3") }.buttonStyle(.plain).help(L.string("notes.todo.details"))
                }.padding(16).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            }
        }.disabled(model.busy || model.recording)
    }

    private func todoBinding<Value>(_ todo: NoteTodo, _ path: WritableKeyPath<NoteTodo, Value>, fallback: Value, saveImmediately: Bool) -> Binding<Value> {
        Binding(get: { model.draft?.todos.first { $0.id == todo.id }?[keyPath: path] ?? fallback }, set: { value in
            if let index = model.draft?.todos.firstIndex(where: { $0.id == todo.id }) {
                model.draft?.todos[index][keyPath: path] = value
                model.scheduleDraftSave(immediate: saveImmediately)
            }
        })
    }

    private var attachments: some View {
        List(model.media) { item in
            HStack {
                VStack(alignment: .leading) {
                    Text(item.name).font(MeetTypography.listTitle).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file)).font(MeetTypography.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    if OCRService.supportedExtensions.contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
                        Button(L.string("notes.ocr")) { model.ocr(item) }
                        Button(L.string("notes.ocr.pin")) { model.pinOCR(item) }
                        Button(L.string("notes.image.edit")) { model.editImage(item) }
                        Button(L.string("notes.visual")) { model.analyzeVisuals(item) }
                    } else if NoteMedia.isRecording(item.name) {
                        Button(L.string("notes.transcribe")) { model.transcribe(item) }.disabled(model.selectedState?.canTranscribe != true || processingDisabled)
                        Button(L.string("notes.speakers")) { model.analyzeSpeakers(item) }
                            .disabled(model.draft?.segments.isEmpty != false || NoteMedia.playbackSource(model.draft?.transcriptMediaID, in: model.media)?.id != item.id)
                        Button(L.string("notes.pipeline")) { model.enqueueWorkflow(mediaID: item.id) }.disabled(model.selectedState?.canProcess != true || processingDisabled)
                    }
                    if ["mp4", "mov", "m4v"].contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
                        Button(L.string("notes.visual")) { model.analyzeVisuals(item) }
                    }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize().help(L.string("notes.actions"))
                if item.isPlayable {
                    Button {
                        model.play(item)
                        if NoteMedia.isVideo(item.name) { previewVideo = item }
                    } label: { Image(systemName: "play.circle") }.help(L.string("notes.play"))
                }
                Button { model.exportMedia(item) } label: { Image(systemName: "square.and.arrow.up") }.help(L.string("notes.export"))
                Button(role: .destructive) { removingMedia = item } label: { Image(systemName: "trash") }
            }
        }
    }

    private func binding<T>(_ path: WritableKeyPath<WorkNote, T>) -> Binding<T> {
        let noteID = model.draft?.id
        let fallback = (model.draft ?? WorkNote(title: ""))[keyPath: path]
        // SwiftUI may evaluate the outgoing editor after deletion clears the draft.
        // Its bindings must also ignore late writes after another note is selected.
        return Binding(get: {
            guard model.draft?.id == noteID else { return fallback }
            return model.draft?[keyPath: path] ?? fallback
        }, set: {
            guard model.draft?.id == noteID else { return }
            model.draft?[keyPath: path] = $0
        })
    }

    // MARK: - Cross-Module Handoff

    private func noteDigest(for note: WorkNote) -> String {
        var parts: [String] = []
        if let summary = note.currentSummary?.text.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            parts.append(summary)
        }
        let openTodos = note.todos.filter { !$0.completed }
        if !openTodos.isEmpty {
            let lines = openTodos.map { todo in
                let owner = (todo.owner?.isEmpty == false) ? " (\(todo.owner!))" : ""
                return "- [ ] \(todo.title)\(owner)"
            }
            parts.append(lines.joined(separator: "\n"))
        }
        if parts.isEmpty {
            let body = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                parts.append(String(body.prefix(4000)))
            } else if !note.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append(String(note.transcript.prefix(4000)))
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private func askCurrentNoteInChat() {
        guard let note = model.draft else { return }
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = noteDigest(for: note)
        let header = title.isEmpty ? L.string("nav.notes") : title
        let reference = ChatMessageReference(
            kind: "note",
            title: header,
            content: digest,
            truncated: false,
            sourceID: note.id.uuidString
        )
        ProductRoute.open(space: model.space, page: "chat", references: [reference], appendToActiveSession: true)
    }

    private func draftFollowupMailForCurrentNote() {
        guard let note = model.draft else { return }
        let space = model.space
        let scope = model.spaceScope
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = noteDigest(for: note)
        Task {
            guard let accounts = try? await scope.makeMailAccountService()?.getAll(),
                  let account = accounts.first(where: { $0.isEnabled && !$0.isLocalArchive }) else {
                model.error = L.string("notes.action.mail.noAccount")
                return
            }
            guard scope.selectedSpace == space else { return }
            let subject = title.isEmpty ? L.string("notes.action.draftFollowupMail") : L.format("notes.action.mail.subject", title)
            let draft = MailDraft(accountId: account.id, subject: subject, bodyText: digest)
            let fromDesc = account.displayName.isEmpty ? account.emailAddress : "\(account.displayName) <\(account.emailAddress)>"
            MailComposeWindowCoordinator.shared.open(
                draft: draft,
                space: space,
                spaceScope: scope,
                fromDescription: fromDesc,
                showAIPanel: true
            )
        }
    }

    private func scheduleFollowupForCurrentNote() {
        guard let note = model.draft else { return }
        let title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = noteDigest(for: note)
        let name = title.isEmpty ? L.string("notes.action.scheduleFollowup") : String(title.prefix(36))
        let prompt = L.format("notes.action.schedule.prompt", name, String(digest.prefix(8000)))
        let task = ScheduledTask(
            name: name,
            prompt: prompt,
            schedule: .init(rule: .daily(hour: 9, minute: 0), timeZoneIdentifier: TimeZone.current.identifier)
        )
        ProductRoute.post(.init(space: model.space, page: "scheduled", scheduledDraft: ScheduledTaskDraft(space: model.space, task: task)))
    }
}

private struct QuickNoteCaptureSheet: View {
    @Bindable var model: NotesModel
    @State var capture: QuickNoteCapture
    @State private var choosingImage = false
    @State private var imageError: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L.string("notes.meeting.write")).font(MeetTypography.pageTitle)
                Spacer()
                Label(L.string(model.space.nameKey), systemImage: model.space.iconName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.space.tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(model.space.tint.opacity(0.12), in: Capsule())
            }
            TextEditor(text: $capture.text).readingBodyFont().frame(minHeight: 160)
                .accessibilityLabel(L.string("notes.text")).focused($focused)
            HStack {
                Button(L.string("notes.capture.pasteImage"), systemImage: "photo.on.rectangle") { pasteImage() }
                Button(L.string("notes.capture.insertImage"), systemImage: "photo.badge.plus") { choosingImage = true }
            }
            if let data = capture.image, let image = NSImage(data: data) {
                HStack {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 120, maxHeight: 90)
                    Text(capture.imageName).lineLimit(1)
                    Button(L.string("notes.delete"), systemImage: "xmark.circle") { capture.image = nil }
                        .labelStyle(.iconOnly)
                }
            }
            if let imageError { Text(imageError).foregroundStyle(.secondary) }
            if let error = model.error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L.string("notes.cancel")) { model.captureDraft = nil }.keyboardShortcut(.cancelAction)
                Button(L.string("common.create")) { Task { await model.create(capture) } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!capture.canCreate)
            }
        }.padding(20).frame(width: 480).disabled(model.busy).interactiveDismissDisabled(model.busy)
            .onAppear { focused = true }
            .onPasteCommand(of: [.image]) { _ in pasteImage() }
            .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size <= NoteStore.maximumMediaBytes,
                          capture.setImage(try Data(contentsOf: url, options: .mappedIfSafe), name: url.lastPathComponent) else {
                        throw NoteStoreError.invalidContent
                    }
                    imageError = nil
                } catch let error as CocoaError where error.code == .userCancelled {
                    imageError = nil
                } catch { imageError = L.string("notes.capture.imageUnavailable") }
            }
    }

    private func pasteImage() {
        imageError = capture.pasteImage(from: .general) ? nil : L.string("notes.capture.imageUnavailable")
    }
}

struct NoteRowPresentation {
    let typeKey: String
    let icon: String
    let preview: String
    let duration: String?
    let disambiguator: String?

    static func kind(_ type: NoteEntryType, image: Bool) -> (typeKey: String, icon: String) {
        switch type {
        case .note: image ? ("notes.kind.image", "photo") : ("notes.kind.text", "note.text")
        case .audio: ("notes.kind.audio", "waveform")
        case .video: ("notes.kind.video", "film")
        }
    }

    init(note: WorkNote, files: [NoteMedia], recording: NoteMedia?, number: Int?) {
        let image = files.first(where: \.isImage)
        (typeKey, icon) = Self.kind(note.entryType, image: image != nil)
        switch note.entryType {
        case .note:
            var body: [String] = []
            note.text.enumerateLines { line, stop in
                let cleaned = WorkNote.plainTitleLine(line)
                if !cleaned.isEmpty { body.append(cleaned) }
                stop = body.count == 4
            }
            let normalizedTitle = WorkNote.plainTitleLine(note.title)
            let truncatedPrefix: String? = {
                if normalizedTitle.hasSuffix("…") {
                    let prefix = String(normalizedTitle.dropLast())
                    return prefix.isEmpty ? nil : prefix
                }
                if note.title.hasSuffix("…") {
                    let prefix = String(note.title.dropLast())
                    return prefix.isEmpty ? nil : prefix
                }
                return nil
            }()
            let firstMatchesTitle: Bool = {
                guard let first = body.first else { return false }
                if first == note.title || first == normalizedTitle { return true }
                if let prefix = truncatedPrefix, first.hasPrefix(prefix) { return true }
                return false
            }()
            let lines = firstMatchesTitle ? body.dropFirst() : body[...]
            if !lines.isEmpty {
                preview = String(lines.prefix(2).joined(separator: "\n").prefix(160))
            } else if let first = body.first, firstMatchesTitle, let prefix = truncatedPrefix, first.hasPrefix(prefix) {
                let remainder = String(first.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                preview = remainder.isEmpty ? (files.compactMap(\.textPreview).first ?? image?.name ?? files.first?.name ?? "") : "…" + String(remainder.prefix(159))
            } else {
                preview = files.compactMap(\.textPreview).first ?? image?.name ?? files.first?.name ?? ""
            }
            duration = nil
        case .audio, .video:
            let transcript = note.segments.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text ?? note.transcript
            preview = transcript.isEmpty ? recording?.name ?? "" : String(transcript.prefix(160))
            duration = recording?.duration.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) }
        }
        disambiguator = number.map { "#\($0)" }
    }
}

/// Loads only the selected note's image and decodes a thumbnail for the reading area.
private struct NoteInlineImage: View {
    let model: NotesModel
    let noteID: UUID
    let media: NoteMedia
    @State private var preview: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(media.name, systemImage: "photo").font(MeetTypography.secondary).foregroundStyle(.secondary).lineLimit(1)
            if let preview {
                Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 360).frame(maxWidth: .infinity)
            } else if failed {
                Text(L.string("notes.image.preview.error")).font(MeetTypography.secondary).foregroundStyle(.secondary)
            } else { ProgressView().frame(maxWidth: .infinity).padding() }
        }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .task(id: media.id) {
                do {
                    let data = try await model.imageData(noteID: noteID, mediaID: media.id)
                    try Task.checkCancellation()
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: 1600,
                            kCGImageSourceCreateThumbnailWithTransform: true
                          ] as CFDictionary) else { failed = true; return }
                    preview = NSImage(cgImage: cgImage, size: .zero)
                } catch { if !Task.isCancelled { failed = true } }
            }
    }
}

private struct NotesCategoryModalsModifier: ViewModifier {
    @Binding var categoryNamePrompt: LogicalCategoryNamePrompt?
    @Binding var categoryMoveRequest: LogicalCategoryMoveRequest?
    @Binding var categoryPendingDeletion: LogicalCategory?
    let tree: LogicalCategoryTree
    let onNameSubmit: (LogicalCategoryNamePrompt, String) async throws -> Void
    let onMove: (UUID, UUID?) async throws -> Void
    let onDelete: (LogicalCategory) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(item: $categoryNamePrompt) { prompt in
                LogicalCategoryNameSheet(prompt: prompt) { name in
                    try await onNameSubmit(prompt, name)
                }
            }
            .sheet(item: $categoryMoveRequest) { request in
                LogicalCategoryMoveSheet(tree: tree, category: request.category) { targetParent in
                    try await onMove(request.category.id, targetParent)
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
                    if let category = categoryPendingDeletion { onDelete(category) }
                    categoryPendingDeletion = nil
                }
                Button(L.string("common.cancel"), role: .cancel) {}
            } message: {
                if let category = categoryPendingDeletion {
                    Text(LogicalCategoryErrorFormatter.deleteMessage(
                        for: category,
                        in: tree,
                        itemPluralKey: "nav.notes"
                    ))
                }
            }
    }
}
