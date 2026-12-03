import Foundation

/// Bounded JSON values. Legacy primitive encodings remain byte-compatible.
public indirect enum NativeAppValue: Codable, Equatable, Sendable {
    public enum ValueType: String, Codable, Sendable {
        case string, bool, number, array, object, null
        public var isScalar: Bool { self == .string || self == .bool || self == .number }
    }
    case string(String), bool(Bool), number(Double), array([NativeAppValue]), object([String: NativeAppValue]), null

    public var valueType: ValueType {
        switch self {
        case .string: .string
        case .bool: .bool
        case .number: .number
        case .array: .array
        case .object: .object
        case .null: .null
        }
    }
    public var string: String {
        switch self {
        case .string(let value): value
        case .bool(let value): String(value)
        case .number(let value): String(value)
        case .null: ""
        case .array, .object: (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }
    public var array: [NativeAppValue]? { if case .array(let values) = self { values } else { nil } }
    public var object: [String: NativeAppValue]? { if case .object(let values) = self { values } else { nil } }
    public var number: Double? { if case .number(let value) = self { value } else { nil } }
    public var isBounded: Bool {
        var count = 0
        func check(_ value: NativeAppValue, depth: Int) -> Bool {
            count += 1
            guard depth <= 8, count <= 2048 else { return false }
            switch value {
            case .string(let text): return text.utf8.count <= 32 * 1024
            case .bool, .null: return true
            case .number(let number): return number.isFinite
            case .array(let values): return values.count <= 256 && values.allSatisfy { check($0, depth: depth + 1) }
            case .object(let values):
                return values.count <= 64 && values.allSatisfy { $0.key.utf8.count <= 128 && check($0.value, depth: depth + 1) }
            }
        }
        guard check(self, depth: 0) else { return false }
        if valueType.isScalar || valueType == .null { return true }
        return (try? JSONEncoder().encode(self).count).map { $0 <= 32 * 1024 } ?? false
    }
    public init(from decoder: any Decoder) throws {
        guard decoder.codingPath.count <= 32 else { throw NativeAppError(.tooLarge) }
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode([NativeAppValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: NativeAppValue].self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}
