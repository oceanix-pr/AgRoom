import CoreFoundation
import Foundation

public enum SkillContractError: Error, LocalizedError, Equatable, Sendable {
    case invalidSchema(String)
    case invalidInput(String)

    public var field: String {
        switch self { case .invalidSchema(let field), .invalidInput(let field): return field }
    }
    public var errorDescription: String? {
        switch self {
        case .invalidSchema(let field): return "Invalid or unsupported skill contract at \(field)."
        case .invalidInput(let field): return "Skill input does not satisfy the contract at \(field). Nothing was executed."
        }
    }
}

/// A deliberately bounded, explicit subset of JSON Schema. Unsupported assertions are errors.
/// Error paths identify fields; they never contain the supplied values.
public enum SkillJSONContract {
    private static let types: Set<String> = ["object", "array", "string", "integer", "number", "boolean", "null"]
    private static let keywords: Set<String> = ["type", "properties", "required", "additionalProperties", "items",
        "minimum", "maximum", "minLength", "maxLength", "minItems", "maxItems", "enum", "description", "title"]

    static func apply(_ object: [String: Any], to skill: inout Skill) throws {
        if let raw = object["input_schema"] ?? object["inputSchema"] {
            let json = try (raw as? String) ?? encode(raw)
            try validateDefinition(json, input: true)
            skill.inputSchema = json
        }
        if let raw = object["output_schemas"] ?? object["outputSchemas"] {
            let value = try (raw as? String).map { try JSONSerialization.jsonObject(with: Data($0.utf8)) } ?? raw
            guard let map = value as? [String: Any], map.count <= 128 else { throw SkillContractError.invalidSchema("output_schemas") }
            var schemas: [String: String] = [:]
            for (path, rawSchema) in map {
                guard validOutputPath(path) else { throw SkillContractError.invalidSchema("output_schemas." + path) }
                let json = try (rawSchema as? String) ?? encode(rawSchema)
                try validateDefinition(json)
                schemas[path] = json
            }
            skill.outputSchemas = schemas
        }
        for (key, assign) in [("outputs", 0), ("output_required_fields", 1)] where object[key] != nil {
            guard let values = object[key] as? [String] else { throw SkillContractError.invalidSchema(key) }
            if assign == 0 { skill.outputs = values } else { skill.outputRequiredFields = values }
        }
    }

