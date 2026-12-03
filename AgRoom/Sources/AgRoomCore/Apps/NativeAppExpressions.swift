import Foundation

public struct NativeAppExpression: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case add, subtract, multiply, divide, remainder, round, clamp, minimum, maximum
        case concatenate, lowercase, uppercase, trim, length, join, sum, number, string
        case equals, notEquals, greater, less, contains, all, any, not, coalesce, choose, array, object
    }
    public var operation: Operation
    public var arguments: [NativeAppDefinition.Binding]
    public var fields: [String: NativeAppDefinition.Binding]?
    public init(operation: Operation, arguments: [NativeAppDefinition.Binding] = [], fields: [String: NativeAppDefinition.Binding]? = nil) {
        self.operation = operation; self.arguments = arguments; self.fields = fields
    }

    func resultType(_ type: (NativeAppDefinition.Binding) throws -> NativeAppValue.ValueType) throws -> NativeAppValue.ValueType {
        let types = try arguments.map(type)
        func require(_ value: Bool) throws { if !value { throw NativeAppError(.invalidDefinition, path: "expression") } }
        try require(arguments.count <= 16 && (fields?.count ?? 0) <= 32 && (operation == .object || fields == nil))
        switch operation {
        case .add, .multiply, .minimum, .maximum:
            try require(!types.isEmpty && types.allSatisfy { $0 == .number }); return .number
        case .subtract, .divide, .remainder, .round:
            try require(types == [.number, .number]); return .number
        case .clamp: try require(types == [.number, .number, .number]); return .number
        case .concatenate: try require(!types.isEmpty && types.allSatisfy { $0 == .string }); return .string
        case .lowercase, .uppercase, .trim: try require(types == [.string]); return .string
        case .length: try require(types.count == 1 && [.string, .array, .object].contains(types[0])); return .number
        case .join: try require(types == [.array, .string]); return .string
        case .sum: try require(types == [.array]); return .number
        case .number: try require(types.count == 1 && [.number, .string, .bool].contains(types[0])); return .number
        case .string: try require(types.count == 1); return .string
        case .equals, .notEquals: try require(types.count == 2 && types[0] == types[1]); return .bool
        case .greater, .less: try require(types == [.number, .number]); return .bool
        case .contains: try require(types.count == 2 && (types[0] == .array || types == [.string, .string])); return .bool
        case .all, .any: try require(!types.isEmpty && types.allSatisfy { $0 == .bool }); return .bool
        case .not: try require(types == [.bool]); return .bool
        case .coalesce:
            try require(types.count == 2 && (types[0] == .null || types[0] == types[1])); return types[1]
        case .choose:
            try require(types.count == 3 && types[0] == .bool && types[1] == types[2]); return types[1]
        case .array: return .array
        case .object:
            try require(types.isEmpty && fields != nil && fields!.keys.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 })
            for binding in (fields ?? [:]).values { _ = try type(binding) }; return .object
        }
    }

    public func evaluate(resolve: (NativeAppDefinition.Binding) throws -> NativeAppValue) throws -> NativeAppValue {
        // Branches and coalescing are lazy; an unused invalid selection is never read.
        if operation == .choose, arguments.count == 3 {
            guard case .bool(let condition) = try resolve(arguments[0]) else { throw NativeAppError(.invalidDefinition) }
            return try resolve(arguments[condition ? 1 : 2])
        }
        if operation == .coalesce, arguments.count == 2 {
            let first = try resolve(arguments[0]); return try first == .null ? resolve(arguments[1]) : first
        }
        if operation == .all || operation == .any {
            for argument in arguments {
                guard case .bool(let flag) = try resolve(argument) else { throw NativeAppError(.invalidDefinition) }
                if operation == .all && !flag { return .bool(false) }
                if operation == .any && flag { return .bool(true) }
            }
            return .bool(operation == .all)
        }
        let values = try arguments.map(resolve)
        var typeIndex = 0
        var fieldValues: [String: NativeAppValue] = [:]
        _ = try resultType { binding in
            if typeIndex < values.count { defer { typeIndex += 1 }; return values[typeIndex].valueType }
            let value = try resolve(binding)
            // Object fields are evaluated once as well.
            if let key = fields?.first(where: { $0.value == binding })?.key { fieldValues[key] = value }
            return value.valueType
        }
        let numbers = values.compactMap(\.number)
        let result: NativeAppValue
        switch operation {
        case .add: result = .number(numbers.reduce(0, +))
        case .subtract: result = .number(numbers[0] - numbers[1])
        case .multiply: result = .number(numbers.reduce(1, *))
        case .divide:
            guard numbers[1] != 0 else { throw NativeAppError(.invalidDefinition) }; result = .number(numbers[0] / numbers[1])
        case .remainder:
            guard numbers[1] != 0 else { throw NativeAppError(.invalidDefinition) }; result = .number(numbers[0].truncatingRemainder(dividingBy: numbers[1]))
        case .round:
            guard numbers[1].rounded() == numbers[1], (0...8).contains(numbers[1]) else { throw NativeAppError(.invalidDefinition) }
            let factor = pow(10, numbers[1]); result = .number((numbers[0] * factor).rounded() / factor)
        case .clamp:
            guard numbers[1] <= numbers[2] else { throw NativeAppError(.invalidDefinition) }; result = .number(min(numbers[2], max(numbers[1], numbers[0])))
        case .minimum: result = .number(numbers.min()!)
        case .maximum: result = .number(numbers.max()!)
        case .concatenate: result = .string(values.map(\.string).joined())
        case .lowercase: result = .string(values[0].string.lowercased())
        case .uppercase: result = .string(values[0].string.uppercased())
        case .trim: result = .string(values[0].string.trimmingCharacters(in: .whitespacesAndNewlines))
        case .length: result = .number(Double(values[0].array?.count ?? values[0].object?.count ?? values[0].string.count))
        case .join:
            guard let array = values[0].array, array.allSatisfy({ $0.valueType == .string }) else { throw NativeAppError(.invalidDefinition) }
            result = .string(array.map(\.string).joined(separator: values[1].string))
        case .sum:
            guard let array = values[0].array, array.allSatisfy({ $0.valueType == .number }) else { throw NativeAppError(.invalidDefinition) }
            result = .number(array.compactMap(\.number).reduce(0, +))
        case .number:
            if case .bool(let flag) = values[0] { result = .number(flag ? 1 : 0) }
            else if let number = values[0].number ?? Double(values[0].string.trimmingCharacters(in: .whitespacesAndNewlines)) { result = .number(number) }
            else { throw NativeAppError(.invalidDefinition) }
        case .string: result = .string(values[0].string)
        case .equals: result = .bool(values[0] == values[1])
        case .notEquals: result = .bool(values[0] != values[1])
        case .greater: result = .bool(numbers[0] > numbers[1])
        case .less: result = .bool(numbers[0] < numbers[1])
        case .contains: result = .bool(values[0].array?.contains(values[1]) ?? values[0].string.contains(values[1].string))
        case .not: result = .bool(values[0] == .bool(false))
        case .array: result = .array(values)
        case .object:
            result = .object(try (fields ?? [:]).mapValues { binding in
                if let key = fields?.first(where: { $0.value == binding })?.key, let cached = fieldValues[key] { return cached }
                return try resolve(binding)
            })
        case .choose, .coalesce, .all, .any: throw NativeAppError(.invalidDefinition)
        }
        guard result.isBounded else { throw NativeAppError(.tooLarge) }
        return result
    }
}

