import SwiftUI
import CoreText
import UniformTypeIdentifiers
import AgRoomCore

@MainActor
@Observable
final class NativeAppQueryModel {
    private(set) var items: [NativeAppKnowledgeSummary] = []
    private(set) var selectedID: UUID?
    private(set) var content = ""
    private(set) var isContentTruncated = false
    private(set) var isContentReady = false
    private(set) var selectedRecord: NativeAppRecord?
    private(set) var isLoading = false
    private(set) var hasMore = false
    private(set) var dataset: HostDataTable?
    private(set) var error: String?
    private var queryTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var generation = UUID()
    private var search = ""
    let source: NativeAppDefinition.DataSource
    private let resources: NativeAppResources?
    private let preview: Bool
    var workspace: NativeAppWorkspace?

    init(source: NativeAppDefinition.DataSource, resources: NativeAppResources?, preview: Bool) {
        self.source = source; self.resources = resources; self.preview = preview
    }

    var selectedTitle: String { items.first { $0.id == selectedID }?.title ?? dataset?.rows.first { $0.stableUUID == selectedID }?.title ?? "" }

    func refresh(search: String, debounce: Bool = false, more: Bool = false) {
        if source.kind == .state || (source.kind == .result && !preview) {
            self.search = search
            let rows = dataset?.rows.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) } ?? []
            items = rows.map { .init(id: $0.stableUUID, title: $0.title, preview: String($0.content.prefix(180))) }
            if let selectedID, !items.contains(where: { $0.id == selectedID }) { clearSelection() }
            isLoading = false; hasMore = false
            return
        }
        queryTask?.cancel()
        if !more {
            detailTask?.cancel(); selectedID = nil; selectedRecord = nil; content = ""; isContentTruncated = false; items = []
            isContentReady = false
        }
        self.search = search
        let requestID = UUID()
        generation = requestID
        error = nil
        guard !preview else {
            items = [NativeAppKnowledgeSummary(id: UUID(), title: L.string("apps.preview.sample.title"), preview: L.string("apps.preview.sample.body"))]
            isLoading = false; hasMore = false; return
        }
        guard source.kind == .records ? workspace != nil : resources != nil else { error = L.string("apps.error.unavailable"); return }
        isLoading = true
        let offset = more ? items.count : 0
        let limit = source.pageSize
        let source = self.source
        let workspace = self.workspace
        let resources = self.resources
        queryTask = Task { [weak self] in
            do {
                if debounce { try await Task.sleep(for: .milliseconds(300)) }
                let page: NativeAppKnowledgePage
                if source.kind == .records, let workspace, let columns = source.columns {
                    let records = try await workspace.records(collection: source.collection ?? "", search: search, offset: offset, limit: limit + 1)
                    let shown = Array(records.prefix(limit))
                    let table = HostDataTable(columns: columns.keys.sorted(), rows: shown.map { record in
                        HostDataRow(id: record.id.uuidString, title: record.title, content: record.content, fields: record.fields.filter { columns[$0.key] != nil })
                    }, hasMore: records.count > limit, isComplete: offset == 0 && records.count <= limit)
                    try NativeAppStructuredData.validate(table, columns: columns)
                    try Task.checkCancellation()
                    guard let self, self.generation == requestID else { return }
                    if more, let existing = self.dataset {
                        self.dataset = HostDataTable(columns: table.columns, rows: existing.rows + table.rows, hasMore: table.hasMore, isComplete: !table.hasMore)
                    } else { self.dataset = table }
                    page = NativeAppKnowledgePage(items: shown.map { .init(id: $0.id, title: $0.title, preview: String($0.content.prefix(180))) }, hasMore: records.count > limit)
                } else if source.kind == .records, let workspace {
                    page = try await workspace.recordSummaries(collection: source.collection ?? "", search: search, offset: offset, limit: limit)
                } else if let resources {
                    page = try await resources.queryKnowledge(search: search, offset: offset, limit: limit)
                } else { throw NativeAppError(.unavailable) }
                try Task.checkCancellation()
                guard let self, self.generation == requestID else { return }
                let known = Set(self.items.map(\.id))
                self.items += page.items.filter { !known.contains($0.id) }
                self.hasMore = page.hasMore && self.items.count < 500
                self.isLoading = false
            } catch is CancellationError { }
            catch {
                guard let self, self.generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isLoading = false
            }
        }
    }

    func loadMore() { guard hasMore, !isLoading else { return }; refresh(search: search, more: true) }

    func select(_ id: UUID, onReady: (@MainActor () -> Void)? = nil) {
        guard items.contains(where: { $0.id == id }) || (source.kind == .state && dataset?.rows.contains(where: { $0.stableUUID == id }) == true) else { return }
        detailTask?.cancel()
        selectedID = id; selectedRecord = nil; content = ""; isContentTruncated = false; error = nil
        isContentReady = false
        if source.kind == .result || source.kind == .state, let row = dataset?.rows.first(where: { $0.stableUUID == id }) {
            content = row.content; isContentReady = true
            onReady?()
            return
        }
        let requestID = generation
        if preview {
            content = L.string("apps.preview.sample.body")
            isContentReady = true
            if source.kind == .records {
                selectedRecord = NativeAppRecord(id: id, collection: source.collection ?? "", title: selectedTitle,
                    content: content, revision: 1, updatedAt: Date())
            }
            onReady?()
            return
        }
        let source = self.source
        let resources = self.resources
        let workspace = self.workspace
        detailTask = Task { [weak self] in
            do {
                let detail: NativeAppKnowledgeDetail
                let record: NativeAppRecord?
                if source.kind == .records, let workspace {
                    let value = try await workspace.record(id: id)
                    guard value.collection == source.collection else { throw NativeAppError(.missing) }
                    record = value
                    detail = NativeAppKnowledgeDetail(content: value.content, isTruncated: false)
                } else if let resources {
                    record = nil
                    detail = try await resources.knowledgeContent(id: id)
                } else { throw NativeAppError(.unavailable) }
                try Task.checkCancellation()
                guard let self, self.generation == requestID, self.selectedID == id else { return }
                self.content = detail.content; self.isContentTruncated = detail.isTruncated; self.selectedRecord = record
                self.isContentReady = true
                onReady?()
            } catch is CancellationError { }
            catch {
                guard let self, self.generation == requestID, self.selectedID == id, !Task.isCancelled else { return }
                self.error = L.errorDescription(error)
            }
        }
    }

    func cancel() {
        generation = UUID(); queryTask?.cancel(); detailTask?.cancel()
        queryTask = nil; detailTask = nil; isLoading = false
    }

    func clearSelection() {
        isContentReady = false
        detailTask?.cancel(); selectedID = nil; selectedRecord = nil; content = ""; isContentTruncated = false
    }

    func replaceDataset(_ value: HostDataTable?) {
        if let value, let columns = source.columns {
            do { try NativeAppStructuredData.validate(value, columns: columns) }
            catch { clearSelection(); dataset = nil; items = []; self.error = L.errorDescription(error); return }
        }
        error = nil
        let previous = source.kind == .state ? selectedID : nil
        clearSelection(); dataset = value; refresh(search: search)
        if let previous, items.contains(where: { $0.id == previous }) { select(previous) }
    }
    func selectedField(_ key: String) -> NativeAppValue {
        if key == "id" {
            if let selectedRecord { return .string(selectedRecord.id.uuidString) }
            return .string(dataset?.rows.first(where: { $0.stableUUID == selectedID })?.id ?? "")
        }
        return selectedRecord?.fields[key] ?? dataset?.rows.first(where: { $0.stableUUID == selectedID })?.fields[key] ?? .string("")
    }
}

enum NativeAppCommandEffect {
    case savedRecord(source: String, id: UUID, collection: String, revision: Int)
    case deletedRecord(UUID)
    case script(NativeAppScriptReceipt, bindings: [String: String])
    case savedArtifact(artifactID: UUID, fileID: UUID, name: String)
    case selectedImage(stateKey: String, fileID: UUID, nodeID: String? = nil)
    case importedFiles(stateKey: String, ids: [UUID], multiple: Bool, nodeID: String? = nil)
    case updatedTableRecord
    case capability(HostCapabilityReceipt, source: String?, bindings: [String: String])
}

@MainActor
struct NativeAppPendingCommand: Identifiable {
    let id: UUID
    let engine: DispatcherEngine
    let title: String
    let content: String
    var titleKey = "apps.confirm.save"
    var statusKey = "apps.saved"
    var effect: NativeAppCommandEffect?
    var presentation: ToolApprovalPresentation?
    var versionApproval: NativeAppPendingVersionApproval?
}

@MainActor
struct NativeAppPendingVersionApproval {
    let id: UUID
    let engine: DispatcherEngine
}

