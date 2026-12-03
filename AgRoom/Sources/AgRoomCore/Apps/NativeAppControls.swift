import Foundation
import UniformTypeIdentifiers

public struct NativeAppCondition: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case isTrue, isFalse, isEmpty, isNotEmpty, equals, notEquals, greater, less
        case all, any, not, contains, startsWith, endsWith, greaterOrEqual, lessOrEqual
    }
    public var binding: NativeAppDefinition.Binding?
    public var operation: Operation
    public var value: NativeAppDefinition.Binding?
    public var conditions: [NativeAppCondition]?

    public func evaluate(resolve: (NativeAppDefinition.Binding) -> NativeAppValue) -> Bool {
        switch operation {
        case .all: return conditions?.allSatisfy { $0.evaluate(resolve: resolve) } ?? false
        case .any: return conditions?.contains { $0.evaluate(resolve: resolve) } ?? false
        case .not: return conditions?.first.map { !$0.evaluate(resolve: resolve) } ?? false
        default: break
        }
        guard let binding else { return false }
        let left = resolve(binding)
        let empty: Bool
        switch left {
        case .array(let values): empty = values.isEmpty
        case .object(let values): empty = values.isEmpty
        default: empty = left.string.isEmpty
        }
        switch operation {
        case .isTrue: return left == .bool(true)
        case .isFalse: return left == .bool(false)
        case .isEmpty: return empty
        case .isNotEmpty: return !empty
        case .equals: return value.map { left == resolve($0) } ?? false
        case .notEquals: return value.map { left != resolve($0) } ?? false
        case .greater: return value.flatMap { resolve($0).number }.flatMap { right in left.number.map { $0 > right } } ?? false
        case .less: return value.flatMap { resolve($0).number }.flatMap { right in left.number.map { $0 < right } } ?? false
        case .greaterOrEqual: return value.flatMap { resolve($0).number }.flatMap { right in left.number.map { $0 >= right } } ?? false
        case .lessOrEqual: return value.flatMap { resolve($0).number }.flatMap { right in left.number.map { $0 <= right } } ?? false
        case .contains: return value.map { left.array?.contains(resolve($0)) ?? left.string.contains(resolve($0).string) } ?? false
        case .startsWith: return value.map { left.string.hasPrefix(resolve($0).string) } ?? false
        case .endsWith: return value.map { left.string.hasSuffix(resolve($0).string) } ?? false
        case .all, .any, .not: return false
        }
    }

    public var bindings: [NativeAppDefinition.Binding] {
        [binding, value].compactMap { $0 } + (conditions ?? []).flatMap(\.bindings)
    }
    static func checkJSON(_ value: Any, path: String, depth: Int = 0) throws {
        if depth == 0 {
            var pending: [Any] = [value], count = 0
            while let next = pending.popLast() { count += 1; guard count <= 64 else { throw NativeAppError(.tooLarge, path: path) }; pending += (next as? [String: Any])?["conditions"] as? [Any] ?? [] }
        }
        guard depth <= 8, let object = value as? [String: Any], Set(object.keys).isSubset(of: ["binding", "operation", "value", "conditions"]) else { throw NativeAppError(.invalidDefinition, path: path) }
        for key in ["binding", "value"] { if let value = object[key] { try NativeAppBindingSyntax.check(value, path: path + "." + key) } }
        if let value = object["conditions"] {
            guard let list = value as? [Any], !list.isEmpty && list.count <= 16 else { throw NativeAppError(.invalidDefinition, path: path) }
            for item in list { try checkJSON(item, path: path, depth: depth + 1) }
        }
    }
    func validate(version: Int, path: String, depth: Int = 0,
                  type: (NativeAppDefinition.Binding, String) throws -> NativeAppValue.ValueType) throws {
        func require(_ flag: Bool) throws { if !flag { throw NativeAppError(.invalidDefinition, path: path) } }
        try require(depth <= 8)
        if depth == 0 { var pending = [self], count = 0; while let next = pending.popLast() { count += 1; try require(count <= 64); pending += next.conditions ?? [] } }
        switch operation {
        case .all, .any, .not:
            try require(version >= 7 && binding == nil && value == nil && !(conditions ?? []).isEmpty && (conditions?.count ?? 0) <= 16)
            if operation == .not { try require(conditions?.count == 1) }
            for condition in conditions ?? [] { try condition.validate(version: version, path: path, depth: depth + 1, type: type) }
        default:
            guard let binding else { throw NativeAppError(.invalidDefinition, path: path) }
            try require(conditions == nil)
            let left = try type(binding, path)
            switch operation {
            case .isTrue, .isFalse: try require(left == .bool && value == nil)
            case .isEmpty, .isNotEmpty: try require(value == nil)
            case .equals, .notEquals: try require(value != nil && (try type(value!, path)) == left)
            case .greater, .less, .greaterOrEqual, .lessOrEqual:
                try require(left == .number && value != nil && (try type(value!, path)) == .number)
                if operation == .greaterOrEqual || operation == .lessOrEqual { try require(version >= 7) }
            case .startsWith, .endsWith:
                try require(version >= 7 && left == .string && value != nil && (try type(value!, path)) == .string)
            case .contains:
                try require(version >= 7 && value != nil && (left == .array || (left == .string && (try type(value!, path)) == .string)))
            case .all, .any, .not: break
            }
        }
    }
}