    static func validOutputPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.utf8.count <= 1_024 && path.hasPrefix("scratch/") && path.hasSuffix(".json")
            && !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            && !path.contains("\\") && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    public static func encode(_ object: Any) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw SkillContractError.invalidSchema("$") }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        guard data.count <= 64 * 1024 else { throw SkillContractError.invalidSchema("$") }
        return String(decoding: data, as: UTF8.self)
    }

    public static func validateDefinition(_ json: String, input: Bool = false) throws {
        let schema = try parsed(json)
        var remaining = 1_024
        try checkSchema(schema, path: "$", depth: 0, remaining: &remaining)
        if input, schema["type"] as? String != "object" { throw SkillContractError.invalidSchema("$.type") }
    }

    public static func validate(_ value: Any, schema json: String) throws {
        try validateDefinition(json)
        var remaining = 25_000
        try checkValue(value, schema: parsed(json), path: "$", remaining: &remaining)
    }

    private static func parsed(_ json: String) throws -> [String: Any] {
        guard json.utf8.count <= 64 * 1024,
              let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)),
              let schema = value as? [String: Any] else { throw SkillContractError.invalidSchema("$") }
        return schema
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    private static func isBoolean(_ value: Any) -> Bool {
        (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    }

    private static func checkSchema(_ schema: [String: Any], path: String, depth: Int, remaining: inout Int) throws {
        remaining -= 1
        guard remaining >= 0, depth <= 12, let type = schema["type"] as? String, types.contains(type),
              Set(schema.keys).isSubset(of: keywords) else { throw SkillContractError.invalidSchema(path) }
        for key in ["title", "description"] where schema[key] != nil {
            guard schema[key] is String else { throw SkillContractError.invalidSchema(path + "." + key) }
        }
        if let value = schema["enum"] {
            guard let values = value as? [Any], !values.isEmpty, values.count <= 128,
                  values.allSatisfy({ $0 is String || $0 is NSNumber || $0 is NSNull }) else { throw SkillContractError.invalidSchema(path + ".enum") }
        }
        for pair in [("minimum", "maximum"), ("minLength", "maxLength"), ("minItems", "maxItems")] {
            for key in [pair.0, pair.1] where schema[key] != nil {
                guard let value = number(schema[key]),
                      key == "minimum" || key == "maximum" || (value >= 0 && value.rounded() == value),
                      (["minimum", "maximum"].contains(key) ? ["number", "integer"].contains(type)
                        : ["minLength", "maxLength"].contains(key) ? type == "string" : type == "array") else {
                    throw SkillContractError.invalidSchema(path + "." + key)
                }
            }
            if let lower = number(schema[pair.0]), let upper = number(schema[pair.1]), lower > upper {
                throw SkillContractError.invalidSchema(path + "." + pair.0)
            }
        }
        if let properties = schema["properties"] {
            guard type == "object", let properties = properties as? [String: Any], properties.count <= 128 else { throw SkillContractError.invalidSchema(path + ".properties") }
            for key in properties.keys.sorted() {
                guard let child = properties[key] as? [String: Any] else { throw SkillContractError.invalidSchema(path + ".properties." + key) }
                try checkSchema(child, path: path + ".properties." + key, depth: depth + 1, remaining: &remaining)
            }
        }
        if let required = schema["required"] {
            guard type == "object", let required = required as? [String], Set(required).count == required.count,
                  required.allSatisfy({ (schema["properties"] as? [String: Any])?[$0] != nil }) else { throw SkillContractError.invalidSchema(path + ".required") }
        }
        if let additional = schema["additionalProperties"] {
            guard type == "object", isBoolean(additional) else { throw SkillContractError.invalidSchema(path + ".additionalProperties") }
        }
        if let items = schema["items"] {
            guard type == "array", let child = items as? [String: Any] else { throw SkillContractError.invalidSchema(path + ".items") }
            try checkSchema(child, path: path + ".items", depth: depth + 1, remaining: &remaining)
        }
    }

    private static func checkValue(_ value: Any, schema: [String: Any], path: String, remaining: inout Int) throws {
        remaining -= 1
        guard remaining >= 0 else { throw SkillContractError.invalidInput(path) }
        let type = schema["type"] as? String ?? ""
        let matches: Bool
        switch type {
        case "object": matches = value is [String: Any]
        case "array": matches = value is [Any]
        case "string": matches = value is String
        case "boolean": matches = isBoolean(value)
        case "null": matches = value is NSNull
        case "number": matches = number(value) != nil
        case "integer": matches = number(value).map { $0.rounded() == $0 } ?? false
        default: matches = false
        }
        guard matches else { throw SkillContractError.invalidInput(path) }
        if let options = schema["enum"] as? [Any] {
            let encoded = try JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
            guard options.contains(where: { (try? JSONSerialization.data(withJSONObject: [$0], options: [.sortedKeys])) == encoded }) else {
                throw SkillContractError.invalidInput(path)
            }
        }
        if let value = number(value) {
            if let min = number(schema["minimum"]), value < min { throw SkillContractError.invalidInput(path) }
            if let max = number(schema["maximum"]), value > max { throw SkillContractError.invalidInput(path) }
        }
        if let string = value as? String, type == "string" {
            try checkCount(string.unicodeScalars.count, min: number(schema["minLength"]), max: number(schema["maxLength"]), path: path)
        }
        if let array = value as? [Any], type == "array" {
            try checkCount(array.count, min: number(schema["minItems"]), max: number(schema["maxItems"]), path: path)
            if let items = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() { try checkValue(item, schema: items, path: path + "[\(index)]", remaining: &remaining) }
            }
        }
        if let object = value as? [String: Any], type == "object" {
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for key in schema["required"] as? [String] ?? [] where object[key] == nil { throw SkillContractError.invalidInput(path + "." + key) }
            if schema["additionalProperties"] as? Bool == false, let extra = Set(object.keys).subtracting(properties.keys).sorted().first {
                throw SkillContractError.invalidInput(path + "." + extra)
            }
            for key in properties.keys.sorted() {
                if let child = properties[key] as? [String: Any], let item = object[key] {
                    try checkValue(item, schema: child, path: path + "." + key, remaining: &remaining)
                }
            }
        }
    }

    private static func checkCount(_ count: Int, min: Double?, max: Double?, path: String) throws {
        if let min, Double(count) < min { throw SkillContractError.invalidInput(path) }
        if let max, Double(count) > max { throw SkillContractError.invalidInput(path) }
    }
}