/// One instance per window, permanently bound to its originating space and definition.
@MainActor
@Observable
final class NativeAppRuntime {
    let definition: NativeAppDefinition
    let space: AppSpace
    let preview: Bool
    let queries: [String: NativeAppQueryModel]
    private let store: NativeAppStore?
    private let resources: NativeAppResources?
    private(set) var workspace: NativeAppWorkspace?
    private(set) var filesModel: NativeAppFilesModel?
    private(set) var editors: [String: NativeAppEditingContext] = [:]
    private(set) var values: [String: NativeAppValue]
    private(set) var boardProgress: [String: NativeAppBoardProgress]
    private(set) var boardFeedback: [String: String] = [:]
    private(set) var isReady = false
    private(set) var isActive = false
    private(set) var isBusy = false
    private(set) var isDirty = false
    private(set) var pending: NativeAppPendingCommand?
    var error: String?
    private(set) var statusKey: String?
    private(set) var availableFiles: [NativeAppFile] = []
    private(set) var previewImages: [UUID: NativeAppInputImage] = [:]
    private(set) var previewFiles: [NativeAppFileImport] = []
    private(set) var selectedFolders: [UUID: URL] = [:]
    private var controlTasks: [String: Task<Void, Never>] = [:]
    private var activeRow: HostDataRow?
    private(set) var platformToolbarInstalled = false
    private var sequenceTotal = 0
    var interaction = NativeAppInteractionState()
    private var actionStepsExecuted = 0
    @ObservationIgnored private weak var controlWindow: NSWindow?
    @ObservationIgnored private var controlPanel: NSSavePanel?
    private(set) var scriptArtifacts: [NativeAppScriptArtifact] = []
    private var savedArtifactReferences: [String: UUID] = [:]
    private(set) var scriptDiagnostics = ""
    private(set) var authorizationState: NativeAppScriptAuthorizationState = .required
    var codeReviewed: Bool { authorizationState.isAuthorized }
    private(set) var authorizationGrantedAt: Date?
    private(set) var isReviewingCode = false
    private var scriptService: NativeAppScriptService?
    private let scriptReviewer: NativeAppScriptReviewer?
    private var fileQueryTask: Task<Void, Never>?
    private var loaded = false
    private(set) var generation = UUID()
    private var operationTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var commandEngine: DispatcherEngine?
    private let capabilityBridge: NativeAppCapabilityBridge?
    private(set) var connections: [MySQLConnectionConfig] = []
    private(set) var selectedResources: [String: MySQLConnectionConfig] = [:]
    private var remainingActions: [String] = []
    var mysqlConnector: MySQLConnectorService? { capabilityBridge?.mysql }
    func reloadConnections() async {
        guard !preview, let mysql = capabilityBridge?.mysql else { return }
        let requestID = generation
        do {
            let values = try await mysql.connections()
            guard isActive, generation == requestID, !Task.isCancelled else { return }
            connections = values
            let remaining = selectedResources.filter { _, selected in values.contains(selected) }
            if remaining != selectedResources {
                for query in queries.values where query.source.kind == .result { query.replaceDataset(nil) }
            }
            selectedResources = remaining
        } catch { if isActive, generation == requestID { self.error = L.errorDescription(error) } }
    }

    init(definition: NativeAppDefinition, space: AppSpace, store: NativeAppStore? = nil,
         resources: NativeAppResources? = nil, preview: Bool = false, scriptService: NativeAppScriptService? = nil,
         scriptReviewer: NativeAppScriptReviewer? = nil,
         capabilityBridge: NativeAppCapabilityBridge? = nil) {
        self.definition = definition; self.space = space; self.store = store
        self.resources = resources; self.preview = preview
        self.scriptService = scriptService
        self.scriptReviewer = scriptReviewer
        self.capabilityBridge = capabilityBridge
        values = definition.state.mapValues(\.initial)
        boardProgress = (definition.boards ?? [:]).mapValues(\.initialProgress)
        queries = Dictionary(uniqueKeysWithValues: definition.dataSources.map { key, source in
            var source = source
            if source.kind == .records, source.collection == nil { source.collection = key }
            return (key, NativeAppQueryModel(source: source, resources: resources, preview: preview))
        })
    }

    func activate() async {
        guard !Task.isCancelled else { return }
        let requestID = UUID()
        generation = requestID; isActive = true; error = nil
        do {
            if !loaded, !preview {
                guard let store else { throw NativeAppError(.unavailable) }
                guard store.space == space, resources == nil || resources?.space == space else { throw NativeAppError(.spaceMismatch) }
                let workspace = try await store.workspace(for: definition)
                let saved = try await workspace.loadDraft(for: definition)
                try Task.checkCancellation()
                guard generation == requestID, isActive else { return }
                self.workspace = workspace
                if definition.scripts != nil {
                    if let service = scriptService {
                        guard service.workspace.space == space, service.workspace.appID == definition.id else { throw NativeAppError(.spaceMismatch) }
                    } else { scriptService = NativeAppScriptService(workspace: workspace, reviewer: scriptReviewer) }
                }
                for query in queries.values { query.workspace = workspace }
                values.merge(saved.values) { _, saved in saved }
                boardProgress.merge(saved.boards) { _, saved in saved }
                editors = saved.editors.filter { definition.dataSources[$0.key]?.kind == .records
                    && (definition.dataSources[$0.key]?.collection ?? $0.key) == $0.value.collection }
            }
            guard generation == requestID, isActive, !Task.isCancelled else { return }
            loaded = true; isReady = true
            if let scriptService {
                let reviewed = (try? await scriptService.authorizationState(definition: definition)) ?? .unavailable
                guard generation == requestID, isActive, !Task.isCancelled else { return }
                authorizationState = reviewed
                let grantedAt = try? await scriptService.authorizationGrantedAt(definition: definition)
                guard generation == requestID, isActive, !Task.isCancelled else { return }
                authorizationGrantedAt = grantedAt
            }
            if !preview, let mysql = capabilityBridge?.mysql {
                let connections = try await mysql.connections()
                guard generation == requestID, isActive, !Task.isCancelled else { return }
                self.connections = connections
            }
            refreshAll()
            refreshFiles()
        } catch is CancellationError { }
        catch { guard generation == requestID, isActive else { return }; self.error = L.errorDescription(error) }
    }

    func retry() async {
        guard isActive, !isBusy else { return }
        error = nil
        if !isReady { await activate() }
        else if isDirty { _ = await flush() }
        else { refreshAll() }
    }

    @discardableResult
    func openFiles() -> Bool {
        guard isReady, isActive, !isBusy, let workspace else { return false }
        filesModel?.suspend()
        filesModel = NativeAppFilesModel(workspace: workspace, space: space)
        return true
    }

    func closeFiles() {
        filesModel?.suspend(); filesModel = nil
        refreshFiles()
    }

    func selectImage(from url: URL, stateKey: String, node: NativeAppDefinition.Node? = nil) {
        guard isReady, isActive, !isBusy, (node.flatMap { inputValue($0) } ?? values[stateKey])?.valueType == .string else { return }
        let fileID = UUID()
        var candidate = values
        do { candidate[stateKey] = try values[stateKey]?.setting(node?.statePath ?? [], to: .string(fileID.uuidString)) }
        catch { self.error = L.errorDescription(error); return }
        do { try validateDraft(values: candidate, editors: editors) }
        catch { self.error = L.errorDescription(error); return }

        let requestID = generation
        isBusy = true; error = nil; statusKey = nil
        operationTask = Task { [weak self] in
            do {
                let (data, thumbnail) = try await NativeAppImageDecoder.shared.readSelection(url, space: self?.space)
                guard let self, isActive, generation == requestID, !Task.isCancelled else { return }
                let name = url.lastPathComponent
                if preview {
                    // Retain only display pixels in the installation preview. Replacement frees the old selection.
                    let retained = previewImages.filter { item in candidate.values.contains(where: { $0.containsResource(item.key.uuidString) }) }
                    let photo = NativeAppInputImage(name: name, thumbnail: thumbnail)
                    guard retained.values.reduce(photo.byteCount, { $0 + $1.byteCount }) <= NativeAppWorkspace.maximumTotalFileBytes else {
                        throw NativeAppImageError.previewCapacity
                    }
                    isBusy = false
                    if let node { userSetValue(.string(fileID.uuidString), node: node) } else { setValue(.string(fileID.uuidString), key: stateKey); emitChange(forStateKey: stateKey) }
                    previewImages[fileID] = photo
                } else {
                    guard let workspace else { throw NativeAppError(.unavailable) }
                    let command = try workspace.makeSaveFileCommand(space: space, id: fileID, name: name, data: data)
                    let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                    start(command, title: name, content: L.format("apps.files.confirm.import", size),
                          titleKey: "apps.files.import", statusKey: "apps.files.saved",
                          effect: .selectedImage(stateKey: stateKey, fileID: fileID, nodeID: node?.id))
                }
            } catch {
                guard let self, isActive, generation == requestID, !Task.isCancelled else { return }
                self.error = (error as? NativeAppImageError).map { L.string($0.localizationKey) } ?? L.errorDescription(error)
                isBusy = false
            }
        }
    }