public struct NativeAppControlConfiguration: Codable, Equatable, Sendable {
    public struct Column: Codable, Equatable, Sendable, Identifiable {
        public var key: String
        public var labelKey: String
        public var width: Double?
        public var editable: Bool?
        public var format: String?
        public var id: String { key }
        public init(key: String, labelKey: String, width: Double? = nil, editable: Bool? = nil, format: String? = nil) {
            self.key = key; self.labelKey = labelKey; self.width = width; self.editable = editable; self.format = format
        }
    }
    public var minimum: Double?
    public var maximum: Double?
    public var step: Double?
    public var precision: Int?
    public var unitKey: String?
    public var required: Bool?
    public var minLength: Int?
    public var maxLength: Int?
    public var helpKey: String?
    public var messageKey: String?
    public var form: String?
    public var debounceMilliseconds: Int?
    public var dateComponents: String?
    public var timeZone: String?
    public var pickerStyle: String?
    public var selectionKey: String?
    public var fileStateKey: String?
    public var directoryKey: String?
    public var contentTypes: [String]?
    public var allowsImport: Bool?
    public var columns: [Column]?
    public var gridColumns: Int?
    public var cellWidth: Double?
    public var height: Double?
    public var axis: String?
    public var parentKey: String?
    public var icon: String?
    public var shortcut: String?
    public var modifiers: [String]?
    public var buttonStyle: String?
    public var role: String?
    public var total: Double?
    public var indeterminate: Bool?
    public var xKey: String?
    public var yKey: String?
    public var seriesKey: String?
    public var chartStyle: String?
    public var format: String?
    @NativeAppIndirect public var advanced: NativeAppAdvancedConfiguration? = nil

    public init() {}

    static func checkJSON(_ value: Any, path: String) throws {
        let known: Set<String> = [
            "minimum", "maximum", "step", "precision", "unitKey", "required", "minLength", "maxLength",
            "helpKey", "messageKey", "form", "debounceMilliseconds", "dateComponents", "timeZone", "pickerStyle",
            "selectionKey", "fileStateKey", "directoryKey", "contentTypes", "allowsImport", "columns", "gridColumns",
            "cellWidth", "height", "axis", "parentKey", "icon", "shortcut", "modifiers", "buttonStyle", "role",
            "total", "indeterminate", "xKey", "yKey", "seriesKey", "chartStyle", "format", "advanced"
        ]
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: known) else {
            throw NativeAppError(.invalidDefinition, path: path)
        }
        if let value = object["advanced"] { try NativeAppAdvancedConfiguration.checkJSON(value, path: path + ".advanced") }
        if let value = object["columns"] {
            guard let columns = value as? [[String: Any]], columns.allSatisfy({
                Set($0.keys).isSubset(of: ["key", "labelKey", "width", "editable", "format"])
            }) else { throw NativeAppError(.invalidDefinition, path: path + ".columns") }
        }
    }
}

