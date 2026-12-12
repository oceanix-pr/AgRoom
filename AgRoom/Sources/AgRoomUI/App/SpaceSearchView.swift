import Foundation
import Observation
import SwiftUI
import AgRoomCore

@MainActor @Observable
final class SpaceSearchModel {
    let service: SpaceSearchService
    let includeHidden: Bool
    private let isCurrent: @MainActor () -> Bool
    var query = ""
    var kind: SpaceSearchKind?
    var selectedID: String?
    private(set) var hits: [SpaceSearchHit] = []
    private(set) var preview: SpaceSearchPreview?
    private(set) var hasMore = false
    private(set) var unavailable: Set<SpaceSearchKind> = []
    private(set) var loading = false
    private(set) var loadingPreview = false
    var errorText: String?
    private var generation = UUID()
    private var previewGeneration = UUID()
    private var visible = true
    var commands: Bool { query.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
    var key: String { query + ":" + (kind?.rawValue ?? "all") }
    var selected: SpaceSearchHit? { hits.first { $0.id == selectedID } }
    var active: Bool { visible && isCurrent() && !Task.isCancelled }

    init(service: SpaceSearchService, includeHidden: Bool = false, initialQuery: String = "", isCurrent: @escaping @MainActor () -> Bool) {
        self.service = service; self.includeHidden = includeHidden; self.query = initialQuery; self.isCurrent = isCurrent
    }

    func load(reset: Bool = true) async {
        let ticket = UUID(); generation = ticket
        let key = key
        if reset { hits = []; selectedID = nil; preview = nil; hasMore = false; unavailable = [] }
        guard active, !commands, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { loading = false; return }
        loading = true; errorText = nil
        defer { if generation == ticket { loading = false } }
        do {
            if reset { try await Task.sleep(for: .milliseconds(200)) }
            let page = try await service.search(query, kind: kind, before: reset ? nil : hits.last,
                includeHidden: includeHidden, language: LanguageManager.shared.activeLanguageCode)
            guard active, generation == ticket, self.key == key else { return }
            if reset { hits = page.hits }
            else { let existing = Set(hits.map(\.id)); hits += page.hits.filter { !existing.contains($0.id) } }
            unavailable.formUnion(page.unavailableSources); hasMore = page.hasMore
            if selectedID == nil { selectedID = hits.first?.id }
        } catch is CancellationError {}
        catch { if active, generation == ticket, self.key == key { errorText = L.errorDescription(error) } }
    }

    func loadPreview() async {
        let ticket = UUID(); previewGeneration = ticket
        preview = nil; loadingPreview = false
        guard active, let hit = selected else { return }
        loadingPreview = true
        defer { if previewGeneration == ticket { loadingPreview = false } }
        do {
            let value = try await service.preview(hit, includeHidden: includeHidden, language: LanguageManager.shared.activeLanguageCode)
            guard active, previewGeneration == ticket, selectedID == hit.id else { return }
            preview = value; errorText = nil
        } catch is CancellationError {}
        catch { if active, previewGeneration == ticket, selectedID == hit.id { errorText = L.errorDescription(error) } }
    }

    func quote() async -> SpaceSearchPreview? {
        guard active, let preview, preview.canQuote, selectedID == preview.hit.id else { return nil }
        let ticket = previewGeneration
        do {
            let value = try await service.reference(preview, includeHidden: includeHidden, language: LanguageManager.shared.activeLanguageCode)
            guard active, previewGeneration == ticket, selectedID == value.hit.id else { return nil }
            return value
        } catch is CancellationError { return nil }
        catch { if active, previewGeneration == ticket { errorText = L.errorDescription(error) }; return nil }
    }
    func cancel() { visible = false; generation = UUID(); previewGeneration = UUID(); loading = false; loadingPreview = false }
    func activate() { visible = true }
}

enum SpaceSearchAction: String, CaseIterable, Identifiable {
    case newChat, firstTask, taskCenter, artifactLibrary, notes, knowledge, memory, tools, apps, mail, agents, team, scheduled, files, database, usage, settings, help
    var id: String { rawValue }
    @MainActor var title: String {
        switch self {
        case .newChat: L.string("chat.new")
        case .firstTask: L.string("product.setup.title")
        case .taskCenter: L.string("product.tasks")
        case .artifactLibrary: L.string("menu.artifact_library")
        default: L.string("nav." + (self == .tools ? "skills" : rawValue))
        }
    }
    var icon: String {
        switch self {
        case .newChat: "plus.bubble"
        case .firstTask: "sparkles"
        case .taskCenter: "checklist"
        case .artifactLibrary: "tray.full"
        default: HubNavItem(rawValue: rawValue)?.iconName ?? "arrow.up.forward.app"
        }
    }

