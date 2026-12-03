import Foundation
import GRDB
import ImageIO
import UniformTypeIdentifiers

/// Image bytes belong to the entry's space database. The digest is a portable,
/// entry-scoped identity; Markdown never contains a machine-specific file path.
public struct KnowledgeAsset: Identifiable, Equatable, Sendable {
    public static let maximumBytes = 10 * 1024 * 1024
    public static let maximumEntryBytes = 32 * 1024 * 1024
    public static let maximumBatchBytes = 64 * 1024 * 1024
    public let id: String
    public let name: String
    public let mimeType: String
    public let contents: Data
    public var markdown: String {
        let label = name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return "![\(label)](knowledge-asset://\(id))"
    }

    public init(contents: Data, name: String) throws {
        guard !contents.isEmpty else { throw KnowledgeImportError.corrupt }
        guard contents.count <= Self.maximumBytes else { throw KnowledgeImportError.imageLimit }
        guard let image = CGImageSourceCreateWithData(contents as CFData, nil),
              let identifier = CGImageSourceGetType(image), let type = UTType(identifier as String),
              type.conforms(to: .image), let mime = type.preferredMIMEType,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= OCRService.maximumImagePixels / height else { throw KnowledgeImportError.corrupt }
        let filename = URL(fileURLWithPath: name).lastPathComponent
            .components(separatedBy: .controlCharacters).joined(separator: " ")
        self.name = String((filename.isEmpty ? "image." + (type.preferredFilenameExtension ?? "png") : filename).prefix(255))
        self.contents = contents; self.mimeType = mime
        self.id = KnowledgeSourceFile.digest(contents)
    }