enum NativeAppBindingSyntax {
    static func check(_ value: Any, path: String, depth: Int = 0) throws {
        if depth == 0 {
            var pending: [Any] = [value], count = 0
            while let item = pending.popLast() {
                count += 1; guard count <= 64 else { throw NativeAppError(.tooLarge, path: path) }
                if let object = item as? [String: Any], let expression = object["expression"] as? [String: Any] {
                    pending += expression["arguments"] as? [Any] ?? []
                    pending += Array((expression["fields"] as? [String: Any] ?? [:]).values)
                }
            }
        }
        guard depth <= 8, let object = value as? [String: Any], Set(object.keys).isSubset(of: ["literal", "state", "selection", "board", "row", "runtime", "path", "fallback", "expression", "typedRow", "event"]) else { throw NativeAppError(.invalidDefinition, path: path) }
        if let row = object["typedRow"] {
            guard let row = row as? [String: Any], Set(row.keys) == ["source", "field"] else { throw NativeAppError(.invalidDefinition, path: path) }
        }
        if let expression = object["expression"] {
            guard let expression = expression as? [String: Any], Set(expression.keys).isSubset(of: ["operation", "arguments", "fields"]),
                  let arguments = expression["arguments"] as? [Any], arguments.count <= 16 else { throw NativeAppError(.invalidDefinition, path: path) }
            for argument in arguments { try check(argument, path: path + ".expression", depth: depth + 1) }
            if let fields = expression["fields"] {
                guard let fields = fields as? [String: Any], fields.count <= 32 else { throw NativeAppError(.invalidDefinition, path: path) }
                for field in fields.values { try check(field, path: path + ".expression.fields", depth: depth + 1) }
            }
        }
    }
}

