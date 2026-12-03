import Foundation

extension NativeAppDefinition {
    func validateAdvancedNode(_ node: Node, path: String, label: (String) throws -> Void) throws {
        func require(_ valid: Bool, _ field: String = "") throws { if !valid { throw NativeAppError(.invalidDefinition, path: path + field) } }
        let extraActions = [node.onDoubleClick, node.onMove, node.onFocus, node.onBlur, node.onEscape].compactMap { $0 }
        let advanced = node.configuration?.advanced
        guard manifest.dslVersion >= 7 else {
            try require(!node.type.isV7Control && node.statePath == nil && advanced == nil && extraActions.isEmpty); return
        }
        for action in extraActions { try require(actions[action] != nil) }
        let inputs: Set<Node.Kind> = [.textField, .textEditor, .toggle, .picker, .filePicker, .imagePicker, .numberField, .slider, .stepper, .datePicker, .colorPicker, .fontPicker, .comboBox, .searchField, .secureField, .multiPicker, .filesPicker, .folderPicker,
            .richTextEditor, .codeEditor, .markdownEditor, .tokenField, .pathControl, .rating, .rangeSlider, .dateRangePicker, .fontDescriptor, .canvas]
        if let parts = node.statePath { try require(inputs.contains(node.type) && NativeAppValue.validPath(parts) && !parts.isEmpty && controlValue(node) != nil, ".statePath") }
        let focusInputs: Set<Node.Kind> = [.textField, .textEditor, .numberField, .comboBox, .searchField, .secureField, .tokenField, .richTextEditor, .codeEditor, .markdownEditor, .canvas]
        try require(node.onFocus == nil && node.onBlur == nil || focusInputs.contains(node.type))
        try require(node.onEscape == nil || focusInputs.contains(node.type) || [.list, .table, .grid, .outline, .navigationStack, .navigationSplitView].contains(node.type))
        try require(node.onDoubleClick == nil || [.list, .table, .grid, .outline, .image, .pdf, .canvas].contains(node.type))
        try require(node.onMove == nil || ([.list, .table, .grid, .outline].contains(node.type) && advanced?.collection?.reorderable == true))
        let config = node.configuration ?? .init()
        let value = controlValue(node)
        if inputs.contains(node.type), node.type.isV7Control { try require(node.textKey != nil && value != nil) }
        switch node.type {
        case .richTextEditor: _ = try NativeAppRichTextDocument.parse(value ?? .null)
        case .fontDescriptor: _ = try NativeAppFontDescriptor.parse(value ?? .null)
        case .canvas: _ = try NativeAppCanvasScene.parse(value ?? .null)
        case .codeEditor, .markdownEditor, .pathControl:
            try require(value?.valueType == .string)
            if node.type == .pathControl, advanced?.file?.mode != "file" { try require(state[node.stateKey ?? ""]?.persistent == false && value == .string("")) }
        case .tokenField:
            try validateTokens(value ?? .null)
            if let source = node.source { try require(dataSources[source] != nil && node.options == nil) }
            for key in node.options ?? [] { try label(key) }
            try require((node.options?.count ?? 0) <= 64)
        case .rating:
            try require(value?.valueType == .number && (config.minimum ?? 0) >= 0 && (config.maximum ?? 5) <= 10
                        && (config.minimum ?? 0) < (config.maximum ?? 5) && (config.step ?? 1) == 1 && (config.minimum ?? 0).rounded() == (config.minimum ?? 0) && (config.maximum ?? 5).rounded() == (config.maximum ?? 5))
        case .rangeSlider, .dateRangePicker:
            try validateRange(value ?? .null, node: node)
            if node.type == .rangeSlider { try require((config.minimum ?? 0) < (config.maximum ?? 100) && ((config.maximum ?? 100) - (config.minimum ?? 0)).isFinite) }
            else { try require((config.minimum ?? Date.distantPast.timeIntervalSince1970) >= Date.distantPast.timeIntervalSince1970 && (config.maximum ?? Date.distantFuture.timeIntervalSince1970) <= Date.distantFuture.timeIntervalSince1970) }
        case .navigationSplitView:
            let style = advanced?.navigation?.style ?? (node.source == nil ? "pages" : "data")
            if style == "columns" { try require((2...3).contains(node.children?.count ?? 0) && node.stateKey == nil && node.source == nil) }
            else {
                try require(value?.valueType == .string)
                if let source = node.source { try require(style == "data" && dataSources[source] != nil && node.children?.count == 1) }
                else {
                    try require(style == "pages" && node.children?.contains(where: { $0.id == value?.string }) == true)
                    for child in node.children ?? [] { try require(child.textKey != nil) }
                }
            }
        case .navigationStack:
            try require(value?.valueType == .array && !(node.children ?? []).isEmpty)
            try validateNavigation(value ?? .null, node: node)
        case .window:
            try require(node.textKey != nil && value == .bool(false) && state[node.stateKey ?? ""]?.persistent == false && node.statePath == nil)
        case .markdown:
            guard let binding = node.binding else { throw NativeAppError(.invalidDefinition, path: path) }; try require(try type(of: binding) == .string)
        case .badge:
            try require((node.textKey != nil) != (node.binding != nil))
            if let binding = node.binding { try require([.string, .number].contains(try type(of: binding))) }
        case .link: try require(node.textKey != nil && actions[node.action ?? ""] != nil)
        default: break
        }
        if node.type.isV7Control {
            let usesChildren = node.type.isContainer
            try require(usesChildren || node.children == nil)
            try require(node.action == nil || node.type == .link)
            try require(node.options == nil || node.type == .tokenField)
            try require(node.source == nil || [.navigationSplitView, .tokenField].contains(node.type))
            try require(node.binding == nil || [.markdown, .badge].contains(node.type))
            try require(node.stateKey == nil || inputs.contains(node.type) || [.navigationSplitView, .navigationStack, .window].contains(node.type))
        }
        guard let advanced else { return }
        if let layout = advanced.layout {
            for number in [layout.width, layout.minWidth, layout.maxWidth, layout.minHeight, layout.maxHeight].compactMap({ $0 }) { try require(number.isFinite && (0...4096).contains(number)) }
            try require((layout.minWidth ?? 0) <= (layout.maxWidth ?? 4096) && (layout.minHeight ?? 0) <= (layout.maxHeight ?? 4096))
            try require((0...80).contains(layout.padding ?? 0) && (0...80).contains(layout.spacing ?? 12) && (0...16).contains(layout.borderWidth ?? 0)
                        && (0...128).contains(layout.cornerRadius ?? 0) && (0...1).contains(layout.opacity ?? 1))
            for color in [layout.foreground, layout.background, layout.borderColor].compactMap({ $0 }) { try require(Self.validColor(color) || ["primary", "secondary", "accent", "clear"].contains(color)) }
            if let alignment = layout.alignment { try require(["leading", "center", "trailing", "top", "bottom", "topLeading", "topTrailing", "bottomLeading", "bottomTrailing"].contains(alignment)) }
            if let key = layout.fontKey { _ = try NativeAppFontDescriptor.parse(state[key]?.initial ?? .null) }
            try require((4...288).contains(layout.fontSize ?? 14) && (1...128).contains(layout.lineLimit ?? 128))
            if let weight = layout.fontWeight { try require(["regular", "medium", "semibold", "bold", "light"].contains(weight)) }
            if let key = layout.accessibilityLabelKey { try label(key) }
        }
        if let editor = advanced.editor {
            if node.type == .tokenField { try require(editor.language == nil && editor.showsLineNumbers == nil && editor.showsPreview == nil && editor.tabWidth == nil && editor.wraps == nil) }
            try require([.richTextEditor, .codeEditor, .markdownEditor, .tokenField].contains(node.type))
            if let language = editor.language { try require(["plain", "json", "python", "swift", "javascript", "sql", "markdown"].contains(language) && node.type == .codeEditor) }
            try require([2, 4, 8].contains(editor.tabWidth ?? 4))
            if let key = editor.placeholderKey { try label(key) }
            try require(editor.showsPreview == nil || node.type == .markdownEditor)
            try require(editor.showsLineNumbers == nil || node.type == .codeEditor)
        }
        if let navigation = advanced.navigation {
            try require(node.type == .navigationSplitView)
            if let style = navigation.style { try require(["pages", "data", "columns"].contains(style)) }
            try require((140...500).contains(navigation.sidebarWidth ?? 220))
            if let key = navigation.visibilityKey { try require(state[key]?.initial.valueType == .string && ["all", "doubleColumn", "detailOnly"].contains(state[key]?.initial.string ?? "")) }
        }
        if let dialog = advanced.dialog {
            try require([.sheet, .popover].contains(node.type) && node.statePath == nil && state[node.stateKey ?? ""]?.persistent == false && value == .bool(false))
            let keys = dialog.keys ?? []
            try require(keys.count <= 16 && Set(keys).count == keys.count && keys.allSatisfy { state[$0] != nil && !allNodes.compactMap { $0.configuration?.advanced?.dialog?.stepKey }.contains($0) && !allNodes.filter { [.sheet, .popover, .alert, .window].contains($0.type) }.compactMap(\.stateKey).contains($0) })
            if let result = dialog.resultKey {
                try require(state[result]?.initial.valueType == .object && !keys.contains(result) && result != node.stateKey)
                try require(!allNodes.contains(where: { $0.type == .secureField && keys.contains($0.stateKey ?? "") }))
            }
            if let step = dialog.stepKey { try require(state[step]?.initial == .number(0) && (2...8).contains(node.children?.count ?? 0) && !keys.contains(step) && state[step]?.persistent == false) }
            for action in [dialog.onCommit, dialog.onCancel].compactMap({ $0 }) { try require(actions[action] != nil) }
        }
        if let collection = advanced.collection {
            try require([.list, .table, .grid, .outline].contains(node.type))
            let source = dataSources[node.source ?? ""]
            if collection.insertable == true || collection.deletable == true || collection.reorderable == true { try require(source?.kind == .state) }
            if collection.deletable == true { try require(config.selectionKey != nil) }
            if collection.reorderable == true { try require(source?.searchKey == nil && source?.searchBinding == nil) }
            try require((18...100).contains(collection.rowHeight ?? 24))
            if let key = collection.visibilityKey { try require(node.type == .table && state[key]?.initial.valueType == .array && config.columns != nil) }
            if let key = collection.sortKey { try require(node.type == .table && state[key]?.initial.valueType == .array) }
        }
        if let font = advanced.font {
            try require(node.type == .fontDescriptor)
            if let key = font.sampleKey { try label(key) }
        }
        if let date = advanced.date { try require([.datePicker, .dateRangePicker].contains(node.type) && ["compact", "field", "graphical"].contains(date.style ?? "compact")) }
        if let canvas = advanced.canvas {
            try require(node.type == .canvas)
            if let key = canvas.toolKey { try require(state[key]?.initial.valueType == .string && ["select", "rectangle", "ellipse", "line", "freehand", "text", "image", "erase"].contains(state[key]?.initial.string ?? "")) }
            if let key = canvas.imageKey { try require(state[key]?.initial.valueType == .string) }
            if let key = canvas.textKey { try require(state[key]?.initial.valueType == .string) }
        }
        if let window = advanced.window {
            try require(node.type == .window)
            for size in [window.width ?? 800, window.height ?? 600, window.minWidth ?? 320, window.minHeight ?? 240] { try require(size.isFinite && (200...2000).contains(size)) }
            if let key = window.frameKey { try validateFrame(state[key]?.initial ?? .null) }
        }
        if let validation = advanced.validation {
            try require(inputs.contains(node.type))
            if let pattern = validation.pattern { try require(["email", "url", "integer", "decimal", "phone"].contains(pattern) && value?.valueType == .string) }
            if let binding = validation.equalTo { try require(try type(of: binding) == value?.valueType) }
            if let values = validation.allowedValues { try require(!values.isEmpty && values.count <= 64 && values.allSatisfy { $0.valueType == value?.valueType && $0.isBounded }) }
            try require((validation.conditions?.count ?? 0) <= 8)
            for condition in validation.conditions ?? [] { try condition.validate(version: 7, path: path, type: { try type(of: $0, path: $1) }) }
            if let key = validation.messageKey { try label(key) }
        }
        if let number = advanced.number {
            try require([.numberField, .slider, .stepper].contains(node.type))
            try require(["decimal", "percent", "currency", "scientific"].contains(number.style ?? "decimal"))
            if let currency = number.currencyCode { try require(currency.utf8.count == 3 && currency.utf8.allSatisfy { (65...90).contains($0) } && number.style == "currency") }
        }
        if let file = advanced.file {
            try require([.pathControl, .folderPicker, .filesPicker].contains(node.type))
            if node.type == .filesPicker { try require(file.mode == nil) }
            else { try require(file.recursive == nil && file.limit == nil) }
            try require(["file", "directory"].contains(file.mode ?? "directory") && (1...32).contains(file.limit ?? 32))
            if node.type != .filesPicker && file.mode != "file" { try require(state[node.stateKey ?? ""]?.persistent == false && value == .string("")) }
        }
    }