    private func refreshFiles() {
        guard !preview, isActive, let workspace, definition.manifest.dslVersion >= 2 else { return }
        fileQueryTask?.cancel()
        let requestID = generation
        fileQueryTask = Task { [weak self] in
            do {
                let files = try await workspace.files()
                guard let self, self.isActive, self.generation == requestID, !Task.isCancelled else { return }
                self.availableFiles = files
            } catch is CancellationError { }
            catch {
                guard let self, self.isActive, self.generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error)
            }
        }
    }

    func text(_ key: String) -> String { definition.text(key, language: LanguageManager.shared.activeLanguageCode) }

    func resolve(_ binding: NativeAppDefinition.Binding?) -> NativeAppValue {
        guard let binding else { return .string("") }
        if definition.manifest.dslVersion >= 7 { return (try? resolveChecked(binding, values: values, row: activeRow)) ?? .null }
        return resolveLegacy(binding)
    }

    func resolveLegacy(_ binding: NativeAppDefinition.Binding) -> NativeAppValue {
        if let runtime = binding.runtime { return runtime == "busy" ? .bool(isBusy) : .number(sequenceProgress) }
        if let field = binding.row { return rowField(field, in: activeRow) }
        if let literal = binding.literal { return literal }
        if let key = binding.state { return values[key] ?? .string("") }
        if let reference = binding.board {
            let parts = reference.split(separator: ".").map(String.init)
            guard parts.count == 2, let progress = boardProgress[parts[0]], let board = definition.boards?[parts[0]] else { return .string("") }
            switch parts[1] {
            case "moves": return .number(Double(progress.moves))
            case "won": return .bool(board.isWon(progress))
            case "canUndo": return .bool(!progress.undo.isEmpty)
            case "canRedo": return .bool(!progress.redo.isEmpty)
            default: return .string("")
            }
        }
        let parts = (binding.selection ?? "").split(separator: ".").map(String.init)
        guard parts.count == 2, let query = queries[parts[0]] else { return .string("") }
        if parts[1] == "title" { return .string(query.selectedTitle) }
        if parts[1] == "content" { return .string(query.content) }
        return query.selectedField(parts[1])
    }

    func setValue(_ value: NativeAppValue, key: String, recordUndo: Bool = false) {
        guard definition.state[key]?.initial.valueType == value.valueType else { return }
        var candidate = values; candidate[key] = value
        _ = commitValues(candidate, recordUndo: recordUndo)
    }

    @discardableResult
    func commitValues(_ proposed: [String: NativeAppValue], recordUndo: Bool = false, committingDialog: String? = nil) -> Bool {
        guard isReady, isActive, !isBusy else { return false }
        do {
            let oldPersistent = persistableValues()
            let transition = try prepareDialogTransition(proposed, committing: committingDialog)
            let candidate = transition.values
            if candidate == values && transition.dialogs == interaction.dialogs && transition.editors == editors { return true }
            let oldEditors = persistableEditors
            try validateDraft(values: candidate, editors: transition.editors)
            if definition.manifest.dslVersion >= 7 {
                let closed = interaction.dialogs.first { transition.dialogs[$0.key] == nil }
                if let closed {
                    interaction.undo = closed.value.undo; interaction.redo = closed.value.redo
                    if committingDialog == closed.key {
                        var before = values; before.merge(closed.value.values) { _, value in value }
                        try interaction.record(before: before, after: candidate, excluding: historyExcludedKeys)
                    }
                } else if recordUndo && interaction.dialogs.isEmpty { try interaction.record(before: values, after: candidate, excluding: historyExcludedKeys) }
            }
            let changedKeys = candidate.keys.filter { candidate[$0] != values[$0] }
            values = candidate; interaction.dialogs = transition.dialogs; editors = transition.editors
            for (id, url) in selectedFolders where !reachableControlValues.contains(where: { $0.containsResource(id.uuidString) }) {
                url.stopAccessingSecurityScopedResource(); selectedFolders.removeValue(forKey: id)
            }
            previewImages = previewImages.filter { item in reachableControlValues.contains(where: { $0.containsResource(item.key.uuidString) }) }
            previewFiles = previewFiles.filter { item in reachableControlValues.contains(where: { $0.containsResource(item.id.uuidString) }) }
            statusKey = nil
            for query in queries.values where changedKeys.contains(where: { key in query.source.searchKey == key || query.source.searchBinding?.leaves.contains(where: { $0.state == key }) == true }) {
                query.refresh(search: searchText(for: query.source), debounce: true)
            }
            refreshStateSources()
            if !preview, oldPersistent != persistableValues() || oldEditors != persistableEditors { scheduleSave() }
            return true
        } catch { self.error = L.errorDescription(error); return false }
    }

    private func scheduleSave() {
        guard !preview else { return }
        isDirty = true
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)); _ = await self?.flush() }
            catch { }
        }
    }

    func perform(_ actionID: String) {
        guard isReady, isActive, !isBusy, !preview || canPreviewAction(actionID) else { return }
        activeRow = nil; remainingActions = []; sequenceTotal = 0; actionStepsExecuted = 0; interaction.event = [:]; error = nil
        performAction(actionID)
    }

    func boardActionEnabled(_ actionID: String) -> Bool {
        if definition.actions[actionID]?.type == .undo { return interaction.dialogs.isEmpty && !interaction.undo.isEmpty }
        if definition.actions[actionID]?.type == .redo { return interaction.dialogs.isEmpty && !interaction.redo.isEmpty }
        guard let action = definition.actions[actionID], let key = action.board, let progress = boardProgress[key] else { return true }
        switch action.type {
        case .boardUndo: return !progress.undo.isEmpty
        case .boardRedo: return !progress.redo.isEmpty
        default: return true
        }
    }

    @discardableResult
    func moveBoard(_ key: String, piece: String, dx: Int, dy: Int, expected: NativeAppBoardProgress? = nil) -> Bool {
        changeBoard(key) { board, progress in
            if let expected, expected != progress { throw NativeAppError(.conflict) }
            return try board.moving(progress, piece: piece, dx: dx, dy: dy)
        }
    }

    @discardableResult
    private func changeBoard(_ key: String, transform: (NativeAppBoard, NativeAppBoardProgress) throws -> NativeAppBoardProgress) -> Bool {
        guard isReady, isActive, !isBusy, let board = definition.boards?[key], let progress = boardProgress[key] else { return false }
        do {
            let next = try transform(board, progress)
            var candidate = boardProgress
            candidate[key] = next
            try validateDraft(values: values, editors: editors, boards: candidate)
            boardProgress = candidate; boardFeedback[key] = nil; error = nil; statusKey = nil
            if next != progress, board.persistent { scheduleSave() }
            return true
        } catch let issue as NativeAppBoardError {
            boardFeedback[key] = L.string(issue.localizationKey)
        } catch { self.error = L.errorDescription(error) }
        return false
    }

    private func performAction(_ actionID: String) {
        guard isReady, isActive, !isBusy, let action = definition.actions[actionID] else { return }
        if definition.manifest.dslVersion >= 7 {
            actionStepsExecuted += 1
            guard actionStepsExecuted <= 64 else { error = L.string("apps.error.tooLarge"); remainingActions = []; return }
            do { try validateActionValues(action) }
            catch { self.error = L.errorDescription(error); remainingActions = []; return }
        }
        switch action.type {
        case .updateState, .branch, .undo, .redo, .resetState, .beginDialog, .commitDialog, .cancelDialog, .focus, .importDirectory:
            performAdvancedAction(action)
        case .boardUndo, .boardRedo, .boardReset:
            guard let key = action.board else { return }
            changeBoard(key) { board, progress in
                switch action.type {
                case .boardUndo: return try board.undoing(progress)
                case .boardRedo: return try board.redoing(progress)
                default: return board.initialProgress
                }
            }
        case .exportFile, .saveArtifact:
            performFileAction(action)
        case .sequence:
            remainingActions = (action.steps ?? []) + (definition.manifest.dslVersion >= 7 ? remainingActions : [])
            sequenceTotal = remainingActions.count
            advanceSequence()
        case .callCapability:
            prepareCapability(actionID, action: action)
        case .runPython:
            prepareScript(actionID, action: action)
        case .refresh:
            if let query = queries[action.source ?? ""] {
                query.refresh(search: searchText(for: query.source))
            }
        case .setState:
            if let key = action.stateKey { setValue(resolve(action.value), key: key, recordUndo: true) }
        case .transformState:
            guard let key = action.stateKey, let operation = action.operation else { return }
            do {
                let value = try NativeAppLocalActions.transform(operation, current: values[key]?.string ?? "", value: resolve(action.value))
                error = nil
                setValue(value, key: key, recordUndo: true)
            } catch let error as NativeAppLocalActionError {
                self.error = L.string(error.localizationKey)
            } catch { self.error = L.errorDescription(error) }
        case .newRecord, .editRecord:
            guard let source = action.source, let query = queries[source] else { return }
            var nextValues = values
            var nextEditors = editors
            if action.type == .editRecord {
                guard let record = query.selectedRecord else { error = L.string("apps.record.select"); return }
                for (field, key) in action.fields ?? [:] {
                    if field == "title" { nextValues[key] = .string(record.title) }
                    else if field == "content" { nextValues[key] = .string(record.content) }
                    else { nextValues[key] = record.fields[field] ?? definition.state[key]?.initial }
                }
                nextEditors[source] = NativeAppEditingContext(record: record)
            } else {
                for key in (action.fields ?? [:]).values { nextValues[key] = definition.state[key]?.initial ?? .string("") }
                nextEditors.removeValue(forKey: source)
            }
            do {
                try validateDraft(values: nextValues, editors: nextEditors)
                values = nextValues; editors = nextEditors; statusKey = nil
                if action.type == .newRecord { query.clearSelection() }
                for query in queries.values where (action.fields ?? [:]).values.contains(query.source.searchKey ?? "") {
                    query.refresh(search: searchText(for: query.source), debounce: true)
                }
                scheduleSave()
            } catch { self.error = L.errorDescription(error) }
        case .saveRecord, .deleteRecord, .saveFile:
            guard !preview, let workspace else { return }
            do {
                switch action.type {
                case .saveRecord:
                    guard let source = action.source, let query = queries[source] else { return }
                    let resolved = (action.values ?? [:]).mapValues { resolve($0) }
                    let title = resolved["title"]?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let content = resolved["content"]?.string ?? ""
                    guard !title.isEmpty, title.utf8.count <= 512 else { error = L.string("apps.form.invalid"); return }
                    let collection = query.source.collection ?? source
                    let editor = editors[source]
                    let id = editor?.id ?? UUID()
                    let fields = resolved.filter { $0.key != "title" && $0.key != "content" }
                    var nextEditors = editors
                    nextEditors[source] = .init(id: id, collection: collection, revision: (editor?.revision ?? 0) + 1)
                    try validateDraft(values: values, editors: nextEditors)
                    let command = try workspace.makeSaveRecordCommand(space: space, id: id, collection: collection,
                        title: title, content: content, fields: fields, replacing: editor?.revision)
                    var detail = content
                    if !fields.isEmpty { detail += "\n\n" + String(decoding: try JSONEncoder().encode(fields), as: UTF8.self) }
                    start(command, title: title, content: detail, titleKey: "apps.record.save", statusKey: "apps.record.saved",
                        effect: .savedRecord(source: source, id: id, collection: collection, revision: (editor?.revision ?? 0) + 1))
                case .deleteRecord:
                    guard let record = queries[action.source ?? ""]?.selectedRecord else { error = L.string("apps.record.select"); return }
                    start(try workspace.makeDeleteRecordCommand(space: space, record: record), title: record.title, content: record.content,
                        titleKey: "apps.record.delete", statusKey: "apps.record.deleted", effect: .deletedRecord(record.id))
                case .saveFile:
                    let name = resolve(action.values?["name"]).string
                    let content = resolve(action.values?["content"]).string
                    start(try workspace.makeSaveFileCommand(space: space, name: name, data: Data(content.utf8)),
                        title: name, content: content, titleKey: "apps.files.save", statusKey: "apps.files.saved")
                default: break
                }
            } catch { self.error = L.errorDescription(error) }
        case .saveKnowledge:
            guard !preview, let resources else { return }
            let title = resolve(action.values?["title"]).string.trimmingCharacters(in: .whitespacesAndNewlines)
            let content = resolve(action.values?["content"]).string
            guard !title.isEmpty, title.utf8.count <= 512, content.utf8.count <= 32 * 1024 else {
                error = L.string("apps.form.invalid"); return
            }
            do {
                let (engine, call) = try resources.makeSaveCommand(title: title, content: content)
                start((engine, call), title: title, content: content)
            } catch { self.error = L.errorDescription(error) }
        }
    }

    private func prepareScript(_ actionID: String, action: NativeAppDefinition.Action) {
        guard !preview, let scriptService else { return }
        do {
            try validateControlSelections(Array((action.inputs ?? [:]).values))
            for binding in (action.inputs ?? [:]).values {
                if let selection = binding.selection {
                    let parts = selection.split(separator: ".").map(String.init)
                    if parts.count == 2, parts[1] == "content" {
                        guard queries[parts[0]]?.isContentReady == true else { throw NativeAppScriptError(.inputUnavailable) }
                        if queries[parts[0]]?.isContentTruncated == true { throw NativeAppScriptError(.inputTruncated) }
                    }
                }
            }
            let inputs = (action.inputs ?? [:]).mapValues { resolve($0) }
            var datasets: [String: HostDataTable] = [:]
            for (key, source) in action.dataInputs ?? [:] {
                guard let value = queries[source]?.dataset else { throw NativeAppScriptError(.inputUnavailable) }
                guard !value.hasMore && value.isComplete else { throw NativeAppScriptError(.inputTruncated) }
                datasets[key] = value
            }
            var records: [String: NativeAppScriptRecordQuery] = [:]
            for (key, input) in action.recordInputs ?? [:] {
                guard let source = definition.dataSources[input.source] else { throw NativeAppError(.invalidDefinition) }
                records[key] = .init(collection: source.collection ?? input.source,
                    search: searchText(for: source), limit: input.limit)
            }
            var files: [String: UUID] = [:]
            var fileGroups: [String: [UUID]] = [:]
            for (key, binding) in action.fileInputs ?? [:] {
                let value = resolve(binding)
                if let group = value.array {
                    fileGroups[key] = try group.map {
                        guard $0.valueType == .string, let id = UUID(uuidString: $0.string) else { throw NativeAppError(.missing) }
                        return id
                    }
                } else {
                    guard let id = UUID(uuidString: value.string) else { throw NativeAppError(.missing) }
                    files[key] = id
                }
            }
            let definition = self.definition
            let requestID = generation
            isBusy = true; isReviewingCode = true; error = nil; statusKey = nil; scriptDiagnostics = ""
            operationTask = Task { [weak self] in
                do {
                    let command = try await scriptService.prepare(definition: definition, actionID: actionID,
                        inputs: inputs, records: records, files: files, datasets: datasets, fileGroups: fileGroups)
                    try Task.checkCancellation()
                    guard let self, self.isActive, self.generation == requestID else { return }
                    self.isReviewingCode = false; self.authorizationState = command.authorizationState
                    let content = (command.reviewReason.map { L.string($0.localizationKey) + "\n\n" } ?? "")
                        + L.string("apps.script.authorization.definition") + "\n\n" + command.definitionJSON
                        + "\n\n" + L.string("apps.script.inputs") + "\n\n" + command.inputsJSON
                    self.start((command.engine, command.call), title: self.text(definition.manifest.nameKey), content: content,
                        titleKey: "apps.script.run", statusKey: "apps.script.completed",
                        effect: .script(command.receipt, bindings: action.resultBindings ?? [:]), presentation: command.presentation,
                        versionCommand: command.versionCommand)
                } catch is CancellationError {
                    guard let self, self.isActive, self.generation == requestID else { return }
                    self.isBusy = false; self.isReviewingCode = false; self.remainingActions = []
                    self.statusKey = "apps.script.stopped"
                }
                catch {
                    guard let self, self.isActive, self.generation == requestID, !Task.isCancelled else { return }
                    self.error = L.errorDescription(error); self.isBusy = false; self.isReviewingCode = false; self.remainingActions = []
                    await self.refreshAuthorization()
                }
            }
        } catch { self.error = L.errorDescription(error); remainingActions = [] }
    }

    func selectResource(_ slot: String, id: UUID?) {
        guard isActive, !isBusy, definition.capabilities?.values.contains(where: { $0.resource == slot }) == true else { return }
        selectedResources[slot] = connections.first { $0.id == id }
        // Results from the previous resource must never be passed to the next connection.
        for query in queries.values where query.source.kind == .result { query.replaceDataset(nil) }
    }

    private func prepareCapability(_ actionID: String, action: NativeAppDefinition.Action) {
        guard !preview, let capabilityBridge, let workspace else { error = L.string("apps.error.unavailable"); remainingActions = []; return }
        guard let capability = definition.capabilities?[action.capability ?? ""],
              let descriptor = NativeAppCapabilityCatalog.descriptor(capability) else {
            error = L.string("apps.error.invalidDefinition"); remainingActions = []; return
        }
        let connection = capability.resource.flatMap { selectedResources[$0] }
        if capability.resource != nil && connection == nil { error = L.string("apps.capability.selectResource"); remainingActions = []; return }
        do { try validateControlSelections(Array((action.inputs ?? [:]).values)) }
        catch { self.error = L.errorDescription(error); remainingActions = []; return }
        let inputs = (action.inputs ?? [:]).mapValues { resolve($0) }
        if let source = action.source { queries[source]?.replaceDataset(nil) }
        let definition = definition
        let requestID = generation
        isBusy = true; error = nil; statusKey = nil
        operationTask = Task { [weak self] in
            do {
                let command = try await capabilityBridge.prepare(definition: definition, workspace: workspace,
                    actionID: actionID, inputs: inputs, connection: connection)
                try Task.checkCancellation()
                guard let self, self.isActive, self.generation == requestID else { return }
                self.start((command.engine, command.call), title: L.string(descriptor.localizationKey),
                    content: command.summary, titleKey: "apps.capability.confirm", statusKey: "apps.capability.completed",
                    effect: .capability(command.receipt, source: action.source, bindings: action.resultBindings ?? [:]))
            } catch {
                guard let self, self.isActive, self.generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false; self.remainingActions = []
            }
        }
    }

    func advanceSequence() {
        guard !remainingActions.isEmpty, isActive, !isBusy else { return }
        let next = remainingActions.removeFirst()
        performAction(next)
        if error != nil { remainingActions = [] }
        if !isBusy, error == nil, !remainingActions.isEmpty { advanceSequence() }
    }

    func saveArtifact(_ artifact: NativeAppScriptArtifact) {
        guard isActive, !isBusy, !preview, let workspace,
              scriptArtifacts.contains(where: { $0.id == artifact.id }) else { return }
        do {
            let fileID = UUID()
            start(try workspace.makeSaveFileCommand(space: space, id: fileID, name: artifact.name, data: artifact.data),
                title: artifact.name, content: L.format("apps.script.artifact.details", artifact.data.count, artifact.sha256),
                titleKey: "apps.script.saveArtifact", statusKey: "apps.files.saved", effect: .savedArtifact(artifactID: artifact.id, fileID: fileID, name: artifact.name))
        } catch { self.error = L.errorDescription(error) }
    }

    private func refreshAuthorization() async {
        guard let scriptService else { return }
        let requestID = generation
        let state = (try? await scriptService.authorizationState(definition: definition)) ?? .unavailable
        guard isActive, generation == requestID, !Task.isCancelled else { return }
        authorizationState = state
        let grantedAt = try? await scriptService.authorizationGrantedAt(definition: definition)
        guard isActive, generation == requestID, !Task.isCancelled else { return }
        authorizationGrantedAt = grantedAt
    }

    func retryCodeReview() {
        guard isActive, !isBusy, let scriptService else { return }
        isBusy = true; isReviewingCode = true; error = nil
        let requestID = generation
        let definition = self.definition
        operationTask = Task { [weak self] in
            do {
                try await scriptService.reviewCode(definition: definition)
                try Task.checkCancellation()
            } catch {
                if let self, self.generation == requestID, self.isActive, !Task.isCancelled {
                    self.error = L.errorDescription(error)
                }
            }
            guard let self, self.generation == requestID, self.isActive, !Task.isCancelled else { return }
            await self.refreshAuthorization()
            self.isBusy = false; self.isReviewingCode = false
        }
    }

    func revokeCodeAuthorization() {
        guard isActive, !isBusy, let scriptService else { return }
        isBusy = true
        let requestID = generation
        operationTask = Task { [weak self] in
            do {
                guard let self else { return }
                let command = try await scriptService.makeRevokeCommand(definition: self.definition)
                guard self.generation == requestID, self.isActive, !Task.isCancelled else { return }
                self.start((command.engine, command.call), title: self.text(self.definition.manifest.nameKey),
                    content: L.string("apps.script.authorization.revokeScope"),
                    titleKey: "apps.script.authorization.revoke", statusKey: "apps.script.authorization.revoked")
            } catch {
                guard let self, self.generation == requestID, self.isActive, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false
            }
        }
    }

    func stopOperation() {
        remainingActions = []
        generation = UUID()
        controlTasks.values.forEach { $0.cancel() }; controlTasks = [:]
        controlPanel?.cancel(nil); controlPanel = nil
        commandEngine?.revokeTaskAuthorization(); commandEngine = nil
        pending?.versionApproval?.engine.revokeTaskAuthorization()
        operationTask?.cancel(); operationTask = nil; pending = nil; isBusy = false; isReviewingCode = false
        statusKey = "apps.script.stopped"
    }

    private func validateDraft(values: [String: NativeAppValue], editors: [String: NativeAppEditingContext], boards: [String: NativeAppBoardProgress]? = nil) throws {
        try definition.validateRuntimeState(values)
        let boards = boards ?? boardProgress
        try definition.validateRuntimeBoards(boards)
        let persistent = values.filter { definition.state[$0.key]?.persistent == true }
        let draft = NativeAppDraftState(values: persistent, editors: editors,
            boards: boards.filter { definition.boards?[$0.key]?.persistent == true })
        try definition.validateSavedDraft(draft)
        let data = try draft.encoded()
        guard data.count <= NativeAppDefinition.maximumStateBytes else { throw NativeAppError(.tooLarge) }
        _ = try NativeAppDraftState.decode(data)
    }

    private func start(_ command: (DispatcherEngine, ToolCallRaw), title: String, content: String,
                       titleKey: String = "apps.confirm.save", statusKey: String = "apps.saved", effect: NativeAppCommandEffect? = nil,
                       presentation: ToolApprovalPresentation? = nil, versionCommand: NativeAppScriptVersionCommand? = nil) {
        let (engine, call) = command
        commandEngine = engine; isBusy = true; error = nil; self.statusKey = nil
        let requestID = generation
        operationTask = Task { [weak self] in
            do {
                let outcome = try await engine.executeCommand(call)
                var versionApproval: NativeAppPendingVersionApproval?
                if case .needsConfirmation = outcome, let versionCommand {
                    let versionOutcome = try await versionCommand.engine.executeCommand(versionCommand.call)
                    guard case .needsConfirmation = versionOutcome, let id = versionCommand.engine.pendingApprovalID else {
                        throw NativeAppScriptError(.reviewChanged)
                    }
                    versionApproval = .init(id: id, engine: versionCommand.engine)
                }
                if Task.isCancelled { versionCommand?.engine.revokeTaskAuthorization() }
                try Task.checkCancellation()
                guard let self, self.generation == requestID, self.isActive else {
                    engine.revokeTaskAuthorization(); versionCommand?.engine.revokeTaskAuthorization(); return
                }
                if case .needsConfirmation(_, _, _, let requirement) = outcome, let id = engine.pendingApprovalID {
                    self.pending = NativeAppPendingCommand(id: id, engine: engine, title: title, content: content,
                        titleKey: titleKey, statusKey: statusKey, effect: effect, presentation: requirement.presentation ?? presentation, versionApproval: versionApproval)
                } else {
                    await self.refreshAuthorization()
                    guard self.generation == requestID, self.isActive, !Task.isCancelled else { return }
                    await self.finish(outcome, statusKey: statusKey, effect: effect)
                }
            } catch {
                engine.revokeTaskAuthorization(); versionCommand?.engine.revokeTaskAuthorization()
                guard let self, self.generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false; self.commandEngine = nil; self.remainingActions = []
            }
        }
    }

    func decide(_ command: NativeAppPendingCommand, approved: Bool, authorizeVersion: Bool = false) {
        guard pending?.id == command.id, isActive else { return }
        guard !authorizeVersion || (approved && command.versionApproval != nil) else { return }
        pending = nil
        let selected = authorizeVersion ? command.versionApproval! : NativeAppPendingVersionApproval(id: command.id, engine: command.engine)
        if authorizeVersion { command.engine.revokeTaskAuthorization() }
        else { command.versionApproval?.engine.revokeTaskAuthorization() }
        commandEngine = selected.engine
        let requestID = generation
        operationTask = Task { [weak self] in
            do {
                let outcome = try await selected.engine.resume(.confirmed(approvalID: selected.id, approved: approved, alwaysAllow: false, persistRule: false))
                try Task.checkCancellation()
                guard let self, self.generation == requestID, self.isActive else { return }
                if approved {
                    await self.refreshAuthorization()
                    guard self.generation == requestID, self.isActive, !Task.isCancelled else { return }
                    await self.finish(outcome, statusKey: command.statusKey, effect: command.effect)
                }
                else { self.isBusy = false; self.commandEngine = nil; self.remainingActions = [] }
            } catch {
                guard let self, self.generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false; self.commandEngine = nil; self.remainingActions = []
            }
        }
    }

    private func finish(_ outcome: DispatcherOutcome, statusKey: String, effect: NativeAppCommandEffect?) async {
        if case .capability(let receipt, let source, let bindings) = effect {
            let requestID = generation
            do {
                let result = try await receipt.result()
                guard case .finished(_, _, let trace, _, _, _, _) = outcome, trace.last?.succeeded == true,
                      let workspace else { throw NativeAppError(.unavailable) }
                try await workspace.validateScriptInstallation(definition)
                guard isActive, generation == requestID, !Task.isCancelled else { return }
                var candidate = values
                for (key, output) in bindings {
                    guard let value = result.values[output] else { throw NativeAppError(.invalidDefinition) }
                    candidate[key] = value
                }
                try validateDraft(values: candidate, editors: editors)
                values = candidate
                if let source { queries[source]?.replaceDataset(result.table) }
                self.statusKey = statusKey; scheduleSave()
            } catch {
                guard isActive, generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); remainingActions = []
            }
            isBusy = false; commandEngine = nil
            if error == nil { advanceSequence() }
            return
        }
        if case .script(let receipt, let bindings) = effect {
            let requestID = generation
            do {
                let result = try await receipt.result()
                guard isActive, generation == requestID, !Task.isCancelled else { return }
                guard case .finished(_, _, let trace, _, _, _, _) = outcome, trace.last?.succeeded == true else {
                    throw NativeAppScriptError(.executionFailed)
                }
                guard let workspace else { throw NativeAppError(.unavailable) }
                try await workspace.validateScriptInstallation(definition)
                guard isActive, generation == requestID, !Task.isCancelled else { return }
                var candidate = values
                for (key, output) in bindings {
                    guard let value = result.values[output], definition.state[key]?.initial.valueType == value.valueType else {
                        throw NativeAppScriptError(.invalidResult)
                    }
                    candidate[key] = value
                }
                try validateDraft(values: candidate, editors: editors)
                values = candidate; scriptArtifacts = result.artifacts; savedArtifactReferences = [:]; scriptDiagnostics = result.diagnostics
                self.statusKey = statusKey; scheduleSave(); refreshAll()
            } catch {
                guard isActive, generation == requestID, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); remainingActions = []
            }
            isBusy = false; commandEngine = nil
            if error == nil { advanceSequence() }
            return
        }
        isBusy = false; commandEngine = nil
        if case .finished(_, _, let trace, _, _, _, _) = outcome, trace.last?.succeeded == true {
            switch effect {
            case .savedRecord(let source, let id, let collection, let revision):
                editors[source] = NativeAppEditingContext(id: id, collection: collection, revision: revision)
                scheduleSave()
            case .deletedRecord(let id):
                editors = editors.filter { $0.value.id != id }; scheduleSave()
            case .savedArtifact(let id, let fileID, let name):
                scriptArtifacts.removeAll { $0.id == id }
                savedArtifactReferences["artifact:" + name] = fileID
            case .selectedImage(let stateKey, let fileID, let nodeID):
                if let node = definition.allNodes.first(where: { $0.id == nodeID }) { userSetValue(.string(fileID.uuidString), node: node) }
                else { setValue(.string(fileID.uuidString), key: stateKey); emitChange(forStateKey: stateKey) }
            case .importedFiles(let stateKey, let ids, let multiple, let nodeID):
                let value: NativeAppValue = multiple ? .array(ids.map { .string($0.uuidString) }) : .string(ids.first?.uuidString ?? "")
                if let node = definition.allNodes.first(where: { $0.id == nodeID }) { userSetValue(value, node: node) }
                else { setValue(value, key: stateKey); emitChange(forStateKey: stateKey) }
            case .updatedTableRecord: break
            case .script: break
            case .capability: break
            case nil: break
            }
            self.statusKey = statusKey
            refreshAll()
            refreshFiles()
            advanceSequence()
        } else { error = L.string("apps.command.failed"); remainingActions = [] }
    }

    private func refreshAll() {
        refreshStateSources()
        for query in queries.values where query.source.kind != .state { query.refresh(search: searchText(for: query.source)) }
    }

    /// Invalidate before cancelling: late callbacks cannot reveal data or resume actions.
    func suspend() {
        cancelAdvancedInteractions(); remainingActions = []; selectedResources = [:]; connections = []
        controlTasks.values.forEach { $0.cancel() }; controlTasks = [:]; activeRow = nil
        clearFolderSelections()
        for node in definition.allNodes where node.type == .secureField {
            if let key = node.stateKey, let root = values[key] { values[key] = try? root.setting(node.statePath ?? [], to: .string("")) }
        }
        for node in definition.allNodes where [.sheet, .popover, .alert].contains(node.type) {
            if let key = node.stateKey { values[key] = .bool(false) }
        }
        if !previewFiles.isEmpty {
            let ids = Set(previewFiles.map { $0.id.uuidString })
            for (key, value) in values where ids.contains(value.string) || value.array?.contains(where: { ids.contains($0.string) }) == true {
                values[key] = definition.state[key]?.initial
            }
            previewFiles = []
        }
        if !previewImages.isEmpty {
            for (key, value) in values where UUID(uuidString: value.string).flatMap({ previewImages[$0] }) != nil {
                values[key] = definition.state[key]?.initial
            }
            previewImages.removeAll()
        }
        for query in queries.values where query.source.kind == .result { query.replaceDataset(nil) }
        if preview { values = definition.state.mapValues(\.initial) }
        isActive = false; generation = UUID()
        controlPanel?.cancel(nil); controlPanel = nil
        closeFiles()
        queries.values.forEach { $0.cancel() }
        commandEngine?.revokeTaskAuthorization(); commandEngine = nil
        pending?.versionApproval?.engine.revokeTaskAuthorization()
        operationTask?.cancel(); operationTask = nil; pending = nil; isBusy = false
        fileQueryTask?.cancel(); fileQueryTask = nil
        scriptArtifacts = []; savedArtifactReferences = [:]; scriptDiagnostics = ""; availableFiles = []; authorizationState = .required; authorizationGrantedAt = nil; isReviewingCode = false
        saveTask?.cancel(); saveTask = nil
    }

    @discardableResult
    func flush() async -> Bool {
        guard isDirty, !preview else { return true }
        guard let workspace else { error = L.string("apps.error.unavailable"); return false }
        let snapshot = persistableValues()
        let editors = persistableEditors
        let boards = boardProgress.filter { definition.boards?[$0.key]?.persistent == true }
        do {
            try await workspace.saveDraft(NativeAppDraftState(values: snapshot, editors: editors, boards: boards), for: definition)
            if persistableValues() == snapshot && self.persistableEditors == editors
                && boardProgress.filter({ definition.boards?[$0.key]?.persistent == true }) == boards { isDirty = false }
            return true
        } catch is CancellationError { return false }
        catch { self.error = L.errorDescription(error); return false }
    }
}