    var shortcutHint: String? {
        switch self {
        case .newChat: "⌘N"
        case .taskCenter: "⇧⌘J"
        case .artifactLibrary: "⇧⌘O"
        case .settings: "⌘,"
        case .mail: "⌘2"
        case .notes: "⌘3"
        case .apps: "⌘4"
        case .files: "⌘5"
        case .knowledge: "⌘6"
        default: nil
        }
    }
}

enum SearchReferenceDraft {
    @MainActor
    static func text(_ preview: SpaceSearchPreview) -> String {
        let heading = L.format("search.space.reference.heading", L.string("search.space.kind." + preview.hit.kind.rawValue),
            preview.hit.title.replacingOccurrences(of: "\n", with: " "))
        let lines = (heading + "\n" + preview.content).components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
        return lines + (preview.truncated ? "\n\n" + L.string("search.space.excerpt") : "")
    }
}

struct SpaceSearchView: View {
    @State private var model: SpaceSearchModel
    var allowsActions = true
    var quotePrimaryTitleKey: String = "search.space.quote"
    let onOpen: @MainActor (SpaceSearchPreview) -> Void
    let onQuote: @MainActor (SpaceSearchPreview) throws -> Void
    var onQuoteNew: (@MainActor (SpaceSearchPreview) throws -> Void)? = nil
    var onAction: @MainActor (SpaceSearchAction) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var quoteTask: Task<Void, Never>?
    @State private var selectedActionIndex = 0

    init(model: SpaceSearchModel, allowsActions: Bool = true, quotePrimaryTitleKey: String = "search.space.quote",
         onOpen: @escaping @MainActor (SpaceSearchPreview) -> Void,
         onQuote: @escaping @MainActor (SpaceSearchPreview) throws -> Void,
         onQuoteNew: (@MainActor (SpaceSearchPreview) throws -> Void)? = nil,
         onAction: @escaping @MainActor (SpaceSearchAction) -> Void = { _ in }) {
        _model = State(initialValue: model); self.allowsActions = allowsActions
        self.quotePrimaryTitleKey = quotePrimaryTitleKey
        self.onOpen = onOpen; self.onQuote = onQuote; self.onQuoteNew = onQuoteNew; self.onAction = onAction
    }

    static let emptyPrimaryActions: [SpaceSearchAction] = [
        .newChat, .taskCenter, .artifactLibrary
    ]

    private var actions: [SpaceSearchAction] {
        guard allowsActions else { return [] }
        let trimmed = model.query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return Self.emptyPrimaryActions
        }
        let clean = String(trimmed.drop(while: { $0 == ">" })).trimmingCharacters(in: .whitespaces)
        if model.commands {
            return SpaceSearchAction.allCases.filter { clean.isEmpty || $0.title.localizedCaseInsensitiveContains(clean) || $0.rawValue.localizedCaseInsensitiveContains(clean) }
        }
        guard model.hits.isEmpty else { return [] }
        return SpaceSearchAction.allCases.filter { $0.title.localizedCaseInsensitiveContains(clean) || $0.rawValue.localizedCaseInsensitiveContains(clean) }
    }

    private func moveSelection(by delta: Int) -> KeyPress.Result {
        let list = actions
        if !list.isEmpty {
            selectedActionIndex = (selectedActionIndex + delta + list.count) % list.count
            return .handled
        }
        let hits = model.hits
        guard !hits.isEmpty else { return .ignored }
        if let currentID = model.selectedID, let idx = hits.firstIndex(where: { $0.id == currentID }) {
            let next = (idx + delta + hits.count) % hits.count
            model.selectedID = hits[next].id
        } else {
            model.selectedID = delta >= 0 ? hits.first?.id : hits.last?.id
        }
        return .handled
    }

    private func triggerPrimaryQuote() {
        guard let preview = model.preview, preview.canQuote, quoteTask == nil else { return }
        quoteTask = Task {
            defer { quoteTask = nil }
            if let value = await model.quote() {
                do { try onQuote(value) } catch { model.errorText = L.errorDescription(error) }
            }
        }
    }