extension NativeAppDefinition.Node.Kind {
    public var isContainer: Bool {
        [.form, .groupBox, .disclosureGroup, .tabs, .splitView, .grid, .menu, .toolbar, .sheet, .popover, .alert,
         .zstack, .scrollView, .lazyVstack, .lazyHstack, .navigationSplitView, .navigationStack, .window].contains(self)
    }
    public var isExtendedControl: Bool {
        ![.vstack, .hstack, .text, .textField, .textEditor, .toggle, .picker, .filePicker, .imagePicker,
          .button, .list, .divider, .resourcePicker, .table, .board].contains(self)
    }
    public var isV7Control: Bool {
        [.zstack, .scrollView, .lazyVstack, .lazyHstack, .spacer, .navigationSplitView, .navigationStack,
         .richTextEditor, .codeEditor, .markdownEditor, .markdown, .tokenField, .pathControl, .rating,
         .rangeSlider, .dateRangePicker, .fontDescriptor, .canvas, .window, .badge, .link].contains(self)
    }
}

extension NativeAppDefinition {
    /// All references and configuration fields are checked before a view or platform adapter is created.
    func validateControl(_ node: Node, path: String,
                         bindingType: (Binding, String) throws -> NativeAppValue.ValueType,
                         label: (String) throws -> Void) throws {
        let legacy = manifest.dslVersion < 6
        guard !legacy || node.configuration != nil || node.visibleWhen != nil || node.enabledWhen != nil
            || node.onChange != nil || node.onSubmit != nil || node.onSelect != nil || node.contextMenu != nil
            || node.type.isExtendedControl || (node.type == .picker && node.source != nil)
            || (node.type == .list && node.children != nil) else { return }
        try validateExtendedControl(node, path: path, bindingType: bindingType, label: label)
    }