extension NativeAppValue {
    public static func validPath(_ path: [String]) -> Bool {
        path.count <= 8 && path.allSatisfy { !$0.isEmpty && $0.utf8.count <= 128 }
    }
    public func at(_ path: [String]) -> NativeAppValue? {
        guard Self.validPath(path) else { return nil }
        var current = self
        for key in path {
            if let object = current.object, let next = object[key] { current = next }
            else if let array = current.array, let index = Int(key), String(index) == key, array.indices.contains(index) { current = array[index] }
            else { return nil }
        }
        return current
    }
    public func setting(_ path: [String], to replacement: NativeAppValue?) throws -> NativeAppValue {
        guard Self.validPath(path) else { throw NativeAppError(.invalidDefinition) }
        guard let first = path.first else {
            guard let replacement else { throw NativeAppError(.invalidDefinition) }; return replacement
        }
        let tail = Array(path.dropFirst())
        if var object = object {
            if tail.isEmpty { object[first] = replacement }
            else {
                guard let current = object[first] else { throw NativeAppError(.missing) }
                object[first] = try current.setting(tail, to: replacement)
            }
            let result = NativeAppValue.object(object)
            guard result.isBounded else { throw NativeAppError(.tooLarge) }; return result
        }
        if var array = array, let index = Int(first), String(index) == first, array.indices.contains(index) {
            if let replacement { array[index] = try array[index].setting(tail, to: replacement) }
            else if tail.isEmpty { array.remove(at: index) }
            else { array[index] = try array[index].setting(tail, to: nil) }
            let result = NativeAppValue.array(array)
            guard result.isBounded else { throw NativeAppError(.tooLarge) }; return result
        }
        throw NativeAppError(.invalidDefinition)
    }
}

extension NativeAppDefinition.Binding {
    public var leaves: [Self] {
        guard let expression else { return [self] }
        return expression.arguments.flatMap(\.leaves) + (expression.fields ?? [:]).values.flatMap(\.leaves)
    }
}