    var body: some View {
        @Bindable var model = model
        let showingCommandPalette = !actions.isEmpty
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SpaceIdentityTag(space: model.service.space, compact: true)
                Text(L.string("search.space.title"))
                    .font(MeetTypography.sectionTitle)
                Spacer()
                Button(L.string("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .meetIcon(.control, weight: .medium)
                        .foregroundStyle(NavigationAppearance.supportingText)
                    TextField(L.string("search.space.placeholder"), text: $model.query)
                        .textFieldStyle(.plain)
                        .font(MeetTypography.navigation)
                        .focused($focused)
                        .accessibilityIdentifier("search.space.query")
                        .onChange(of: model.query) { _, _ in selectedActionIndex = 0 }
                        .onKeyPress(.downArrow) { moveSelection(by: 1) }
                        .onKeyPress(.upArrow) { moveSelection(by: -1) }
                        .onSubmit {
                            let list = actions
                            if !list.isEmpty {
                                onAction(list[min(selectedActionIndex, list.count - 1)])
                            } else if !allowsActions, model.preview?.canQuote == true {
                                triggerPrimaryQuote()
                            } else if let preview = model.preview {
                                onOpen(preview)
                            }
                        }
                    if !model.query.isEmpty {
                        Button {
                            model.query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .meetIcon(.control)
                        }
                        .buttonStyle(IconActionButtonStyle(.compact))
                        .help(L.string("search.clear"))
                        .accessibilityLabel(L.string("search.clear"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                if !showingCommandPalette {
                    Picker(L.string("search.space.source"), selection: $model.kind) {
                        Text(L.string("product.tasks.all_sources")).tag(Optional<SpaceSearchKind>.none)
                        ForEach(SpaceSearchKind.allCases, id: \.self) { Text(L.string("search.space.kind." + $0.rawValue)).tag(Optional($0)) }
                    }.frame(width: 170).disabled(model.commands)
                }
            }
            if !model.unavailable.isEmpty {
                Text(L.format("search.space.partial", model.unavailable.map { L.string("search.space.kind." + $0.rawValue) }.sorted().joined(separator: "、")))
                    .font(MeetTypography.secondary).foregroundStyle(.orange)
            }
            if showingCommandPalette {
                // Spotlight 风格单栏轻面板：空态或命令模式下不再空置右侧大块预览区。
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                            let isSelected = index == min(selectedActionIndex, max(0, actions.count - 1))
                            Button { onAction(action) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: action.icon)
                                        .meetIcon(.control)
                                        .foregroundStyle(isSelected ? Color.accentColor : NavigationAppearance.supportingText)
                                        .frame(width: 22)
                                    Text(action.title)
                                        .font(MeetTypography.navigation.weight(isSelected ? .medium : .regular))
                                        .foregroundStyle(Color.primary)
                                    Spacer()
                                    if let shortcut = action.shortcutHint {
                                        Text(shortcut)
                                            .font(MeetTypography.secondary.monospaced())
                                            .foregroundStyle(NavigationAppearance.supportingText)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isSelected ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("search.space.action." + action.rawValue)
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                        }
                        if model.query.trimmingCharacters(in: .whitespaces).isEmpty {
                            Text(L.string("search.space.commands.hint"))
                                .font(MeetTypography.secondary)
                                .foregroundStyle(NavigationAppearance.supportingText)
                                .padding(.horizontal, 10)
                                .padding(.top, 6)
                        }
                    }
                }
                Divider()
                HStack(spacing: 8) {
                    Text(L.string("search.space.scope"))
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                    Spacer()
                    Text(L.string("search.space.keyboard_hints"))
                        .font(MeetTypography.secondary)
                        .foregroundStyle(NavigationAppearance.supportingText)
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        ScrollViewReader { proxy in
                            List(model.hits, selection: $model.selectedID) { hit in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(hit.title.isEmpty ? L.string("search.space.untitled") : hit.title).font(.headline).lineLimit(2)
                                    Text(L.string("search.space.kind." + hit.kind.rawValue)).font(MeetTypography.secondary).foregroundStyle(NavigationAppearance.supportingText)
                                    if !hit.isEnabled { Text(L.string("search.space.disabled")).font(MeetTypography.secondary).foregroundStyle(.orange) }
                                    Text(hit.snippet).font(MeetTypography.secondary).foregroundStyle(NavigationAppearance.supportingText).lineLimit(3)
                                }.padding(.vertical, 4).tag(hit.id).id(hit.id)
                            }.listStyle(.plain)
                            .onChange(of: model.selectedID) { _, newID in
                                if let newID { proxy.scrollTo(newID) }
                            }
                        }
                        if model.hasMore { Button(L.string("search.space.more")) { Task { await model.load(reset: false) } }.disabled(model.loading) }
                        if model.loading { ProgressView().controlSize(.small) }
                    }.frame(width: 290)
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        if let preview = model.preview {
                            Text(preview.hit.title).font(.headline).textSelection(.enabled)
                            Text(L.string("search.space.kind." + preview.hit.kind.rawValue)).font(MeetTypography.secondary).foregroundStyle(NavigationAppearance.supportingText)
                            if preview.truncated { Text(L.string("search.space.excerpt")).font(MeetTypography.secondary).foregroundStyle(.orange) }
                            ScrollView { Text(preview.content).readingBodyFont().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading) }
                                .id(preview.revision)
                            HStack(spacing: 8) {
                                Button(L.string("search.space.open_source")) { onOpen(preview) }
                                Spacer()
                                if let onQuoteNew {
                                    Button(L.string("search.space.quote_new")) {
                                        quoteTask = Task {
                                            defer { quoteTask = nil }
                                            if let value = await model.quote() {
                                                do { try onQuoteNew(value) } catch { model.errorText = L.errorDescription(error) }
                                            }
                                        }
                                    }.disabled(!preview.canQuote || quoteTask != nil)
                                }
                                Button(L.string(quotePrimaryTitleKey)) {
                                    triggerPrimaryQuote()
                                }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.return, modifiers: .command)
                                .disabled(!preview.canQuote || quoteTask != nil)
                            }
                            HStack(spacing: 8) {
                                Text(L.string("search.space.quote.help")).font(MeetTypography.secondary).foregroundStyle(NavigationAppearance.supportingText)
                                Spacer()
                                Text(L.string("search.space.keyboard_hints")).font(MeetTypography.secondary).foregroundStyle(NavigationAppearance.supportingText)
                            }
                        } else {
                            Text(L.string(model.loadingPreview ? "search.space.loading" : "search.space.empty"))
                                .foregroundStyle(NavigationAppearance.supportingText).frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            if let error = model.errorText {
                HStack {
                    Text(error).font(MeetTypography.secondary).foregroundStyle(.red).textSelection(.enabled)
                    Button(L.string("common.retry")) { Task { if model.selectedID == nil { await model.load() } else { await model.loadPreview() } } }.controlSize(.small)
                }
            }
        }
        .padding(20)
        .resizableSheet(
            minWidth: showingCommandPalette ? 540 : 760,
            idealWidth: showingCommandPalette ? 600 : 960,
            minHeight: showingCommandPalette ? 340 : 520,
            idealHeight: showingCommandPalette ? 400 : 700
        )
        .onAppear { model.activate(); focused = true }
        .task(id: model.key) { await model.load() }
        .task(id: model.selectedID) { await model.loadPreview() }
        .onDisappear { quoteTask?.cancel(); quoteTask = nil; model.cancel() }
    }
}