    private func validateExtendedControl(_ node: Node, path: String,
                                        bindingType: (Binding, String) throws -> NativeAppValue.ValueType,
                                        label: (String) throws -> Void) throws {
        func require(_ condition: Bool, _ field: String = "") throws {
            guard condition else { throw NativeAppError(.invalidDefinition, path: path + field) }
        }
        let hasExtensions = node.configuration != nil || node.visibleWhen != nil || node.enabledWhen != nil
            || node.onChange != nil || node.onSubmit != nil || node.onSelect != nil || node.contextMenu != nil
        try require(manifest.dslVersion >= 6 || !hasExtensions)
        try require(manifest.dslVersion >= 7 || (node.configuration?.advanced == nil && node.statePath == nil
            && node.onDoubleClick == nil && node.onMove == nil && node.onFocus == nil && node.onBlur == nil && node.onEscape == nil && !node.type.isV7Control))
        try require(node.type != .picker || manifest.dslVersion >= 6 || node.source == nil)
        try require(manifest.dslVersion >= 6 || node.type != .list || node.children == nil)
        for action in [node.onChange, node.onSubmit, node.onSelect].compactMap({ $0 }) { try require(actions[action] != nil) }
        for condition in [node.visibleWhen, node.enabledWhen].compactMap({ $0 }) {
            try condition.validate(version: manifest.dslVersion, path: path, type: bindingType)
        }
        let config = node.configuration ?? .init()
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any] ?? [:]
        var allowed: Set<String> = ["helpKey"]
        if manifest.dslVersion >= 7 { allowed.insert("advanced") }
        let inputs: Set<Node.Kind> = [.textField, .textEditor, .numberField, .slider, .stepper, .datePicker,
            .colorPicker, .fontPicker, .comboBox, .searchField, .secureField, .picker, .multiPicker, .toggle, .filesPicker, .filePicker]
        let newInputs: Set<Node.Kind> = [.richTextEditor, .codeEditor, .markdownEditor, .tokenField, .pathControl, .rating, .rangeSlider, .dateRangePicker, .fontDescriptor, .canvas, .navigationSplitView, .navigationStack, .window]
        let changeControls = inputs.union([.imagePicker, .folderPicker, .disclosureGroup, .tabs]).union(manifest.dslVersion >= 7 ? newInputs : [])
        try require(node.onChange == nil || (changeControls.contains(node.type) || manifest.dslVersion >= 7 && [.list, .table, .grid, .outline].contains(node.type)), ".onChange")
        try require(node.onSubmit == nil || [.textField, .numberField, .comboBox, .searchField, .secureField, .tokenField, .codeEditor].contains(node.type), ".onSubmit")
        try require(node.onSelect == nil || [.list, .table, .grid, .outline, .navigationSplitView, .canvas, .pathControl].contains(node.type), ".onSelect")
        if inputs.contains(node.type) || newInputs.contains(node.type) { allowed.formUnion(["required", "minLength", "maxLength", "debounceMilliseconds"]) }
        switch node.type {
        case .numberField, .slider, .stepper: allowed.formUnion(["minimum", "maximum", "step", "precision", "unitKey"])
        case .datePicker: allowed.formUnion(["minimum", "maximum", "dateComponents", "timeZone"])
        case .fontPicker: allowed.insert("fileStateKey")
        case .picker: allowed.insert("pickerStyle")
        case .button: allowed.formUnion(["icon", "shortcut", "modifiers", "buttonStyle", "role", "form"])
        case .filePicker, .filesPicker: allowed.formUnion(["allowsImport", "contentTypes", "directoryKey"])
        case .folderPicker: break
        case .table: allowed.formUnion(["columns", "selectionKey", "height"])
        case .grid: allowed.formUnion(["gridColumns", "cellWidth", "selectionKey"])
        case .outline: allowed.formUnion(["parentKey", "selectionKey", "height"])
        case .list: allowed.formUnion(["selectionKey", "height"])
        case .splitView: allowed.formUnion(["axis", "height"])
        case .form, .tabs: allowed.insert("height")
        case .sheet, .popover, .alert: allowed.formUnion(["messageKey", "height"])
        case .progress, .gauge: allowed.formUnion(["total", "indeterminate"])
        case .chart: allowed.formUnion(["xKey", "yKey", "seriesKey", "chartStyle", "height", "columns"])
        case .image, .pdf, .media: allowed.insert("height")
        case .webPreview: allowed.formUnion(["height", "format"])
        case .label: allowed.insert("icon")
        case .rating: allowed.formUnion(["minimum", "maximum", "step"])
        case .rangeSlider: allowed.formUnion(["minimum", "maximum", "step", "precision", "unitKey"])
        case .dateRangePicker: allowed.formUnion(["minimum", "maximum", "dateComponents", "timeZone"])
        case .pathControl: allowed.formUnion(["allowsImport", "contentTypes", "directoryKey"])
        case .richTextEditor, .codeEditor, .markdownEditor, .markdown, .canvas, .navigationSplitView, .navigationStack: allowed.insert("height")
        case .scrollView: allowed.formUnion(["height", "axis"])
        default: break
        }
        try require(Set(encoded.keys).isSubset(of: allowed), ".configuration")
        for key in [config.unitKey, config.helpKey, config.messageKey].compactMap({ $0 }) { try label(key) }
        for number in [config.minimum, config.maximum, config.step, config.cellWidth, config.height, config.total].compactMap({ $0 }) {
            try require(number.isFinite)
        }
        try require((config.minimum ?? -Double.greatestFiniteMagnitude) <= (config.maximum ?? Double.greatestFiniteMagnitude))
        try require(config.step == nil || config.step! > 0)
        try require((0...8).contains(config.precision ?? 2))
        try require((0...32768).contains(config.minLength ?? 0) && (0...32768).contains(config.maxLength ?? 32768))
        try require((config.minLength ?? 0) <= (config.maxLength ?? 32768))
        try require((0...2000).contains(config.debounceMilliseconds ?? 300))
        try require((1...8).contains(config.gridColumns ?? 3) && (80...800).contains(config.cellWidth ?? 160))
        try require((80...800).contains(config.height ?? 280))
        try require((config.total ?? 1) > 0)
        if let zone = config.timeZone { try require(TimeZone(identifier: zone) != nil) }
        if node.type == .datePicker {
            try require((config.minimum ?? Date.distantPast.timeIntervalSince1970) >= Date.distantPast.timeIntervalSince1970
                        && (config.maximum ?? Date.distantFuture.timeIntervalSince1970) <= Date.distantFuture.timeIntervalSince1970)
        }
        if let components = config.dateComponents { try require(["date", "time", "dateAndTime"].contains(components)) }
        if let style = config.pickerStyle { try require(["menu", "segmented", "radio"].contains(style)) }
        if let axis = config.axis { try require(["horizontal", "vertical"].contains(axis)) }
        if let format = config.format { try require(["text", "html"].contains(format)) }
        if let style = config.chartStyle { try require(["line", "bar", "point", "area"].contains(style)) }
        if let icon = config.icon { try require(!icon.isEmpty && icon.utf8.count <= 80) }
        if let key = config.shortcut { try require(key.count == 1 && key.unicodeScalars.allSatisfy({ $0.isASCII })) }
        if let modifiers = config.modifiers {
            try require(config.shortcut != nil && Set(modifiers).count == modifiers.count && Set(modifiers).isSubset(of: ["command", "shift", "option", "control"]))
        }
        if let role = config.role { try require(["normal", "destructive", "cancel"].contains(role)) }
        if let style = config.buttonStyle { try require(["bordered", "prominent", "borderless"].contains(style)) }
        if let types = config.contentTypes { try require(!types.isEmpty && types.count <= 16 && types.allSatisfy { UTType($0) != nil }) }
        if let file = config.fileStateKey { try require(state[file]?.initial.valueType == .string) }
        if let directory = config.directoryKey { try require(state[directory]?.initial.valueType == .string && state[directory]?.persistent == false) }
        if let selection = config.selectionKey { try require(state[selection]?.initial.valueType == .array) }
        let numeric: Set<Node.Kind> = [.numberField, .slider, .stepper, .datePicker]
        if numeric.contains(node.type) { try require(controlValue(node)?.valueType == .number && node.textKey != nil) }
        if node.type == .slider {
            try require(config.minimum != nil && config.maximum != nil && config.minimum! < config.maximum!
                        && (config.maximum! - config.minimum!).isFinite)
        }
        let strings: Set<Node.Kind> = [.colorPicker, .fontPicker, .comboBox, .searchField, .secureField, .folderPicker]
        if strings.contains(node.type) { try require(controlValue(node)?.valueType == .string && node.textKey != nil) }
        if node.type == .secureField || node.type == .folderPicker {
            try require(state[node.stateKey ?? ""]?.persistent == false && controlValue(node) == .string(""))
        }
        if node.type == .colorPicker {
            try require(Self.validColor(controlValue(node)?.string ?? ""))
        }
        if [.multiPicker, .filesPicker].contains(node.type) { try require(controlValue(node)?.valueType == .array && node.textKey != nil) }
        if [.picker, .multiPicker, .comboBox].contains(node.type), node.source != nil {
            try require(dataSources[node.source ?? ""] != nil && node.options == nil)
        }
        if [.multiPicker, .comboBox].contains(node.type), node.source == nil {
            let options = node.options ?? []
            try require(!options.isEmpty && options.count <= 64 && Set(options).count == options.count)
            for option in options { try label(option) }
        }
        if [.table, .grid, .outline, .chart].contains(node.type), node.source != nil { try require(dataSources[node.source ?? ""] != nil) }
        if node.type == .table, let columns = config.columns {
            try require(!columns.isEmpty && columns.count <= 32 && Set(columns.map(\.key)).count == columns.count)
            let source = dataSources[node.source ?? ""]
            for column in columns {
                try require(["id", "title", "content"].contains(column.key) || source?.columns?[column.key] != nil)
                try label(column.labelKey)
                try require((60...800).contains(column.width ?? 160))
                try require(column.format == nil || ["text", "number", "percent", "date", "currency"].contains(column.format!))
                try require(column.editable != true || (source?.kind == .state || source?.kind == .records) && column.key != "id")
            }
        }
        if node.type == .chart, let columns = config.columns {
            try require(columns.count <= 32 && Set(columns.map(\.key)).count == columns.count)
            for column in columns {
                try require(dataSources[node.source ?? ""]?.columns?[column.key] != nil && column.editable != true)
                try label(column.labelKey)
            }
        }
        if [.outline, .chart].contains(node.type) { try require(dataSources[node.source ?? ""]?.columns != nil) }
        if node.type == .outline { try require(dataSources[node.source ?? ""]?.columns?[config.parentKey ?? "parent"] == .string) }
        if node.type == .chart {
            let columns = dataSources[node.source ?? ""]?.columns ?? [:]
            try require(columns[config.yKey ?? ""] == .number)
            try require(columns[config.xKey ?? ""] == .string || columns[config.xKey ?? ""] == .number)
            if let series = config.seriesKey { try require(columns[series] == .string) }
        }
        if node.type == .tabs {
            try require(controlValue(node)?.valueType == .string && !(node.children ?? []).isEmpty)
            for child in node.children ?? [] { try require(child.textKey != nil) }
            try require(node.children?.contains(where: { $0.id == controlValue(node)?.string }) == true)
        }
        if [.disclosureGroup, .sheet, .popover, .alert].contains(node.type) {
            try require(controlValue(node)?.valueType == .bool && node.textKey != nil)
        }
        if [.image, .pdf, .media, .webPreview].contains(node.type) {
            try require(node.binding != nil)
            try require(try bindingType(node.binding!, path) == .string)
        }
        if [.progress, .gauge].contains(node.type) {
            try require(node.binding != nil && (try bindingType(node.binding!, path)) == .number)
        }
        if node.type == .label { try require(node.textKey != nil && config.icon != nil) }
    }

    static func validColor(_ value: String) -> Bool {
        [7, 9].contains(value.count) && value.first == "#" && value.dropFirst().unicodeScalars.allSatisfy { (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value) }
    }

    public var allNodes: [Node] {
        func flatten(_ node: Node) -> [Node] {
            [node] + (node.children ?? []).flatMap(flatten) + (node.contextMenu ?? []).flatMap(flatten)
        }
        return flatten(views)
    }

    func validateControlReferences() throws {
        for node in allNodes {
            if let form = node.configuration?.form, !allNodes.contains(where: { $0.id == form && $0.type == .form }) {
                throw NativeAppError(.invalidDefinition, path: "views." + node.id + ".configuration.form")
            }
            if node.type == .alert, !(node.children ?? []).allSatisfy({ $0.type == .button }) {
                throw NativeAppError(.invalidDefinition, path: "views." + node.id + ".children")
            }
            if [.menu, .toolbar].contains(node.type),
               !(node.children ?? []).allSatisfy({ [.button, .menu, .divider].contains($0.type) }) {
                throw NativeAppError(.invalidDefinition, path: "views." + node.id + ".children")
            }
            if node.type == .grid, node.source == nil, (node.children ?? []).isEmpty {
                throw NativeAppError(.invalidDefinition, path: "views." + node.id)
            }
        }
    }
}