extension NativeAppRuntime {
    private func validateControlSelections(_ bindings: [NativeAppDefinition.Binding]) throws {
        guard definition.manifest.dslVersion >= 6 else { return }
        for binding in bindings.flatMap(\.leaves) {
            if let source = binding.selection?.split(separator: ".").first,
               queries[String(source)]?.isContentReady != true { throw NativeAppScriptError(.inputUnavailable) }
        }
    }

    func canPreviewAction(_ id: String) -> Bool {
        guard let action = definition.actions[id] else { return false }
        if action.type == .sequence { return (action.steps ?? []).allSatisfy { canPreviewAction($0) } }
        if action.type == .branch {
            let branch = action.advanced?.condition?.evaluate { resolve($0) } == true ? action.advanced?.then : action.advanced?.otherwise
            return (branch ?? []).allSatisfy { canPreviewAction($0) }
        }
        return ![.saveKnowledge, .saveRecord, .deleteRecord, .saveFile, .runPython, .callCapability, .exportFile, .saveArtifact].contains(action.type)
    }

    var sequenceProgress: Double {
        guard sequenceTotal > 0 else { return isBusy ? 0 : 1 }
        return Double(sequenceTotal - remainingActions.count - (isBusy ? 1 : 0)) / Double(sequenceTotal)
    }