struct SpaceSearchPresentation: Identifiable {
    let id = UUID()
    let space: AppSpace
    var initialQuery: String = ""
}

struct SearchReferencePresentation: Identifiable {
    let id = UUID()
    let space: AppSpace
    let sessionID: UUID?
}

struct SearchTaskPresentation: Identifiable {
    let id = UUID()
    let space: AppSpace
    var jobID: UUID? = nil
    var initialTab: TaskCenterPanel.CenterTab = .tasks
    var initialGroup: ProductTaskGroup? = nil
    var initialTeamTaskID: UUID? = nil
    var openDiscussions: Bool = false
    var initialDiscussionSeed: DiscussionComposerSeed? = nil
}

struct SearchArtifactPresentation: Identifiable {
    let id = UUID()
    let space: AppSpace
    var versionID: UUID? = nil
}

@MainActor enum SpaceSearchRoutes {
    static func source(_ value: SpaceSearchPreview) -> ProductRoute {
        let hit = value.hit
        switch hit.kind {
        case .conversation:
            return .init(space: hit.space, page: "chat", sessionID: hit.parentID.flatMap(UUID.init(uuidString:)), messageID: UUID(uuidString: hit.sourceID))
        case .task:
            return .init(space: hit.space, page: "chat", sessionID: hit.parentID.flatMap(UUID.init(uuidString:)), messageID: hit.secondaryID.flatMap(UUID.init(uuidString:)), runID: UUID(uuidString: hit.sourceID))
        case .team: return .init(space: hit.space, page: "team", taskID: UUID(uuidString: hit.sourceID))
        case .scheduled: return .init(space: hit.space, page: "scheduled", taskID: hit.parentID.flatMap(UUID.init(uuidString:)), runID: UUID(uuidString: hit.sourceID))
        case .artifact: return .init(space: hit.space, page: "files", artifactVersionID: UUID(uuidString: hit.sourceID))
        case .job: return .init(space: hit.space, page: "chat", runID: UUID(uuidString: hit.sourceID), showTasks: true)
        default:
            let page: String
            switch hit.kind {
            case .skill: page = "tools"
            case .app: page = "apps"
            case .agent: page = "agents"
            default: page = hit.kind.rawValue
            }
            return .init(space: hit.space, page: page, contentID: hit.sourceID)
        }
    }
}