extension NativeAppDefinition {
    func validateControlState(_ values: [String: NativeAppValue]) throws {
        guard manifest.dslVersion >= 6 else { return }
        var merged = state.mapValues(\.initial)
        merged.merge(values) { _, value in value }
        for source in dataSources.values where source.kind == .state {
            _ = try NativeAppStructuredData.table(stateSourceValue(source, values: merged) ?? .array([]), columns: source.columns ?? [:])
        }
        for node in allNodes where node.type == .outline {
            if let source = dataSources[node.source ?? ""], source.kind == .state {
                let table = try NativeAppStructuredData.table(stateSourceValue(source, values: merged) ?? .array([]), columns: source.columns ?? [:])
                try NativeAppStructuredData.validateTree(table, parentKey: node.configuration?.parentKey ?? "parent")
            }
        }
        try validateAdvancedState(merged)
        for node in allNodes {
            let config = node.configuration ?? .init()
            if let key = config.selectionKey {
                guard let values = merged[key]?.array, values.allSatisfy({ $0.valueType == .string }),
                      Set(values.map(\.string)).count == values.count else { throw NativeAppError(.incompatibleState, path: key) }
            }
            if node.statePath != nil {
                guard let value = controlValue(node, values: merged), value.valueType == controlValue(node)?.valueType else { throw NativeAppError(.incompatibleState, path: node.id) }
            }
            guard let key = node.stateKey, let value = controlValue(node, values: merged) else { continue }
            switch node.type {
            case .numberField, .slider, .stepper, .datePicker:
                let minimum = node.type == .datePicker ? Date.distantPast.timeIntervalSince1970 : -Double.greatestFiniteMagnitude
                let maximum = node.type == .datePicker ? Date.distantFuture.timeIntervalSince1970 : Double.greatestFiniteMagnitude
                guard let number = value.number, number >= (config.minimum ?? minimum),
                      number <= (config.maximum ?? maximum) else { throw NativeAppError(.incompatibleState, path: key) }
            case .colorPicker:
                guard Self.validColor(value.string) else { throw NativeAppError(.incompatibleState, path: key) }
            case .multiPicker, .filesPicker:
                guard let array = value.array, array.allSatisfy({ $0.valueType == .string }),
                      Set(array.map(\.string)).count == array.count else { throw NativeAppError(.incompatibleState, path: key) }
                if node.type == .multiPicker, let options = node.options {
                    guard Set(array.map(\.string)).isSubset(of: Set(options)) else { throw NativeAppError(.incompatibleState, path: key) }
                }
            case .tabs:
                guard node.children?.contains(where: { $0.id == value.string }) == true else { throw NativeAppError(.incompatibleState, path: key) }
            default: break
            }
        }
    }
}