    func resolve(_ binding: NativeAppDefinition.Binding?, row: HostDataRow?) -> NativeAppValue {
        if definition.manifest.dslVersion >= 7, let binding { return (try? resolveChecked(binding, values: values, row: row)) ?? .null }
        if let field = binding?.row { return rowField(field, in: row) }
        return resolve(binding)
    }

    private func rowField(_ field: String, in row: HostDataRow?) -> NativeAppValue {
        guard let row else { return .string("") }
        switch field {
        case "id": return .string(row.id)
        case "title": return .string(row.title)
        case "content": return .string(row.content)
        default: return .string(row.fields[field]?.string ?? "")
        }
    }

    func isVisible(_ node: NativeAppDefinition.Node, row: HostDataRow? = nil) -> Bool {
        node.visibleWhen?.evaluate { resolve($0, row: row) } ?? true
    }

    func isEnabled(_ node: NativeAppDefinition.Node, row: HostDataRow? = nil) -> Bool {
        node.enabledWhen?.evaluate { resolve($0, row: row) } ?? true
    }

    func userSetValue(_ value: NativeAppValue, node: NativeAppDefinition.Node, row: HostDataRow? = nil) {
        guard let key = node.stateKey, let root = values[key], canInteract(node, row: row) else { return }
        let previous = inputValue(node)
        do {
            let changed = try root.setting(node.statePath ?? [], to: value)
            setValue(changed, key: key, recordUndo: true)
            if inputValue(node) != previous { emitChange(node, row: row) }
        } catch { self.error = L.errorDescription(error) }
    }