    func validateAdvancedAction(_ action: Action, path: String) throws {
        func require(_ valid: Bool) throws { if !valid { throw NativeAppError(.invalidDefinition, path: path) } }
        try require(manifest.dslVersion >= 7 && action.source == nil && action.stateKey == nil && action.value == nil && action.values == nil && action.fields == nil)
        let config = action.advanced ?? .init()
        switch action.type {
        case .updateState:
            try require(!(config.mutations ?? []).isEmpty && (config.mutations?.count ?? 0) <= 16 && config.condition == nil && config.nodeID == nil && config.then == nil && config.otherwise == nil)
            for mutation in config.mutations ?? [] {
                try require(state[mutation.stateKey] != nil && NativeAppValue.validPath(mutation.path ?? []))
                for binding in [mutation.value, mutation.id, mutation.index].compactMap({ $0 }) { _ = try type(of: binding, path: path) }
                if let id = mutation.id { try require(try type(of: id) == .string) }
                if let index = mutation.index { try require(try type(of: index) == .number) }
                switch mutation.operation {
                case .set, .append: try require(mutation.value != nil && mutation.id == nil && mutation.index == nil)
                case .remove: try require(!(mutation.path ?? []).isEmpty && mutation.value == nil && mutation.id == nil && mutation.index == nil)
                case .insert: try require(mutation.value != nil && mutation.index != nil && mutation.id == nil)
                case .updateRow: try require(mutation.id != nil && mutation.value != nil && mutation.index == nil && (try type(of: mutation.value!)) == .object)
                case .deleteRow: try require(mutation.id != nil && mutation.value == nil && mutation.index == nil)
                case .moveRow: try require(mutation.id != nil && mutation.index != nil && mutation.value == nil)
                }
            }
        case .branch:
            guard let condition = config.condition else { throw NativeAppError(.invalidDefinition, path: path) }
            try condition.validate(version: 7, path: path, type: { try type(of: $0, path: $1) })
            try require(config.mutations == nil && config.nodeID == nil && !(config.then ?? []).isEmpty && (config.then?.count ?? 0) <= 16 && (config.otherwise?.count ?? 0) <= 16)
            for id in (config.then ?? []) + (config.otherwise ?? []) { try require(actions[id] != nil) }
        case .beginDialog, .commitDialog, .cancelDialog:
            try require(allNodes.contains { $0.id == config.nodeID && [.sheet, .popover].contains($0.type) })
            try require(config.mutations == nil && config.condition == nil && config.then == nil && config.otherwise == nil)
        case .focus:
            try require(allNodes.contains { $0.id == config.nodeID && [.textField, .textEditor, .numberField, .secureField, .searchField, .comboBox, .tokenField, .richTextEditor, .codeEditor, .markdownEditor, .canvas].contains($0.type) })
            try require(config.mutations == nil && config.condition == nil && config.then == nil && config.otherwise == nil)
        case .importDirectory:
            try require(allNodes.contains { $0.id == config.nodeID && $0.type == .filesPicker && $0.configuration?.directoryKey != nil })
            try require(config.mutations == nil && config.condition == nil && config.then == nil && config.otherwise == nil)
        case .undo, .redo, .resetState: try require(action.advanced == nil)
        default: throw NativeAppError(.invalidDefinition, path: path)
        }
    }

