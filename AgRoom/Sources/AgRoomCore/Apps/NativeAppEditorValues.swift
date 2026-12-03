import Foundation

extension NativeAppValue {
    public static func encoding<T: Encodable>(_ value: T) throws -> NativeAppValue {
        let result = try JSONDecoder().decode(NativeAppValue.self, from: JSONEncoder().encode(value))
        guard result.isBounded else { throw NativeAppError(.tooLarge) }; return result
    }
    func decoding<T: Decodable>(_ type: T.Type) throws -> T {
        guard isBounded else { throw NativeAppError(.tooLarge) }
        do { return try JSONDecoder().decode(type, from: JSONEncoder().encode(self)) }
        catch { throw NativeAppError(.invalidDefinition) }
    }
    func requireKeys(_ keys: Set<String>) throws -> [String: NativeAppValue] {
        guard let object, Set(object.keys).isSubset(of: keys) else { throw NativeAppError(.invalidDefinition) }
        return object
    }
}

public struct NativeAppFontDescriptor: Codable, Equatable, Sendable {
    public var name: String
    public var size: Double
    public var weight: Double?
    public var bold: Bool?, italic: Bool?, underline: Bool?, strikethrough: Bool?
    public var color: String?, alignment: String?, lineSpacing: Double?
    public var variations: [String: Double]?
    public init(name: String = "", size: Double = 14) { self.name = name; self.size = size }
    public static func parse(_ value: NativeAppValue) throws -> Self {
        _ = try value.requireKeys(["name", "size", "weight", "bold", "italic", "underline", "strikethrough", "color", "alignment", "lineSpacing", "variations"])
        let font = try value.decoding(Self.self)
        try font.validate(); return font
    }
    public func validate() throws {
        guard name.utf8.count <= 128, size.isFinite, (4...288).contains(size),
              (weight ?? 0).isFinite, (-1...1).contains(weight ?? 0),
              (lineSpacing ?? 0).isFinite, (0...96).contains(lineSpacing ?? 0),
              color == nil || NativeAppDefinition.validColor(color!),
              alignment == nil || ["leading", "center", "trailing", "justified"].contains(alignment!),
              (variations?.count ?? 0) <= 16, (variations ?? [:]).allSatisfy({ key, value in
                  key.utf8.count == 4 && key.utf8.allSatisfy { (32...126).contains($0) } && value.isFinite && (-32768...32768).contains(value)
              }) else { throw NativeAppError(.invalidDefinition, path: "font") }
    }
}

public struct NativeAppRichTextDocument: Codable, Equatable, Sendable {
    public struct Run: Codable, Equatable, Sendable {
        public var location: Int
        public var length: Int
        public var font: NativeAppFontDescriptor?
        public var foreground: String?, background: String?
        public var underline: Bool?, strikethrough: Bool?
        public init(location: Int, length: Int) { self.location = location; self.length = length }
    }
    public var text: String
    public var runs: [Run]
    public init(text: String = "", runs: [Run] = []) { self.text = text; self.runs = runs }
    public static func parse(_ value: NativeAppValue) throws -> Self {
        let root = try value.requireKeys(["text", "runs"])
        for run in root["runs"]?.array ?? [] {
            let object = try run.requireKeys(["location", "length", "font", "foreground", "background", "underline", "strikethrough"])
            if let font = object["font"] { _ = try NativeAppFontDescriptor.parse(font) }
        }
        let document = try value.decoding(Self.self)
        try document.validate(); return document
    }
    public func validate() throws {
        guard text.utf8.count <= 24 * 1024, runs.count <= 128 else { throw NativeAppError(.tooLarge) }
        let string = text as NSString
        let boundaries = Set(text.indices.map { $0.utf16Offset(in: text) } + [string.length])
        var end = 0
        for run in runs {
            guard run.location >= end, run.length > 0, run.location <= string.length,
                  run.length <= string.length - run.location,
                  boundaries.contains(run.location), boundaries.contains(run.location + run.length),
                  Range(NSRange(location: run.location, length: run.length), in: text) != nil,
                  run.foreground == nil || NativeAppDefinition.validColor(run.foreground!),
                  run.background == nil || NativeAppDefinition.validColor(run.background!) else { throw NativeAppError(.invalidDefinition, path: "richText.runs") }
            try run.font?.validate()
            end = run.location + run.length
        }
    }
}