    func emitChange(forStateKey key: String) {
        for node in definition.allNodes where node.stateKey == key { emitChange(node) }
    }

    /// Wait for the callbacks already scheduled, without assuming when their debounce tasks run.
    func waitForPendingControlChanges() async {
        let pending = Array(controlTasks.values)
        for task in pending { await task.value }
    }

    private func emitChange(_ node: NativeAppDefinition.Node, row: HostDataRow? = nil) {
        guard let action = node.onChange else { return }
        controlTasks[node.id]?.cancel()
        let request = generation
        let event = valueEvent(node, value: inputValue(node), row: row)
        controlTasks[node.id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(node.configuration?.debounceMilliseconds ?? 300)) }
            catch { return }
            guard let self, self.isActive, self.generation == request, !self.isBusy, self.canInteract(node, row: row) else { return }
            self.controlTasks[node.id] = nil
            self.dispatchUserEvent(action, node: node, row: row, event: event)
        }
    }

    func submit(_ node: NativeAppDefinition.Node, row: HostDataRow? = nil) {
        guard let action = node.onSubmit else { return }
        if validationIssue(node) != nil { error = L.format("apps.control.invalid", text(node.textKey ?? definition.manifest.nameKey)); return }
        invoke(action, node: node, row: row)
    }

    func invoke(_ action: String, node: NativeAppDefinition.Node, row: HostDataRow? = nil, event: [String: NativeAppValue]? = nil) {
        guard isReady, isActive, !isBusy, canInteract(node, row: row) else { return }
        if definition.manifest.dslVersion >= 7, let row,
           let source = definition.nodePath(to: node.id)?.reversed().compactMap(\.source).first, let query = queries[source] {
            let id = query.source.kind == .records || query.source.kind == .knowledge ? UUID(uuidString: row.id) ?? row.stableUUID : row.stableUUID
            if query.selectedID != id || !query.isContentReady {
                let request = generation
                query.select(id) { [weak self] in
                    guard let self, self.isActive, self.generation == request, query.isContentReady else { return }
                    self.invoke(action, node: node, row: row, event: event)
                }; return
            }
        }
        if let form = node.configuration?.form, let root = definition.allNodes.first(where: { $0.id == form }),
           let invalid = invalidField(in: root) {
            error = L.format("apps.control.invalid", text(invalid.textKey ?? definition.manifest.nameKey))
            return
        }
        guard !preview || canPreviewAction(action) else { return }
        controlTasks[node.id]?.cancel(); controlTasks[node.id] = nil
        activeRow = row; remainingActions = []; sequenceTotal = 0; actionStepsExecuted = 0; interaction.event = event ?? [:]; error = nil
        performAction(action)
    }

    func invalidField(in node: NativeAppDefinition.Node) -> NativeAppDefinition.Node? {
        guard isVisible(node), isEnabled(node) else { return nil }
        if validationIssue(node) != nil { return node }
        for child in node.children ?? [] {
            if let invalid = invalidField(in: child) { return invalid }
        }
        return nil
    }

    func validationIssue(_ node: NativeAppDefinition.Node) -> String? {
        guard let value = inputValue(node), let config = node.configuration else { return nil }
        if let issue = advancedValidationIssue(node, value: value) { return issue }
        let field: NativeAppValue = node.type == .richTextEditor ? value.object?["text"] ?? .string("") : node.type == .canvas ? value.object?["items"] ?? .array([]) : value
        let length = field.array?.count ?? field.string.count
        if config.required == true && (field.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || field.array?.isEmpty == true || field == .bool(false)) {
            return L.string("apps.control.required")
        }
        if length < (config.minLength ?? 0) || length > (config.maxLength ?? 32768) {
            return L.format("apps.control.length", config.minLength ?? 0, config.maxLength ?? 32768)
        }
        return nil
    }

    func rows(for source: String?) -> [HostDataRow] {
        guard let query = queries[source ?? ""] else { return [] }
        if let data = query.dataset {
            let visible = Set(query.items.map(\.id))
            return data.rows.filter { visible.contains(query.source.kind == .records ? UUID(uuidString: $0.id) ?? $0.stableUUID : $0.stableUUID) }
        }
        return query.items.map { HostDataRow(id: $0.id.uuidString, title: $0.title, content: $0.preview) }
    }

    func choices(for node: NativeAppDefinition.Node) -> [(id: String, title: String)] {
        if let source = node.source { return rows(for: source).map { ($0.id, $0.title) } }
        return (node.options ?? []).map { ($0, text($0)) }
    }

    func selectRow(_ row: HostDataRow, node: NativeAppDefinition.Node) {
        guard isActive, !isBusy, let query = queries[node.source ?? ""] else { return }
        let id = query.source.kind == .records || query.source.kind == .knowledge ? UUID(uuidString: row.id) ?? row.stableUUID : row.stableUUID
        let request = generation
        query.select(id) { [weak self] in
            guard let self, self.isActive, self.generation == request else { return }
            if let action = node.onSelect { self.invoke(action, node: node, row: row) }
        }
    }

    private func refreshStateSources() {
        for query in queries.values where query.source.kind == .state {
            do {
                let table = try NativeAppStructuredData.table(definition.stateSourceValue(query.source, values: values) ?? .array([]), columns: query.source.columns ?? [:])
                if query.dataset != table { query.replaceDataset(table) }
            } catch { self.error = L.errorDescription(error) }
        }
    }

    var hasPresentedDialog: Bool {
        definition.allNodes.contains { [.sheet, .popover, .alert].contains($0.type) && values[$0.stateKey ?? ""] == .bool(true) && isVisible($0) }
    }

    func closeDialog(_ node: NativeAppDefinition.Node) {
        if let pending { decide(pending, approved: false) }
        cancelDialog(node, userInitiated: true)
    }
    func prependActions(_ actions: [String]) { remainingActions = actions + remainingActions }
    func clearRemainingActions() { remainingActions = [] }


    func installToolbar() { platformToolbarInstalled = true }

    func editCell(source: String, row: HostDataRow, column: String, value: NativeAppValue, node: NativeAppDefinition.Node? = nil) {
        guard isActive, !isBusy, let query = queries[source] else { return }
        error = nil; statusKey = nil
        let type = ["title", "content"].contains(column) ? NativeAppValue.ValueType.string : query.source.columns?[column]
        guard column != "id", value.valueType == type, value.isBounded else { error = L.string("apps.error.invalidDefinition"); return }
        if query.source.kind == .state, let key = query.source.stateKey, let current = values[key] {
            do {
                let table = current.at(query.source.statePath ?? []) ?? .null
                let next = try NativeAppStructuredData.editing(table, rowID: row.id, column: column, replacement: value)
                setValue(try current.setting(query.source.statePath ?? [], to: next), key: key, recordUndo: true)
                if error == nil, let node { dispatchUserEvent(node.onChange, node: node, row: row, event: valueEvent(node, value: value, row: row)) }
            } catch { self.error = L.errorDescription(error) }
            return
        }
        guard !preview, query.source.kind == .records, let workspace, let id = UUID(uuidString: row.id) else { return }
        let request = generation
        isBusy = true
        operationTask = Task { [weak self] in
            do {
                let record = try await workspace.record(id: id)
                try Task.checkCancellation()
                guard let self, self.isActive, self.generation == request else { return }
                let visible = column == "title" ? NativeAppValue.string(row.title) : column == "content" ? .string(row.content) : row.fields[column]
                let actual = column == "title" ? NativeAppValue.string(record.title) : column == "content" ? .string(record.content) : record.fields[column]
                guard record.collection == query.source.collection, visible == actual else { throw NativeAppError(.conflict) }
                var fields = record.fields
                if column != "title" && column != "content" { fields[column] = value }
                let title = column == "title" ? value.string : record.title
                let content = column == "content" ? value.string : record.content
                self.start(try workspace.makeSaveRecordCommand(space: self.space, id: id, collection: record.collection,
                    title: title, content: content, fields: fields, replacing: record.revision),
                    title: title, content: value.string, titleKey: "apps.record.save", statusKey: "apps.record.saved", effect: .updatedTableRecord)
            } catch {
                guard let self, self.isActive, self.generation == request, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false
            }
        }
    }
}