    func validateAdvancedReferences() throws {
        guard manifest.dslVersion >= 7 else { return }
        var visiting: Set<String> = [], costs: [String: Int] = [:], heights: [String: Int] = [:]
        func cost(_ id: String, depth: Int) throws -> Int {
            guard depth <= 8, !visiting.contains(id), let action = actions[id] else { throw NativeAppError(.invalidDefinition, path: "actions." + id) }
            if let cached = costs[id] { guard depth + (heights[id] ?? 0) <= 8 else { throw NativeAppError(.tooLarge, path: "actions." + id) }; return cached }
            visiting.insert(id); defer { visiting.remove(id) }
            var result = 1
            if action.type == .commitDialog, let target = allNodes.first(where: { $0.id == action.advanced?.nodeID }), let callback = target.configuration?.advanced?.dialog?.onCommit { result += try cost(callback, depth: depth + 1) }
            if action.type == .sequence { for step in action.steps ?? [] { result += try cost(step, depth: depth + 1) } }
            if action.type == .branch {
                let thenCost = try (action.advanced?.then ?? []).reduce(0) { try $0 + cost($1, depth: depth + 1) }
                let elseCost = try (action.advanced?.otherwise ?? []).reduce(0) { try $0 + cost($1, depth: depth + 1) }
                result += max(thenCost, elseCost)
            }
            var children = action.steps ?? []
            children += (action.advanced?.then ?? []) + (action.advanced?.otherwise ?? [])
            if action.type == .commitDialog, let target = allNodes.first(where: { $0.id == action.advanced?.nodeID }), let callback = target.configuration?.advanced?.dialog?.onCommit { children.append(callback) }
            let height = children.map { (heights[$0] ?? 0) + 1 }.max() ?? 0
            guard result <= 64, depth + height <= 8 else { throw NativeAppError(.tooLarge, path: "actions." + id) }; costs[id] = result; heights[id] = height; return result
        }
        for id in actions.keys { _ = try cost(id, depth: 0) }
        for node in allNodes {
            if node.type == .window {
                guard !descendants(of: node).contains(where: { $0.type == .window }), nodePath(to: node.id)?.dropLast().allSatisfy({ [.vstack, .hstack, .zstack, .groupBox, .scrollView, .form, .lazyVstack, .lazyHstack].contains($0.type) }) == true else { throw NativeAppError(.invalidDefinition, path: node.id) }
            }
            if let cancel = node.configuration?.advanced?.dialog?.onCancel { try requireLocal(cancel, visiting: []) }
        }
        guard allNodes.filter({ $0.type == .window }).count <= 8 else { throw NativeAppError(.tooLarge, path: "windows") }
    }
    private func requireLocal(_ id: String, visiting: Set<String>) throws {
        guard !visiting.contains(id), let action = actions[id], [.setState, .transformState, .updateState, .branch, .sequence, .focus, .refresh].contains(action.type) else { throw NativeAppError(.invalidDefinition, path: "actions." + id) }
        for child in (action.steps ?? []) + (action.advanced?.then ?? []) + (action.advanced?.otherwise ?? []) { try requireLocal(child, visiting: visiting.union([id])) }
    }
    public func descendants(of node: Node) -> [Node] { (node.children ?? []).flatMap { [$0] + descendants(of: $0) } }
    public func nodePath(to id: String) -> [Node]? {
        var pending: [[Node]] = [[views]]
        while let path = pending.popLast(), let node = path.last {
            if node.id == id { return path }
            for child in (node.children ?? []) + (node.contextMenu ?? []) { pending.append(path + [child]) }
        }
        return nil
    }