extension NativeAppDefinition {
    public func type(of binding: Binding, path: String = "binding", depth: Int = 0) throws -> NativeAppValue.ValueType {
        func require(_ condition: Bool) throws { if !condition { throw NativeAppError(.invalidDefinition, path: path) } }
        try require(depth <= 8)
        if depth == 0 {
            var pending = [binding], count = 0
            while let item = pending.popLast() {
                count += 1; try require(count <= 64)
                if let expression = item.expression { pending += expression.arguments; pending += Array((expression.fields ?? [:]).values) }
            }
        }
        let selectors = [binding.literal != nil, binding.state != nil, binding.selection != nil, binding.board != nil,
                         binding.row != nil, binding.runtime != nil, binding.expression != nil, binding.typedRow != nil, binding.event != nil]
        try require(selectors.filter { $0 }.count == 1)
        try require(manifest.dslVersion >= 7 || (binding.path == nil && binding.fallback == nil && binding.expression == nil && binding.typedRow == nil && binding.event == nil))
        var initial: NativeAppValue?
        let base: NativeAppValue.ValueType
        if let expression = binding.expression {
            base = try expression.resultType { try type(of: $0, path: path, depth: depth + 1) }
        } else if let runtime = binding.runtime {
            try require(manifest.dslVersion >= 6 && ["busy", "progress", "canUndo", "canRedo"].contains(runtime))
            try require(manifest.dslVersion >= 7 || !["canUndo", "canRedo"].contains(runtime))
            base = runtime == "progress" ? .number : .bool
        } else if let row = binding.row {
            try require(manifest.dslVersion >= 6 && Self.validID(row)); base = .string
        } else if let row = binding.typedRow {
            let source = dataSources[row.source]
            try require(source != nil && (["id", "title", "content"].contains(row.field) || source?.columns?[row.field] != nil))
            base = source?.columns?[row.field] ?? .string
        } else if let event = binding.event {
            let types: [String: NativeAppValue.ValueType] = ["node": .string, "input": .object, "row": .object, "selection": .array, "point": .object, "text": .string, "number": .number, "checked": .bool]
            guard let type = types[event] else { throw NativeAppError(.invalidDefinition, path: path) }; base = type
        } else if let literal = binding.literal {
            try require(literal.isBounded && (manifest.dslVersion >= 6 || literal.valueType.isScalar)); initial = literal; base = literal.valueType
        } else if let key = binding.state {
            guard let field = state[key] else { throw NativeAppError(.invalidDefinition, path: path) }; initial = field.initial; base = field.initial.valueType
        } else if let reference = binding.board {
            let parts = reference.split(separator: ".").map(String.init)
            try require(manifest.dslVersion >= 4 && parts.count == 2 && boards?[parts[0]] != nil && ["moves", "won", "canUndo", "canRedo"].contains(parts[1]))
            base = parts[1] == "moves" ? .number : .bool
        } else {
            let parts = (binding.selection ?? "").split(separator: ".").map(String.init)
            try require(parts.count == 2)
            let source = parts[0], field = parts[1]
            let columns = actions.values.filter { $0.type == .callCapability && $0.source == source }.flatMap { action in
                capabilities?[action.capability ?? ""].flatMap(NativeAppCapabilityCatalog.descriptor)?.tableColumns ?? []
            }
            try require(dataSources[source] != nil && (["id", "title", "content"].contains(field) || (manifest.dslVersion >= 3 && columns.contains(field)) || (manifest.dslVersion >= 6 && dataSources[source]?.columns?[field] != nil)))
            base = dataSources[source]?.columns?[field] ?? .string
        }
        var result = base
        if let pathParts = binding.path {
            try require(!pathParts.isEmpty && NativeAppValue.validPath(pathParts) && [.array, .object].contains(base))
            if let value = initial?.at(pathParts) { result = value.valueType }
            else if let fallback = binding.fallback { result = fallback.valueType }
            else { throw NativeAppError(.invalidDefinition, path: path + ".path") }
        }
        if let fallback = binding.fallback { try require(fallback.isBounded && (result == .null || fallback.valueType == result)); result = fallback.valueType }
        return result
    }

    public func controlValue(_ node: Node, values: [String: NativeAppValue]? = nil) -> NativeAppValue? {
        guard let key = node.stateKey, let value = values?[key] ?? state[key]?.initial else { return nil }
        return value.at(node.statePath ?? [])
    }
    public func stateSourceValue(_ source: DataSource, values: [String: NativeAppValue]? = nil) -> NativeAppValue? {
        guard let key = source.stateKey, let value = values?[key] ?? state[key]?.initial else { return nil }
        return value.at(source.statePath ?? [])
    }
}
