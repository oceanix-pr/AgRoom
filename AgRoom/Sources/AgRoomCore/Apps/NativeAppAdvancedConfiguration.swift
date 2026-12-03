import Foundation

/// Versioned, finite native UI options. No platform view or executable callback enters Core.
public struct NativeAppAdvancedConfiguration: Codable, Equatable, Sendable {
    public struct Layout: Codable, Equatable, Sendable {
        public var width: Double?, minWidth: Double?, maxWidth: Double?, minHeight: Double?, maxHeight: Double?
        public var padding: Double?, spacing: Double?, alignment: String?
        public var foreground: String?, background: String?, borderColor: String?, borderWidth: Double?, cornerRadius: Double?, opacity: Double?
        public var fontKey: String?, fontSize: Double?, fontWeight: String?, monospaced: Bool?, lineLimit: Int?, accessibilityLabelKey: String?
        public init() {}
    }
    public struct Editor: Codable, Equatable, Sendable {
        public var language: String?, showsLineNumbers: Bool?, readOnly: Bool?, showsPreview: Bool?, placeholderKey: String?, tabWidth: Int?, wraps: Bool?
        public init() {}
    }
    public struct Navigation: Codable, Equatable, Sendable {
        public var style: String?, sidebarWidth: Double?, visibilityKey: String?
        public init() {}
    }
    public struct Dialog: Codable, Equatable, Sendable {
        public var keys: [String]?, resultKey: String?, stepKey: String?, onCommit: String?, onCancel: String?
        public init() {}
    }
    public struct Collection: Codable, Equatable, Sendable {
        public var insertable: Bool?, deletable: Bool?, reorderable: Bool?, rowHeight: Double?, visibilityKey: String?, sortKey: String?
        public init() {}
    }
    public struct Font: Codable, Equatable, Sendable {
        public var showsPreview: Bool?, allowsVariations: Bool?, sampleKey: String?
        public init() {}
    }
    public struct Date: Codable, Equatable, Sendable {
        public var style: String?
        public init() {}
    }
    public struct Canvas: Codable, Equatable, Sendable {
        public var editable: Bool?, toolKey: String?, imageKey: String?, textKey: String?
        public init() {}
    }
    public struct Window: Codable, Equatable, Sendable {
        public var frameKey: String?, width: Double?, height: Double?, minWidth: Double?, minHeight: Double?, resizable: Bool?, inspector: Bool?
        public init() {}
    }
    public struct Validation: Codable, Equatable, Sendable {
        public var pattern: String?, equalTo: NativeAppDefinition.Binding?, allowedValues: [NativeAppValue]?, conditions: [NativeAppCondition]?, messageKey: String?
        public init() {}
    }
    public struct Number: Codable, Equatable, Sendable {
        public var style: String?, currencyCode: String?, grouping: Bool?
        public init() {}
    }
    public struct File: Codable, Equatable, Sendable {
        public var mode: String?, recursive: Bool?, limit: Int?
        public init() {}
    }
    public var layout: Layout?, editor: Editor?, navigation: Navigation?, dialog: Dialog?, collection: Collection?, font: Font?, date: Date?
    public var canvas: Canvas?, window: Window?, validation: Validation?, number: Number?, file: File?
    public init() {}

    static func checkJSON(_ value: Any, path: String) throws {
        let fields: [String: Set<String>] = [
            "layout": ["width", "minWidth", "maxWidth", "minHeight", "maxHeight", "padding", "spacing", "alignment", "foreground", "background", "borderColor", "borderWidth", "cornerRadius", "opacity", "fontKey", "fontSize", "fontWeight", "monospaced", "lineLimit", "accessibilityLabelKey"],
            "editor": ["language", "showsLineNumbers", "readOnly", "showsPreview", "placeholderKey", "tabWidth", "wraps"],
            "navigation": ["style", "sidebarWidth", "visibilityKey"], "dialog": ["keys", "resultKey", "stepKey", "onCommit", "onCancel"],
            "collection": ["insertable", "deletable", "reorderable", "rowHeight", "visibilityKey", "sortKey"],
            "font": ["showsPreview", "allowsVariations", "sampleKey"], "date": ["style"], "canvas": ["editable", "toolKey", "imageKey", "textKey"],
            "window": ["frameKey", "width", "height", "minWidth", "minHeight", "resizable", "inspector"],
            "validation": ["pattern", "equalTo", "allowedValues", "conditions", "messageKey"],
            "number": ["style", "currencyCode", "grouping"], "file": ["mode", "recursive", "limit"]
        ]
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: Set(fields.keys)) else { throw NativeAppError(.invalidDefinition, path: path) }
        for (name, value) in object {
            guard let options = value as? [String: Any], Set(options.keys).isSubset(of: fields[name] ?? []) else { throw NativeAppError(.invalidDefinition, path: path + "." + name) }
            if name == "validation" {
                if let binding = options["equalTo"] { try NativeAppBindingSyntax.check(binding, path: path + ".validation.equalTo") }
                if let list = options["conditions"] as? [Any] { for condition in list { try NativeAppCondition.checkJSON(condition, path: path + ".validation.conditions") } }
            }
        }
    }
}

public struct NativeAppStateMutation: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable { case set, remove, append, insert, updateRow, deleteRow, moveRow }
    public var operation: Operation
    public var stateKey: String
    public var path: [String]?
    public var value: NativeAppDefinition.Binding?
    public var id: NativeAppDefinition.Binding?
    public var index: NativeAppDefinition.Binding?
    public init(operation: Operation, stateKey: String, path: [String]? = nil, value: NativeAppDefinition.Binding? = nil,
                id: NativeAppDefinition.Binding? = nil, index: NativeAppDefinition.Binding? = nil) {
        self.operation = operation; self.stateKey = stateKey; self.path = path; self.value = value; self.id = id; self.index = index
    }
}

public struct NativeAppActionConfiguration: Codable, Equatable, Sendable {
    public var mutations: [NativeAppStateMutation]?
    public var condition: NativeAppCondition?
    public var then: [String]?
    public var otherwise: [String]?
    public var nodeID: String?
    public init() {}

    static func checkJSON(_ value: Any, path: String) throws {
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: ["mutations", "condition", "then", "otherwise", "nodeID"]) else { throw NativeAppError(.invalidDefinition, path: path) }
        if let condition = object["condition"] { try NativeAppCondition.checkJSON(condition, path: path + ".condition") }
        if let list = object["mutations"] {
            guard let list = list as? [[String: Any]], list.count <= 16 else { throw NativeAppError(.invalidDefinition, path: path) }
            for mutation in list {
                guard Set(mutation.keys).isSubset(of: ["operation", "stateKey", "path", "value", "id", "index"]) else { throw NativeAppError(.invalidDefinition, path: path) }
                for key in ["value", "id", "index"] { if let value = mutation[key] { try NativeAppBindingSyntax.check(value, path: path + ".mutations." + key) } }
            }
        }
    }
}