public struct NativeAppCanvasScene: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }
    public struct Item: Codable, Equatable, Sendable, Identifiable {
        public enum Kind: String, Codable, Sendable { case rectangle, ellipse, line, polyline, text, image }
        public var id: String
        public var type: Kind
        public var x: Double, y: Double, width: Double, height: Double
        public var fill: String?, stroke: String?, lineWidth: Double?, cornerRadius: Double?, rotation: Double?
        public var text: String?, font: NativeAppFontDescriptor?, file: String?, points: [Point]?
        public init(id: String, type: Kind, x: Double, y: Double, width: Double, height: Double) {
            self.id = id; self.type = type; self.x = x; self.y = y; self.width = width; self.height = height
        }
    }
    public var width: Double
    public var height: Double
    public var background: String?
    public var items: [Item]
    public init(width: Double = 800, height: Double = 500, items: [Item] = []) { self.width = width; self.height = height; self.items = items }
    public static func parse(_ value: NativeAppValue) throws -> Self {
        let root = try value.requireKeys(["width", "height", "background", "items"])
        for item in root["items"]?.array ?? [] {
            let item = try item.requireKeys(["id", "type", "x", "y", "width", "height", "fill", "stroke", "lineWidth", "cornerRadius", "rotation", "text", "font", "file", "points"])
            if let font = item["font"] { _ = try NativeAppFontDescriptor.parse(font) }
            for point in item["points"]?.array ?? [] { _ = try point.requireKeys(["x", "y"]) }
        }
        let scene = try value.decoding(Self.self)
        try scene.validate(); return scene
    }
    public func validate() throws {
        guard width.isFinite, height.isFinite, (1...4096).contains(width), (1...4096).contains(height),
              items.count <= 128, Set(items.map(\.id)).count == items.count,
              background == nil || NativeAppDefinition.validColor(background!) else { throw NativeAppError(.invalidDefinition, path: "canvas") }
        for item in items {
            guard NativeAppDefinition.validID(item.id), [item.x, item.y, item.width, item.height, item.lineWidth ?? 1, item.cornerRadius ?? 0, item.rotation ?? 0].allSatisfy(\.isFinite),
                  item.x >= 0, item.y >= 0, item.width >= 0, item.height >= 0,
                  item.x + item.width <= width, item.y + item.height <= height,
                  (0...64).contains(item.lineWidth ?? 1), (0...256).contains(item.cornerRadius ?? 0), (-360...360).contains(item.rotation ?? 0),
                  item.fill == nil || NativeAppDefinition.validColor(item.fill!), item.stroke == nil || NativeAppDefinition.validColor(item.stroke!),
                  item.text == nil || (item.type == .text && item.text!.utf8.count <= 4096),
                  item.font == nil || item.type == .text, item.file == nil || item.type == .image,
                  item.points == nil || item.type == .polyline else { throw NativeAppError(.invalidDefinition, path: "canvas.items") }
            if item.type == .text { guard item.text != nil else { throw NativeAppError(.invalidDefinition) } }
            if item.type == .image {
                guard let file = item.file, UUID(uuidString: file) != nil || (file.hasPrefix("artifact:") && NativeAppDisk.validFileName(String(file.dropFirst(9)))) else { throw NativeAppError(.invalidDefinition) }
            }
            try item.font?.validate()
            if item.type == .polyline {
                guard let points = item.points, (2...128).contains(points.count), points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && (0...width).contains($0.x) && (0...height).contains($0.y) }) else { throw NativeAppError(.invalidDefinition) }
            }
        }
    }
}