    func validateAdvancedState(_ values: [String: NativeAppValue]) throws {
        guard manifest.dslVersion >= 7 else { return }
        for node in allNodes {
            let value = controlValue(node, values: values) ?? .null
            switch node.type {
            case .richTextEditor: _ = try NativeAppRichTextDocument.parse(value)
            case .fontDescriptor: _ = try NativeAppFontDescriptor.parse(value)
            case .canvas: _ = try NativeAppCanvasScene.parse(value)
            case .tokenField: try validateTokens(value)
            case .rangeSlider, .dateRangePicker: try validateRange(value, node: node)
            case .rating:
                guard let number = value.number, number >= (node.configuration?.minimum ?? 0), number <= (node.configuration?.maximum ?? 5), number.rounded() == number else { throw NativeAppError(.incompatibleState, path: node.id) }
            case .navigationStack: try validateNavigation(value, node: node)
            case .navigationSplitView:
                if node.source == nil && node.configuration?.advanced?.navigation?.style != "columns" {
                    guard node.children?.contains(where: { $0.id == value.string }) == true else { throw NativeAppError(.incompatibleState, path: node.id) }
                }
            default: break
            }
            if let key = node.configuration?.advanced?.window?.frameKey { try validateFrame(values[key] ?? state[key]?.initial ?? .null) }
            if let key = node.configuration?.advanced?.navigation?.visibilityKey {
                guard ["all", "doubleColumn", "detailOnly"].contains((values[key] ?? state[key]?.initial)?.string ?? "") else { throw NativeAppError(.incompatibleState, path: key) }
            }
            if let key = node.configuration?.advanced?.dialog?.stepKey {
                guard let step = (values[key] ?? state[key]?.initial)?.number, step.rounded() == step, (0..<Double(node.children?.count ?? 0)).contains(step) else { throw NativeAppError(.incompatibleState, path: key) }
            }
            if let key = node.configuration?.advanced?.collection?.visibilityKey {
                let columns = Set(node.configuration?.columns?.map(\.key) ?? [])
                guard let ids = (values[key] ?? state[key]?.initial)?.array, ids.allSatisfy({ $0.valueType == .string && columns.contains($0.string) }), Set(ids.map(\.string)).count == ids.count else { throw NativeAppError(.incompatibleState, path: key) }
            }
            if let key = node.configuration?.advanced?.collection?.sortKey {
                guard let sort = (values[key] ?? state[key]?.initial)?.array, sort.count <= 4 else { throw NativeAppError(.incompatibleState, path: key) }
                for value in sort {
                    let item = try value.requireKeys(["key", "ascending"])
                    guard item["key"]?.valueType == .string, item["ascending"]?.valueType == .bool,
                          node.configuration?.columns?.contains(where: { $0.key == item["key"]?.string }) == true else { throw NativeAppError(.incompatibleState, path: key) }
                }
            }
        }
    }
    private func validateTokens(_ value: NativeAppValue) throws {
        guard let array = value.array, array.count <= 64, array.allSatisfy({ $0.valueType == .string && !$0.string.isEmpty && $0.string.utf8.count <= 256 }), Set(array.map(\.string)).count == array.count else { throw NativeAppError(.invalidDefinition, path: "tokens") }
    }
    private func validateRange(_ value: NativeAppValue, node: Node) throws {
        let date = node.type == .dateRangePicker
        let object = try value.requireKeys(date ? ["start", "end"] : ["lower", "upper"])
        guard object.count == 2, let lower = object[date ? "start" : "lower"]?.number, let upper = object[date ? "end" : "upper"]?.number,
              lower.isFinite, upper.isFinite, lower <= upper,
              lower >= (node.configuration?.minimum ?? (date ? Date.distantPast.timeIntervalSince1970 : 0)),
              upper <= (node.configuration?.maximum ?? (date ? Date.distantFuture.timeIntervalSince1970 : 100)) else { throw NativeAppError(.invalidDefinition, path: node.id) }
    }
    private func validateNavigation(_ value: NativeAppValue, node: Node) throws {
        let ids = Set((node.children ?? []).map(\.id))
        guard let array = value.array, array.count <= 8, array.allSatisfy({ $0.valueType == .string && ids.contains($0.string) }) else { throw NativeAppError(.invalidDefinition, path: node.id) }
    }
    private func validateFrame(_ value: NativeAppValue) throws {
        let frame = try value.requireKeys(["x", "y", "width", "height"])
        guard frame.count == 4, frame.values.allSatisfy({ $0.number?.isFinite == true }),
              abs(frame["x"]!.number!) <= 100000, abs(frame["y"]!.number!) <= 100000,
              (200...4000).contains(frame["width"]!.number!), (200...4000).contains(frame["height"]!.number!) else { throw NativeAppError(.invalidDefinition, path: "window.frame") }
    }
}