    public static func read(_ url: URL, space: AppSpace) async throws -> Self {
        let task = Task.detached {
            let snapshot = try KnowledgeSourceFile.read(url, space: space)
            try Task.checkCancellation()
            return try Self(contents: snapshot.data, name: url.lastPathComponent)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public static func identifier(in source: String) -> String? {
        guard let url = URL(string: source), url.scheme == "knowledge-asset", let id = url.host,
              url.user == nil, url.password == nil, url.port == nil, url.path.isEmpty,
              url.query == nil, url.fragment == nil, id.count == 64,
              id.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return id
    }
    static func identifier(inMarkdownImage text: String) -> String? {
        guard let start = text.range(of: "](knowledge-asset://", options: .backwards), text.hasSuffix(")") else { return nil }
        return identifier(in: "knowledge-asset://" + text[start.upperBound..<text.index(before: text.endIndex)])
    }
}

/// A fixed database and entry identity, plus unsaved images held only by the
/// editor. Equality uses connection identity so view rebuilding does not reload.
public struct KnowledgeAssetReader: Hashable, Sendable {
    private let queue: any DatabaseWriter
    private let itemID: UUID
    private let pending: [KnowledgeAsset]
    init(queue: any DatabaseWriter, itemID: UUID, pending: [KnowledgeAsset]) {
        self.queue = queue; self.itemID = itemID; self.pending = pending
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.queue === rhs.queue && lhs.itemID == rhs.itemID && lhs.pending.map(\.id) == rhs.pending.map(\.id)
    }
    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(queue)); hasher.combine(itemID); hasher.combine(pending.map(\.id))
    }
    public func read(_ source: String) async throws -> Data {
        try Task.checkCancellation()
        guard let id = KnowledgeAsset.identifier(in: source) else { throw KnowledgeImportError.permission }
        if let asset = pending.first(where: { $0.id == id }) { return asset.contents }
        return try await queue.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT a.name, a.mimeType, a.contents FROM knowledge_assets a
                JOIN knowledge_items i ON i.id = a.itemID
                WHERE a.itemID = ? AND a.id = ? AND length(a.contents) <= ?
                """, arguments: [itemID.uuidString, id, KnowledgeAsset.maximumBytes]) else { throw KnowledgeImportError.sourceMissing }
            let asset = try KnowledgeAsset(contents: row["contents"], name: row["name"])
            guard asset.id == id, asset.mimeType == (row["mimeType"] as String) else { throw KnowledgeImportError.corrupt }
            return asset.contents
        }
    }
}

extension KnowledgeService {
    static func createAssetSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE IF NOT EXISTS knowledge_assets (
                itemID TEXT NOT NULL REFERENCES knowledge_items(id) ON DELETE CASCADE,
                id TEXT NOT NULL,
                name TEXT NOT NULL,
                mimeType TEXT NOT NULL,
                contents BLOB NOT NULL,
                PRIMARY KEY (itemID, id)
            );
            CREATE INDEX IF NOT EXISTS idx_knowledge_asset_digest ON knowledge_assets(id);
            """)
    }

    public func assetReader(itemID: UUID, pending: [KnowledgeAsset] = []) -> KnowledgeAssetReader {
        KnowledgeAssetReader(queue: databaseQueue, itemID: itemID, pending: pending)
    }

    /// Entry and images commit together. An old editor cannot overwrite a newer
    /// body or recreate a deleted entry; concurrent folder moves stay intact.
    public func saveWithAssets(_ item: KnowledgeItem, assets: [KnowledgeAsset], replacing expected: KnowledgeItem? = nil) async throws {
        try Task.checkCancellation()
        try await databaseQueue.maintenanceWrite { db in
            try Task.checkCancellation()
            let current = try KnowledgeItemRow.fetchOne(db, key: item.id.uuidString)?.toItem()
            if let expected {
                guard expected.id == item.id, let current,
                      KnowledgeImportService.fingerprint(current) == KnowledgeImportService.fingerprint(expected) else { throw KnowledgeImportError.conflict }
                try Self.preserveManualRevision(current, db: db)
                let tags = String(decoding: try JSONEncoder().encode(item.tags), as: UTF8.self)
                try db.execute(sql: "UPDATE knowledge_items SET title=?, content=?, kind=?, tagsJSON=?, updatedAt=? WHERE id=?",
                    arguments: [item.title, item.content, item.kind.rawValue, tags, Date(), item.id.uuidString])
            } else {
                guard current == nil else { throw KnowledgeImportError.conflict }
                try Self.validateDestination(baseID: item.baseId, folderID: item.folderId, db: db)
                var row = try KnowledgeItemRow(from: item)
                row.sortOrder = try Self.nextOrder(in: "knowledge_items", db: db)
                try row.insert(db)
            }
            try Self.saveAssets(assets, itemID: item.id, db: db)
            try Self.syncTerms(item, in: db)
            guard let saved = try KnowledgeItemRow.fetchOne(db, key: item.id.uuidString)?.toItem() else { throw KnowledgeImportError.targetMissing }
            try Self.preserveManualRevision(saved, db: db)
            try Task.checkCancellation()
        }
    }

    static func saveAssets(_ assets: [KnowledgeAsset], itemID: UUID, db: Database) throws {
        var total = try Int.fetchOne(db, sql: "SELECT coalesce(sum(length(contents)),0) FROM knowledge_assets WHERE itemID=?", arguments: [itemID.uuidString]) ?? 0
        for asset in assets {
            try Task.checkCancellation()
            guard try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM knowledge_assets WHERE itemID=? AND id=?", arguments: [itemID.uuidString, asset.id]) == 0 else { continue }
            total += asset.contents.count
            guard total <= KnowledgeAsset.maximumEntryBytes else { throw KnowledgeImportError.imageLimit }
            try db.execute(sql: "INSERT INTO knowledge_assets(itemID,id,name,mimeType,contents) VALUES(?,?,?,?,?)",
                arguments: [itemID.uuidString, asset.id, asset.name, asset.mimeType, asset.contents])
        }
    }

    static func validateAssetTotals(_ db: Database) throws {
        guard try db.tableExists("knowledge_assets") else { return }
        if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT itemID FROM knowledge_assets GROUP BY itemID HAVING sum(length(contents)) > ?)",
            arguments: [KnowledgeAsset.maximumEntryBytes]) == true { throw KnowledgeImportError.imageLimit }
    }

    static func validateAssetArchive(_ backup: SpaceDatabaseBackup) throws {
        guard let table = backup.tables.first(where: { $0.name == "knowledge_assets" }) else { return }
        guard let owner = table.columns.firstIndex(of: "itemID"), let content = table.columns.firstIndex(of: "contents") else { throw KnowledgeImportError.corrupt }
        var totals: [String: Int] = [:]
        for row in table.rows {
            guard let id = row[owner].string else { throw KnowledgeImportError.corrupt }
            let count: Int
            switch row[content] {
            case .blob(let data): count = data.count
            case .blobFile(let ref): count = ref.byteCount
            default: throw KnowledgeImportError.corrupt
            }
            guard count > 0, count <= KnowledgeAsset.maximumBytes else { throw KnowledgeImportError.imageLimit }
            totals[id, default: 0] += count
            guard totals[id, default: 0] <= KnowledgeAsset.maximumEntryBytes else { throw KnowledgeImportError.imageLimit }
        }
    }

    static func preserveManualRevision(_ item: KnowledgeItem, db: Database) throws {
        let prior = try Data.fetchOne(db, sql: "SELECT payload FROM knowledge_revisions WHERE itemID=? ORDER BY createdAt DESC,rowid DESC LIMIT 1", arguments: [item.id.uuidString])
            .map { try JSONDecoder().decode(KnowledgeRevision.self, from: $0) }
        if let prior, KnowledgeImportService.fingerprint(prior.item) == KnowledgeImportService.fingerprint(item) { return }
        let unchangedBody = prior?.item.content == item.content
        let extraction = KnowledgeExtraction(title: item.title,
            blocks: unchangedBody ? prior!.blocks : [.init(text: item.content)], warnings: unchangedBody ? prior!.warnings : [],
            parser: unchangedBody ? prior!.parser : "user-edit", metadata: unchangedBody ? prior!.metadata : [:])
        let revision = KnowledgeRevision(item: item, extraction: extraction, origin: "manual",
            sourceID: unchangedBody ? prior?.sourceID : nil, assetHash: unchangedBody ? prior?.assetHash : nil, parentID: prior?.id)
        try KnowledgeHistoryService.persist(revision, in: db)
    }
}