extension NativeAppRuntime {
    func importURLs(_ urls: [URL], stateKey: String, multiple: Bool, node: NativeAppDefinition.Node? = nil) {
        guard isReady, isActive, !isBusy, !urls.isEmpty, urls.count <= 32,
              (node.flatMap { inputValue($0) } ?? values[stateKey])?.valueType == (multiple ? .array : .string) else { return }
        let request = generation
        let fixedSpace = space
        isBusy = true; error = nil
        operationTask = Task { [weak self] in
            do {
                var files: [NativeAppFileImport] = []
                var bytes = 0
                for url in urls {
                    let data = try await NativeAppWorkspace.readSelectedFile(url, space: fixedSpace)
                    try Task.checkCancellation()
                    bytes += data.count
                    guard bytes <= 32 * 1024 * 1024 else { throw NativeAppError(.tooLarge) }
                    files.append(.init(name: url.lastPathComponent, data: data))
                }
                guard let self, isActive, generation == request, !Task.isCancelled else { return }
                let ids = files.map(\.id)
                if preview {
                    let retained = previewFiles.filter { file in reachableControlValues.contains { $0.containsResource(file.id.uuidString) } }
                    guard retained.reduce(bytes, { $0 + $1.data.count }) <= 32 * 1024 * 1024 else { throw NativeAppError(.capacity) }
                    isBusy = false
                    let value: NativeAppValue = multiple ? .array(ids.map { .string($0.uuidString) }) : .string(ids.first?.uuidString ?? "")
                    if let node { userSetValue(value, node: node) } else { setValue(value, key: stateKey); emitChange(forStateKey: stateKey) }
                    previewFiles = (retained + files).filter { file in reachableControlValues.contains { $0.containsResource(file.id.uuidString) } }
                } else {
                    guard let workspace else { throw NativeAppError(.unavailable) }
                    start(try workspace.makeImportFilesCommand(space: space, files: files),
                        title: files.map(\.name).joined(separator: "\n"),
                        content: L.format("apps.files.confirm.import", ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)),
                        titleKey: "apps.files.import", statusKey: "apps.files.saved",
                        effect: .importedFiles(stateKey: stateKey, ids: ids, multiple: multiple, nodeID: node?.id))
                }
            } catch {
                guard let self, isActive, generation == request, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); isBusy = false
            }
        }
    }

    func bindWindow(_ window: NSWindow?) { controlWindow = window }

    private func presentPanel(_ panel: NSSavePanel, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard isActive, controlPanel == nil, var window = controlWindow else { error = L.string("apps.error.unavailable"); remainingActions = []; return }
        while let sheet = window.attachedSheet { window = sheet }
        let request = generation
        controlPanel = panel; isBusy = true
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            if self?.controlPanel === panel { self?.controlPanel = nil }
            guard let self, self.isActive, self.generation == request else { return }
            self.isBusy = false
            completion(response)
        }
    }

    func chooseFiles(_ node: NativeAppDefinition.Node) {
        guard isActive, !isBusy else { return }
        let request = generation
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = node.type == .filesPicker
        panel.canChooseDirectories = false
        if let types = node.configuration?.contentTypes { panel.allowedContentTypes = types.compactMap(UTType.init) }
        if let key = node.configuration?.directoryKey, let id = UUID(uuidString: values[key]?.string ?? "") { panel.directoryURL = selectedFolders[id] }
        presentPanel(panel) { [weak self] response in
            guard let self, self.isActive, self.generation == request, response == .OK else { return }
            self.importURLs(panel.urls, stateKey: node.stateKey ?? "", multiple: node.type == .filesPicker, node: node)
        }
    }

    func chooseFolder(_ node: NativeAppDefinition.Node) {
        guard isActive, !isBusy else { return }
        let request = generation
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        presentPanel(panel) { [weak self] response in
            guard let self, self.isActive, self.generation == request, response == .OK, let url = panel.url else { return }
            self.isBusy = true
            self.operationTask = Task { [weak self] in
                let access = url.startAccessingSecurityScopedResource()
                var retained = false
                defer { if access && !retained { url.stopAccessingSecurityScopedResource() } }
                do {
                    guard let self else { return }
                    let space = self.space
                    try await Task.detached { try NativeAppWorkspace.validateSelectedDirectory(url, space: space) }.value
                    try Task.checkCancellation()
                    guard self.isActive, self.generation == request else { return }
                    let key = node.stateKey ?? "", id = UUID()
                    var candidate = self.values; candidate[key] = try self.values[key]?.setting(node.statePath ?? [], to: .string(id.uuidString))
                    try self.validateDraft(values: candidate, editors: self.editors)
                    if let previous = UUID(uuidString: self.inputValue(node)?.string ?? ""), let old = self.selectedFolders.removeValue(forKey: previous) {
                        old.stopAccessingSecurityScopedResource()
                    }
                    self.selectedFolders[id] = url; retained = true
                    self.isBusy = false
                    self.userSetValue(.string(id.uuidString), node: node)
                } catch {
                    guard let self, self.isActive, self.generation == request, !Task.isCancelled else { return }
                    self.error = L.errorDescription(error); self.isBusy = false
                }
            }
        }
    }

    private func clearFolderSelections() {
        for node in definition.allNodes where node.type == .folderPicker || (node.type == .pathControl && node.configuration?.advanced?.file?.mode != "file") {
            if let key = node.stateKey, let root = values[key] { values[key] = try? root.setting(node.statePath ?? [], to: .string("")) }
        }
        for (id, url) in selectedFolders {
            url.stopAccessingSecurityScopedResource()
            for key in values.keys where values[key] == .string(id.uuidString) { values[key] = .string("") }
        }
        selectedFolders = [:]
    }

    func clearFolder(_ node: NativeAppDefinition.Node) {
        guard isActive, !isBusy, node.stateKey != nil else { return }
        if let id = UUID(uuidString: inputValue(node)?.string ?? ""), let url = selectedFolders.removeValue(forKey: id) {
            url.stopAccessingSecurityScopedResource()
        }
        userSetValue(.string(""), node: node)
    }

    func importFontFile(name: String, stateKey: String) {
        guard NSFont(name: name, size: 18) != nil else { error = L.string("apps.control.fontUnavailable"); return }
        let font = CTFontCreateWithName(name as CFString, 18, nil)
        guard let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL else { error = L.string("apps.control.fontUnavailable"); return }
        importURLs([url], stateKey: stateKey, multiple: false)
    }

    func mediaBytes(reference: String) async throws -> Data {
        guard isActive else { throw NativeAppError(.unavailable) }
        if reference.hasPrefix("artifact:"), let artifact = scriptArtifacts.first(where: { $0.name == String(reference.dropFirst(9)) }) { return artifact.data }
        guard let id = savedArtifactReferences[reference] ?? UUID(uuidString: reference) else { throw NativeAppError(.missing) }
        if let file = previewFiles.first(where: { $0.id == id }) { return file.data }
        guard !preview, let workspace else { throw NativeAppError(.missing) }
        return try await workspace.fileData(id: id)
    }

    func mediaSignature(reference: String) -> String {
        if let artifact = scriptArtifacts.first(where: { "artifact:" + $0.name == reference }) { return artifact.sha256 }
        guard let id = savedArtifactReferences[reference] ?? UUID(uuidString: reference) else { return "missing" }
        if let file = availableFiles.first(where: { $0.id == id }) { return file.sha256 }
        return previewFiles.contains(where: { $0.id == id }) ? id.uuidString : "missing"
    }

    func performFileAction(_ action: NativeAppDefinition.Action) {
        guard !preview, isActive, !isBusy else { return }
        let reference = resolve(action.value).string
        if action.type == .saveArtifact {
            guard reference.hasPrefix("artifact:"), let artifact = scriptArtifacts.first(where: { $0.name == String(reference.dropFirst(9)) }) else {
                error = L.string("apps.control.previewUnavailable"); return
            }
            saveArtifact(artifact)
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = reference.hasPrefix("artifact:") ? String(reference.dropFirst(9)) : availableFiles.first { $0.id == UUID(uuidString: reference) }?.name ?? "export"
        if let key = action.stateKey, let id = UUID(uuidString: values[key]?.string ?? "") { panel.directoryURL = selectedFolders[id] }
        let request = generation
        presentPanel(panel) { [weak self] response in
            guard let self, self.isActive, self.generation == request else { return }
            guard response == .OK, let destination = panel.url, let workspace = self.workspace else { self.remainingActions = []; return }
            self.isBusy = true
            self.operationTask = Task { [weak self] in
                do {
                    guard let self else { return }
                    let data = try await self.mediaBytes(reference: reference)
                    let command = try await workspace.makeExportFileCommand(space: self.space, data: data, destination: destination)
                    try Task.checkCancellation()
                    guard self.isActive, self.generation == request else { return }
                    self.start(command, title: destination.lastPathComponent,
                        content: L.format("apps.control.exportDetails", ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)),
                        titleKey: "apps.files.export", statusKey: "apps.control.exported")
                } catch {
                    guard let self, self.isActive, self.generation == request, !Task.isCancelled else { return }
                    self.error = L.errorDescription(error); self.isBusy = false
                }
            }
        }
    }
}

