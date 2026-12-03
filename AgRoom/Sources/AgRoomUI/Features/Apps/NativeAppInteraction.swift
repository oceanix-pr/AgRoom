import AppKit
import AgRoomCore

@MainActor
struct NativeAppInteractionState {
    struct Edit: Equatable {
        var before: [String: NativeAppValue]
        var after: [String: NativeAppValue]
        var bytes: Int
    }
    struct Dialog: Equatable {
        var values: [String: NativeAppValue]
        var editors: [String: NativeAppEditingContext]
        var undo: [Edit], redo: [Edit]
    }
    var undo: [Edit] = [], redo: [Edit] = []
    var dialogs: [String: Dialog] = [:]
    var event: [String: NativeAppValue] = [:]
    var focusID: String?, focusRequest = UUID()
    var eventTimes: [TimeInterval] = []

    mutating func record(before: [String: NativeAppValue], after: [String: NativeAppValue], excluding: Set<String>) throws {
        let keys = before.keys.filter { !excluding.contains($0) && before[$0] != after[$0] }
        guard !keys.isEmpty else { return }
        let old = before.filter { keys.contains($0.key) }, new = after.filter { keys.contains($0.key) }
        let bytes = try JSONEncoder().encode(old).count + JSONEncoder().encode(new).count
        guard bytes <= 2 * 1024 * 1024 else { throw NativeAppError(.tooLarge) }
        undo.append(Edit(before: old, after: new, bytes: bytes)); redo = []
        while undo.count > 64 || undo.reduce(0, { $0 + $1.bytes }) > 2 * 1024 * 1024 { undo.removeFirst() }
    }
}

extension NativeAppValue {
    func containsResource(_ id: String) -> Bool {
        switch self {
        case .string(let value): value == id
        case .array(let values): values.contains { $0.containsResource(id) }
        case .object(let values): values.values.contains { $0.containsResource(id) }
        default: false
        }
    }
}

