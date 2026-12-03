import Foundation

/// Keep recursive view nodes small while preserving value semantics and their existing JSON field names.
/// New configuration and condition payloads otherwise multiply the debug-build stack cost at every view depth.
@propertyWrapper
public struct NativeAppIndirect<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    private indirect enum Storage: Equatable, Sendable { case value(Value) }
    private var storage: Storage
    public init(wrappedValue: Value) { storage = .value(wrappedValue) }
    public var wrappedValue: Value {
        get { switch storage { case .value(let value): value } }
        set { storage = .value(newValue) }
    }
    public init(from decoder: any Decoder) throws { storage = .value(try Value(from: decoder)) }
    public func encode(to encoder: any Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension KeyedDecodingContainer {
    func decode<T>(_ type: NativeAppIndirect<T?>.Type, forKey key: Key) throws -> NativeAppIndirect<T?> {
        NativeAppIndirect(wrappedValue: try decodeIfPresent(T.self, forKey: key))
    }
}
extension KeyedEncodingContainer {
    mutating func encode<T>(_ value: NativeAppIndirect<T?>, forKey key: Key) throws {
        try encodeIfPresent(value.wrappedValue, forKey: key)
    }
}