extension NativeAppRuntime {
    var activeEventRow: HostDataRow? { activeRow }

    func cancelAdvancedInteractions() {
        var candidate = values
        var originalEditors = editors
        for snapshot in interaction.dialogs.values {
            candidate.merge(snapshot.values) { _, value in value }; originalEditors = snapshot.editors
        }
        if (try? definition.validateRuntimeState(candidate)) != nil { values = candidate; editors = originalEditors }
        for node in definition.allNodes where node.type == .window {
            if let key = node.stateKey { values[key] = .bool(false) }
        }
        interaction = NativeAppInteractionState()
    }

    func importDirectory(for node: NativeAppDefinition.Node) {
        guard isReady, isActive, !isBusy, node.type == .filesPicker,
              let key = node.configuration?.directoryKey,
              let token = UUID(uuidString: values[key]?.string ?? ""), let directory = selectedFolders[token] else {
            error = L.string("apps.control.choose"); return
        }
        let request = generation, fixedSpace = space
        isBusy = true; error = nil
        operationTask = Task { [weak self] in
            do {
                let options = node.configuration?.advanced?.file
                let files = try await NativeAppWorkspace.readSelectedDirectory(directory, space: fixedSpace,
                    contentTypes: node.configuration?.contentTypes, recursive: options?.recursive ?? false, limit: options?.limit ?? 32)
                try Task.checkCancellation()
                guard let self, self.isActive, self.generation == request else { return }
                guard !files.isEmpty else { throw NativeAppError(.missing) }
                if self.preview {
                    let bytes = files.reduce(0, { $0 + $1.data.count })
                    let retained = self.previewFiles.filter { file in self.values.values.contains { $0.containsResource(file.id.uuidString) } }
                    guard retained.reduce(bytes, { $0 + $1.data.count }) <= 32 * 1024 * 1024 else { throw NativeAppError(.capacity) }
                    self.isBusy = false
                    self.userSetValue(.array(files.map { .string($0.id.uuidString) }), node: node)
                    self.previewFiles = (retained + files).filter { file in self.reachableControlValues.contains { $0.containsResource(file.id.uuidString) } }
                } else {
                    guard let workspace = self.workspace else { throw NativeAppError(.unavailable) }
                    self.start(try workspace.makeImportFilesCommand(space: fixedSpace, files: files),
                        title: files.map(\.name).joined(separator: "\n"),
                        content: L.format("apps.files.confirm.import", ByteCountFormatter.string(fromByteCount: Int64(files.reduce(0, { $0 + $1.data.count })), countStyle: .file)),
                        titleKey: "apps.files.import", statusKey: "apps.files.saved",
                        effect: .importedFiles(stateKey: node.stateKey ?? "", ids: files.map(\.id), multiple: true, nodeID: node.id))
                }
            } catch {
                guard let self, self.isActive, self.generation == request, !Task.isCancelled else { return }
                self.error = L.errorDescription(error); self.isBusy = false; self.remainingActions = []
            }
        }
    }
}