public enum NativeAppMutationInterpreter {
    public static func apply(_ mutations: [NativeAppStateMutation], to values: [String: NativeAppValue],
                             resolve: (NativeAppDefinition.Binding, [String: NativeAppValue]) throws -> NativeAppValue) throws -> [String: NativeAppValue] {
        guard mutations.count <= 16 else { throw NativeAppError(.tooLarge) }
        var candidate = values
        for mutation in mutations {
            guard let root = candidate[mutation.stateKey] else { throw NativeAppError(.missing) }
            let path = mutation.path ?? []
            let current = root.at(path)
            let replacement: NativeAppValue?
            switch mutation.operation {
            case .set:
                guard let binding = mutation.value else { throw NativeAppError(.invalidDefinition) }; replacement = try resolve(binding, candidate)
            case .remove: replacement = nil
            case .append, .insert, .updateRow, .deleteRow, .moveRow:
                guard var array = current?.array else { throw NativeAppError(.invalidDefinition) }
                let item = try mutation.value.map { try resolve($0, candidate) }
                let rawIndex = try mutation.index.map { try resolve($0, candidate).number }
                var index: Int?
                if let rawIndex {
                    guard let number = rawIndex, number.isFinite, number.rounded() == number, (0...Double(array.count)).contains(number) else { throw NativeAppError(.invalidDefinition) }
                    index = Int(number)
                }
                if mutation.operation == .append { guard let item else { throw NativeAppError(.invalidDefinition) }; array.append(item) }
                else if mutation.operation == .insert { guard let item, let index else { throw NativeAppError(.invalidDefinition) }; array.insert(item, at: index) }
                else {
                    guard let binding = mutation.id, case .string(let id) = try resolve(binding, candidate), let old = array.firstIndex(where: { $0.object?["id"] == .string(id) }) else { throw NativeAppError(.missing) }
                    switch mutation.operation {
                    case .updateRow:
                        guard var row = array[old].object, let fields = item?.object, fields["id"] == nil || fields["id"] == .string(id) else { throw NativeAppError(.invalidDefinition) }
                        row.merge(fields) { _, value in value }; array[old] = .object(row)
                    case .deleteRow: array.remove(at: old)
                    case .moveRow:
                        guard let index else { throw NativeAppError(.invalidDefinition) }
                        let row = array.remove(at: old); array.insert(row, at: min(index, array.count))
                    default: break
                    }
                }
                replacement = .array(array)
            }
            if path.isEmpty, replacement?.valueType != root.valueType { throw NativeAppError(.incompatibleState, path: mutation.stateKey) }
            let result = try root.setting(path, to: replacement)
            guard result.isBounded else { throw NativeAppError(.tooLarge) }
            candidate[mutation.stateKey] = result
        }
        return candidate
    }
}