extension NativeAppRuntime {
    var privateInputKeys: Set<String> {
        Set(definition.allNodes.filter {
            $0.type == .secureField || $0.type == .folderPicker || ($0.type == .pathControl && $0.configuration?.advanced?.file?.mode != "file")
        }.compactMap(\.stateKey))
    }
    var historyExcludedKeys: Set<String> {
        privateInputKeys.union(definition.allNodes.filter { [.sheet, .popover, .alert, .window].contains($0.type) }.compactMap(\.stateKey))
            .union(definition.allNodes.compactMap { $0.configuration?.advanced?.dialog?.stepKey })
    }
    func inputValue(_ node: NativeAppDefinition.Node) -> NativeAppValue? { definition.controlValue(node, values: values) }
    func searchText(for source: NativeAppDefinition.DataSource) -> String {
        source.searchBinding.map { resolve($0).string } ?? source.searchKey.flatMap { values[$0]?.string } ?? ""
    }
    func resolveChecked(_ binding: NativeAppDefinition.Binding, values: [String: NativeAppValue], row: HostDataRow? = nil, depth: Int = 0) throws -> NativeAppValue {
        guard depth <= 8 else { throw NativeAppError(.tooLarge) }
        var value: NativeAppValue
        if let expression = binding.expression {
            value = try expression.evaluate { try resolveChecked($0, values: values, row: row, depth: depth + 1) }
        } else if let key = binding.state { value = values[key] ?? .null }
        else if let event = binding.event { value = interaction.event[event] ?? .null }
        else if let reference = binding.typedRow {
            guard let row else { value = .null; return try finishBinding(binding, value: value) }
            switch reference.field {
            case "id": value = .string(row.id)
            case "title": value = .string(row.title)
            case "content": value = .string(row.content)
            default: value = row.fields[reference.field] ?? .null
            }
        } else if let field = binding.row {
            if let row {
                switch field {
                case "id": value = .string(row.id)
                case "title": value = .string(row.title)
                case "content": value = .string(row.content)
                default: value = .string(row.fields[field]?.string ?? "")
                }
            } else { value = .null }
        } else if binding.runtime == "canUndo" { value = .bool(interaction.dialogs.isEmpty && !interaction.undo.isEmpty) }
        else if binding.runtime == "canRedo" { value = .bool(interaction.dialogs.isEmpty && !interaction.redo.isEmpty) }
        else { value = resolveLegacy(binding) }
        return try finishBinding(binding, value: value)
    }
    private func finishBinding(_ binding: NativeAppDefinition.Binding, value: NativeAppValue) throws -> NativeAppValue {
        var value = value
        if let path = binding.path {
            guard let found = value.at(path) else {
                if let fallback = binding.fallback { return fallback }
                throw NativeAppScriptError(.inputUnavailable)
            }
            value = found
        }
        if value == .null, let fallback = binding.fallback { value = fallback }
        guard value.isBounded else { throw NativeAppError(.tooLarge) }
        return value
    }
    func validateActionValues(_ action: NativeAppDefinition.Action) throws {
        guard action.type != .updateState && action.type != .branch else { return }
        let bindings = [action.value].compactMap { $0 } + Array((action.values ?? [:]).values)
            + Array((action.inputs ?? [:]).values) + Array((action.fileInputs ?? [:]).values)
        for binding in bindings {
            let value = try resolveChecked(binding, values: values, row: activeEventRow)
            guard value.valueType == (try definition.type(of: binding)) else { throw NativeAppScriptError(.inputUnavailable) }
        }
    }
    func valueEvent(_ node: NativeAppDefinition.Node, value: NativeAppValue?, row: HostDataRow? = nil) -> [String: NativeAppValue] {
        var event: [String: NativeAppValue] = ["node": .string(node.id), "input": .object(["value": value ?? .null])]
        if let value {
            if value.valueType == .string { event["text"] = value }
            if value.valueType == .number { event["number"] = value }
            if value.valueType == .bool { event["checked"] = value }
        }
        if let row {
            var fields = row.fields; fields["id"] = .string(row.id); fields["title"] = .string(row.title); fields["content"] = .string(row.content)
            event["row"] = .object(fields)
        }
        if let key = node.configuration?.selectionKey { event["selection"] = values[key] }
        return event
    }
    var reachableControlValues: [NativeAppValue] { Array(values.values) + interaction.dialogs.values.flatMap { Array($0.values.values) } }
    func dispatchUserEvent(_ action: String?, node: NativeAppDefinition.Node, row: HostDataRow? = nil, event: [String: NativeAppValue]? = nil) {
        guard let action, isActive, !isBusy, canInteract(node, row: row) else { return }
        let now = Date.timeIntervalSinceReferenceDate
        interaction.eventTimes.removeAll { now - $0 > 1 }
        guard interaction.eventTimes.count < 32 else { error = L.string("apps.error.tooLarge"); return }
        interaction.eventTimes.append(now)
        invoke(action, node: node, row: row, event: event ?? valueEvent(node, value: inputValue(node), row: row))
    }
    func performAdvancedAction(_ action: NativeAppDefinition.Action) {
        do {
            let options = action.advanced
            let node = definition.allNodes.first { $0.id == options?.nodeID }
            switch action.type {
            case .updateState:
                let candidate = try NativeAppMutationInterpreter.apply(options?.mutations ?? [], to: values) { binding, values in
                    try resolveChecked(binding, values: values, row: activeEventRow)
                }
                _ = commitValues(candidate, recordUndo: true)
            case .branch:
                let matching = options?.condition?.evaluate { resolve($0, row: activeEventRow) } == true
                prependActions((matching ? options?.then : options?.otherwise) ?? [])
                advanceSequence()
            case .undo, .redo:
                guard interaction.dialogs.isEmpty else { return }
                let undoing = action.type == .undo
                guard let edit = undoing ? interaction.undo.last : interaction.redo.last else { return }
                var candidate = values; candidate.merge(undoing ? edit.before : edit.after) { _, value in value }
                guard commitValues(candidate) else { return }
                if undoing { interaction.undo.removeLast(); interaction.redo.append(edit) }
                else { interaction.redo.removeLast(); interaction.undo.append(edit) }
            case .resetState: _ = commitValues(definition.state.mapValues(\.initial), recordUndo: true, committingDialog: interaction.dialogs.keys.first)
            case .beginDialog:
                guard let node, let key = node.stateKey else { throw NativeAppError(.invalidDefinition) }
                setValue(.bool(true), key: key)
            case .commitDialog: if let node { commitDialog(node, withinAction: true) }
            case .cancelDialog: if let node { cancelDialog(node, userInitiated: true) }
            case .focus:
                interaction.focusID = options?.nodeID; interaction.focusRequest = UUID()
            case .importDirectory: if let node { importDirectory(for: node) }
            default: throw NativeAppError(.invalidDefinition)
            }
        } catch { self.error = L.errorDescription(error); clearRemainingActions() }
    }
    func prepareDialogTransition(_ proposed: [String: NativeAppValue], committing: String?) throws -> (values: [String: NativeAppValue], dialogs: [String: NativeAppInteractionState.Dialog], editors: [String: NativeAppEditingContext]) {
        var candidate = proposed, dialogs = interaction.dialogs, nextEditors = editors
        let nodes = definition.allNodes.filter { [.sheet, .popover, .alert].contains($0.type) }
        let opening = nodes.first { node in node.stateKey.map { proposed[$0] == .bool(true) && values[$0] != .bool(true) } ?? false }
        if let opening {
            for other in nodes where other.id != opening.id { if let key = other.stateKey { candidate[key] = .bool(false) } }
        }
        for node in nodes {
            guard let key = node.stateKey else { continue }
            if values[key] == .bool(true), candidate[key] != .bool(true), let snapshot = dialogs.removeValue(forKey: node.id), committing != node.id {
                candidate.merge(snapshot.values) { _, value in value }; nextEditors = snapshot.editors
            }
        }
        if let opening, let dialog = opening.configuration?.advanced?.dialog {
            dialogs[opening.id] = .init(values: candidate.filter { dialog.keys?.contains($0.key) == true }, editors: nextEditors, undo: interaction.undo, redo: interaction.redo)
            if let step = dialog.stepKey { candidate[step] = .number(0) }
        }
        return (candidate, dialogs, nextEditors)
    }
    func persistableValues() -> [String: NativeAppValue] {
        var candidate = values
        for snapshot in interaction.dialogs.values { candidate.merge(snapshot.values) { _, value in value } }
        return candidate.filter { definition.state[$0.key]?.persistent == true }
    }
    var persistableEditors: [String: NativeAppEditingContext] { interaction.dialogs.values.first?.editors ?? editors }
    func commitDialog(_ node: NativeAppDefinition.Node, withinAction: Bool = false) {
        guard isActive, !isBusy, let key = node.stateKey, values[key] == .bool(true) else { return }
        if let invalid = invalidField(in: node) { error = L.format("apps.control.invalid", text(invalid.textKey ?? definition.manifest.nameKey)); return }
        var candidate = values
        if let dialog = node.configuration?.advanced?.dialog, let resultKey = dialog.resultKey {
            candidate[resultKey] = .object(values.filter { dialog.keys?.contains($0.key) == true })
        }
        candidate[key] = .bool(false)
        guard commitValues(candidate, committingDialog: node.id) else { return }
        let callback = node.configuration?.advanced?.dialog?.onCommit
        let event = valueEvent(node, value: candidate[node.configuration?.advanced?.dialog?.resultKey ?? ""])
        if withinAction { interaction.event = event; if let callback { prependActions([callback]) } }
        else { dispatchUserEvent(callback, node: node, event: event) }
    }
    func cancelDialog(_ node: NativeAppDefinition.Node, userInitiated: Bool) {
        guard isActive, !isBusy, let key = node.stateKey, values[key] == .bool(true) else { return }
        var candidate = values; candidate[key] = .bool(false)
        guard commitValues(candidate) else { return }
        if userInitiated { dispatchUserEvent(node.configuration?.advanced?.dialog?.onCancel, node: node) }
    }
    func advanceDialog(_ node: NativeAppDefinition.Node, forward: Bool) {
        guard let key = node.configuration?.advanced?.dialog?.stepKey, let step = values[key]?.number else { return }
        if forward, let child = node.children?[Int(step)], let invalid = invalidField(in: child) {
            error = L.format("apps.control.invalid", text(invalid.textKey ?? definition.manifest.nameKey)); return
        }
        setValue(.number(max(0, min(Double((node.children?.count ?? 1) - 1), step + (forward ? 1 : -1)))), key: key)
    }
    func advancedValidationIssue(_ node: NativeAppDefinition.Node, value: NativeAppValue) -> String? {
        guard let options = node.configuration?.advanced?.validation else { return nil }
        var valid = true
        if let pattern = options.pattern {
            let string = value.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !string.isEmpty {
                switch pattern {
                case "email":
                    let parts = string.split(separator: "@", omittingEmptySubsequences: false)
                    valid = parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !string.contains(where: \.isWhitespace)
                case "url":
                    let url = URLComponents(string: string)
                    valid = url?.scheme == "https" && !(url?.host ?? "").isEmpty && url?.user == nil && url?.password == nil
                case "integer": valid = Double(string).map { $0.isFinite && $0.rounded() == $0 } ?? false
                case "decimal": valid = Double(string)?.isFinite == true
                case "phone": valid = string.filter(\.isNumber).count >= 3 && string.allSatisfy { $0.isNumber || "+- ().".contains($0) }
                default: valid = false
                }
            }
        }
        if let binding = options.equalTo { valid = valid && value == resolve(binding) }
        if let allowed = options.allowedValues { valid = valid && allowed.contains(value) }
        for condition in options.conditions ?? [] { valid = valid && condition.evaluate { resolve($0) } }
        return valid ? nil : options.messageKey.map(text) ?? L.string("apps.control.constraint")
    }
    func editSourceRows(_ sourceID: String, rows: [NativeAppValue], node: NativeAppDefinition.Node?, row: HostDataRow? = nil) {
        guard let source = definition.dataSources[sourceID], source.kind == .state, let key = source.stateKey, let root = values[key] else { return }
        do {
            let value = NativeAppValue.array(rows)
            let next = try root.setting(source.statePath ?? [], to: value)
            var candidate = values; candidate[key] = next
            guard commitValues(candidate, recordUndo: true) else { return }
            if let node { dispatchUserEvent(node.onChange, node: node, row: row, event: valueEvent(node, value: value, row: row)) }
        } catch { self.error = L.errorDescription(error) }
    }
    func insertSourceRow(_ node: NativeAppDefinition.Node) {
        guard isActive, !isBusy, let sourceID = node.source, let source = definition.dataSources[sourceID],
              var array = definition.stateSourceValue(source, values: values)?.array else { return }
        var fields = (source.columns ?? [:]).mapValues { type -> NativeAppValue in
            switch type { case .number: .number(0); case .bool: .bool(false); default: .string("") }
        }
        fields["id"] = .string(UUID().uuidString.lowercased()); fields["title"] = .string(L.string("apps.control.newRow"))
        array.append(.object(fields)); editSourceRows(sourceID, rows: array, node: node)
    }
    func deleteSourceRows(_ node: NativeAppDefinition.Node) {
        guard isActive, !isBusy, let sourceID = node.source, let source = definition.dataSources[sourceID],
              let array = definition.stateSourceValue(source, values: values)?.array else { return }
        var selected = Set(values[node.configuration?.selectionKey ?? ""]?.array?.map(\.string) ?? [])
        guard !selected.isEmpty else { return }
        if node.type == .outline {
            let parent = node.configuration?.parentKey ?? "parent"
            for _ in 0..<16 {
                let children = Set(array.filter { selected.contains($0.object?[parent]?.string ?? "") }.compactMap { $0.object?["id"]?.string })
                let next = selected.union(children); if next == selected { break }; selected = next
            }
        }
        editSourceRows(sourceID, rows: array.filter { !selected.contains($0.object?["id"]?.string ?? "") }, node: node)
        if error == nil, let key = node.configuration?.selectionKey { setValue(.array([]), key: key) }
    }
    @discardableResult
    func moveSourceRows(_ node: NativeAppDefinition.Node, ids: [String], to destination: Int) -> Bool {
        guard isActive, !isBusy, canInteract(node), node.configuration?.advanced?.collection?.reorderable == true,
              let sourceID = node.source, let source = definition.dataSources[sourceID],
              let array = definition.stateSourceValue(source, values: values)?.array,
              (0...array.count).contains(destination), !ids.isEmpty else { return false }
        let selected = Set(ids), moving = array.filter { selected.contains($0.object?["id"]?.string ?? "") }
        guard moving.count == selected.count else { return false }
        var remaining = array.filter { !selected.contains($0.object?["id"]?.string ?? "") }
        let before = array.prefix(destination).filter { selected.contains($0.object?["id"]?.string ?? "") }.count
        remaining.insert(contentsOf: moving, at: min(remaining.count, destination - before))
        error = nil; editSourceRows(sourceID, rows: remaining, node: nil)
        guard error == nil else { return false }
        var event = valueEvent(node, value: .array(remaining)); event["selection"] = .array(ids.map(NativeAppValue.string))
        dispatchUserEvent(node.onMove, node: node, event: event); return true
    }
}
