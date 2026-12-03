import Foundation
import GRDB
import Synchronization

// MARK: - Knowledge Service

/// 知识库服务：绑定单一空间库（空间隔离红线）。
/// 支持分库管理（knowledge_bases）+ 树形文件夹（knowledge_folders）+ 条目归属。
public final class KnowledgeService: @unchecked Sendable {
    // 只供同模块的派生检索服务复用此固定空间连接。
    let databaseQueue: any DatabaseWriter

    public init(databaseQueue: any DatabaseWriter) {
        self.databaseQueue = databaseQueue
    }

    /// 建表 + 旧库升级（由 `DatabaseBootstrap` 的迁移器集中调用）。
    /// 顺序关键：先补旧表缺失列，再建新表与索引——
    /// 否则旧库 knowledge_items 缺 baseId 列时建索引失败，整个迁移事务回滚
    static func createSchema(_ database: Database) throws {
        try migrateIfNeeded(database)
        try createTableIfNeeded(database)
    }

    private static func createTableIfNeeded(_ database: Database) throws {
        try database.create(table: "knowledge_bases", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("createdAt", .datetime).notNull()
            t.column("updatedAt", .datetime).notNull()
        }
        try database.create(table: "knowledge_folders", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("baseId", .text).notNull()
            t.column("parentId", .text)
            t.column("name", .text).notNull()
            t.column("createdAt", .datetime).notNull()
            t.column("updatedAt", .datetime).notNull()
        }
        try database.create(index: "idx_knowledge_folders_base", on: "knowledge_folders", columns: ["baseId"], ifNotExists: true)
        try database.create(table: "knowledge_items", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("title", .text).notNull()
            t.column("content", .text).notNull().defaults(to: "")
            t.column("kind", .text).notNull().defaults(to: "document")
            t.column("tagsJSON", .text).notNull().defaults(to: "[]")
            t.column("baseId", .text)
            t.column("folderId", .text)
            t.column("createdAt", .datetime).notNull()
            t.column("updatedAt", .datetime).notNull()
        }
        try database.create(index: "idx_knowledge_kind", on: "knowledge_items", columns: ["kind"], ifNotExists: true)
        try database.create(index: "idx_knowledge_base", on: "knowledge_items", columns: ["baseId"], ifNotExists: true)
        try database.create(index: "idx_knowledge_folder", on: "knowledge_items", columns: ["folderId"], ifNotExists: true)
    }

    /// 旧库迁移：knowledge_items 补缺失列（kind/tagsJSON/baseId/folderId）。
    /// 必须在建索引之前执行——索引引用的列不存在会导致迁移事务整体回滚
    private static func migrateIfNeeded(_ database: Database) throws {
        guard try database.tableExists("knowledge_items") else { return }
        let columns = try database.columns(in: "knowledge_items").map(\.name)
        if !columns.contains("kind") {
            try database.alter(table: "knowledge_items") { t in
                t.add(column: "kind", .text).notNull().defaults(to: "document")
            }
        }
        if !columns.contains("tagsJSON") {
            try database.alter(table: "knowledge_items") { t in
                t.add(column: "tagsJSON", .text).notNull().defaults(to: "[]")
            }
        }
        if !columns.contains("baseId") {
            try database.alter(table: "knowledge_items") { t in
                t.add(column: "baseId", .text)
            }
        }
        if !columns.contains("folderId") {
            try database.alter(table: "knowledge_items") { t in
                t.add(column: "folderId", .text)
            }
        }
    }

    // MARK: - Bases

    public func getBases() async throws -> [KnowledgeBase] {
        try await databaseQueue.read { db in
            try KnowledgeBaseRow
                .order(Column("sortOrder").asc, Column("createdAt").asc, Column("id").asc)
                .fetchAll(db)
                .compactMap { $0.toBase() }
        }
    }

    public func saveBase(_ base: KnowledgeBase) async throws {
        try await databaseQueue.maintenanceWrite { db in
            guard !base.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw KnowledgeOrganizationError.emptyName
            }
            var row = KnowledgeBaseRow(from: base)
            if try KnowledgeBaseRow.fetchOne(db, key: row.id) == nil {
                row.sortOrder = try Self.nextOrder(in: "knowledge_bases", db: db)
            }
            try row.save(db)
        }
    }

    /// 删除知识库：级联删除其下全部文件夹与条目
    public func deleteBase(id: UUID) async throws {
        try await databaseQueue.maintenanceWrite { db in
            _ = try KnowledgeFolderRow.filter(Column("baseId") == id.uuidString).deleteAll(db)
            _ = try KnowledgeItemRow.filter(Column("baseId") == id.uuidString).deleteAll(db)
            _ = try KnowledgeBaseRow.filter(Column("id") == id.uuidString).deleteAll(db)
        }
    }

    // MARK: - Folders

    public func getFolders(baseId: UUID) async throws -> [KnowledgeFolder] {
        try await databaseQueue.read { db in
            try KnowledgeFolderRow
                .filter(Column("baseId") == baseId.uuidString)
                .order(Column("sortOrder").asc, Column("createdAt").asc, Column("id").asc)
                .fetchAll(db)
                .compactMap { $0.toFolder() }
        }
    }

    public func saveFolder(_ folder: KnowledgeFolder) async throws {
        try await databaseQueue.maintenanceWrite { db in
            try Self.validateFolder(folder, db: db)
            var row = KnowledgeFolderRow(from: folder)
            if let existing = try KnowledgeFolderRow.fetchOne(db, key: row.id) {
                guard existing.baseId == row.baseId else { throw KnowledgeOrganizationError.invalidParent }
                row.sortOrder = existing.sortOrder
            } else {
                row.sortOrder = try Self.nextOrder(in: "knowledge_folders", db: db)
            }
            try row.save(db)
        }
    }

    /// 删除文件夹：级联删除子树内全部文件夹与条目
    public func deleteFolder(id: UUID, keepingContents: Bool = false) async throws {
        try await databaseQueue.maintenanceWrite { db in
            guard let folder = try KnowledgeFolderRow.fetchOne(db, key: id.uuidString) else {
                throw KnowledgeOrganizationError.folderMissing
            }
            if keepingContents {
                try Self.promoteContents(of: folder, db: db)
                _ = try KnowledgeFolderRow.deleteOne(db, key: id.uuidString)
                return
            }
            // 收集子树（含自身）
            var toDelete: Set<String> = [id.uuidString]
            var frontier = [id.uuidString]
            while !frontier.isEmpty {
                let children = try KnowledgeFolderRow
                    .filter(frontier.contains(Column("parentId")))
                    .filter(Column("baseId") == folder.baseId)
                    .fetchAll(db)
                    .map(\.id)
                let new = children.filter { !toDelete.contains($0) }
                toDelete.formUnion(new)
                frontier = new
            }
            _ = try KnowledgeItemRow.filter(toDelete.contains(Column("folderId")))
                .filter(Column("baseId") == folder.baseId).deleteAll(db)
            _ = try KnowledgeFolderRow.filter(toDelete.contains(Column("id"))).deleteAll(db)
        }
    }

    // MARK: - Items

    public func save(_ item: KnowledgeItem, allowedBaseIDs: Set<UUID>? = nil) async throws {
        try await databaseQueue.maintenanceWrite { db in
            guard WorkspaceKnowledgeSelection.allows(item.baseId, in: allowedBaseIDs) else { throw WorkspaceProjectError.outsideKnowledgeScope }
            try Self.validateDestination(baseID: item.baseId, folderID: item.folderId, db: db)
            var row = try KnowledgeItemRow(from: item)
            if let existing = try KnowledgeItemRow.fetchOne(db, key: row.id) {
                guard WorkspaceKnowledgeSelection.allows(existing.baseId.flatMap(UUID.init(uuidString:)), in: allowedBaseIDs) else { throw WorkspaceProjectError.outsideKnowledgeScope }
                row.sortOrder = existing.sortOrder
            } else {
                row.sortOrder = try Self.nextOrder(in: "knowledge_items", db: db)
            }
            try row.save(db)
            try Self.syncTerms(item, in: db)
        }
    }

    public func get(id: UUID) async throws -> KnowledgeItem? {
        try await databaseQueue.read { db in
            try KnowledgeItemRow.fetchOne(db, key: id.uuidString)?.toItem()
        }
    }

    /// 全部条目（跨库；检索工具与图谱视图用）
    public func getAll() async throws -> [KnowledgeItem] {
        try await databaseQueue.read { db in
            try KnowledgeItemRow
                .order(Column("updatedAt").desc)
                .fetchAll(db)
                .compactMap { $0.toItem() }
        }
    }

    private static let terms = SQLiteTermIndex(tableName: "knowledge_terms", ownerColumn: "itemId")

    static func createTermIndex(_ db: Database) throws {
        try terms.create(in: db, referencing: "knowledge_items")
        try db.execute(sql: """
            CREATE TABLE knowledge_terms_pending (id TEXT PRIMARY KEY NOT NULL REFERENCES knowledge_items(id) ON DELETE CASCADE) WITHOUT ROWID;
            INSERT INTO knowledge_terms_pending SELECT id FROM knowledge_items;
            CREATE TRIGGER knowledge_terms_insert AFTER INSERT ON knowledge_items BEGIN
                INSERT INTO knowledge_terms_pending SELECT NEW.id WHERE NOT EXISTS (SELECT 1 FROM knowledge_terms_pending WHERE id=NEW.id);
            END;
            CREATE TRIGGER knowledge_terms_update AFTER UPDATE OF title,content,tagsJSON ON knowledge_items
            WHEN OLD.title != NEW.title OR OLD.content != NEW.content OR OLD.tagsJSON != NEW.tagsJSON BEGIN
                INSERT INTO knowledge_terms_pending SELECT NEW.id WHERE NOT EXISTS (SELECT 1 FROM knowledge_terms_pending WHERE id=NEW.id);
            END;
            """)
        try rebuildTerms(db)
    }

    static func syncTerms(_ item: KnowledgeItem, in db: Database) throws {
        let id = item.id.uuidString
        guard try String.fetchOne(db, sql: "SELECT id FROM knowledge_terms_pending WHERE id=?", arguments: [id]) != nil else { return }
        try db.execute(sql: "UPDATE knowledge_items SET contentHash=? WHERE id=?", arguments: [contentHash(item.content), id])
        try indexTerms(id: id, title: item.title, content: item.content, tags: item.tags, in: db)
    }

    private static func indexTerms(id: String, title: String, content: String, tags: [String], in db: Database) throws {
        try terms.synchronize(owner: id, text: ([title, content] + tags).joined(separator: "\n"), indexSingleCJK: true, in: db)
        try db.execute(sql: "DELETE FROM knowledge_terms_pending WHERE id=?", arguments: [id])
    }

    static func rebuildTerms(_ db: Database) throws {
        try terms.rebuild(in: db, pending: """
            SELECT k.id,k.title,k.content,k.tagsJSON FROM knowledge_terms_pending p JOIN knowledge_items k ON k.id=p.id
            """) { row in
            let id: String = row["id"], title: String = row["title"], content: String = row["content"], tags: String = row["tagsJSON"]
            let tagList = (try? JSONDecoder().decode([String].self, from: Data(tags.utf8))) ?? []
            try indexTerms(id: id, title: title, content: content, tags: tagList, in: db)
        }
    }

    static func contentHash(_ text: String) -> String { KnowledgeSourceFile.digest(Data(text.utf8)) }

    static func upgradeSearchIndex(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE knowledge_items ADD COLUMN contentHash TEXT;
            CREATE INDEX idx_knowledge_items_content_hash ON knowledge_items(contentHash);
            INSERT OR IGNORE INTO knowledge_terms_pending SELECT id FROM knowledge_items;
            CREATE TRIGGER knowledge_hash_changed AFTER UPDATE OF content ON knowledge_items
            WHEN OLD.content IS NOT NEW.content AND OLD.contentHash IS NEW.contentHash BEGIN
                UPDATE knowledge_items SET contentHash=NULL WHERE id=NEW.id;
            END;
            """)
        let cursor = try Row.fetchCursor(db, sql: "SELECT id,content FROM knowledge_items ORDER BY id")
        while let row = try cursor.next() {
            try db.execute(sql: "UPDATE knowledge_items SET contentHash=? WHERE id=?",
                           arguments: [contentHash(row["content"]), row["id"] as String])
        }
    }

    // Coalesce requests from short-lived services on the same mounted writer. No database is cached.
    private static let rebuilding = Mutex<Set<ObjectIdentifier>>([])
    private func scheduleIndexMaintenance() {
        let writer = databaseQueue, id = ObjectIdentifier(databaseQueue)
        guard Self.rebuilding.withLock({ $0.insert(id).inserted }) else { return }
        Task.detached(priority: .background) {
            defer { _ = Self.rebuilding.withLock { $0.remove(id) } }
            do {
                while try await writer.maintenanceWrite({ db in
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT k.id,k.title,k.content,k.tagsJSON,k.contentHash
                        FROM knowledge_terms_pending p JOIN knowledge_items k ON k.id=p.id LIMIT 4
                        """)
                    for row in rows {
                        let id: String = row["id"], content: String = row["content"], json: String = row["tagsJSON"]
                        let tags = try JSONDecoder().decode([String].self, from: Data(json.utf8))
                        if row["contentHash"] as String? == nil {
                            try db.execute(sql: "UPDATE knowledge_items SET contentHash=? WHERE id=?", arguments: [Self.contentHash(content), id])
                        }
                        try Self.indexTerms(id: id, title: row["title"], content: content, tags: tags, in: db)
                    }
                    return rows.count == 4
                }) { await Task.yield() }
            } catch MaintenanceError.busy {
                // A later search can retry after backup/restore releases its lease.
            } catch { HubLogger.shared.warning("Knowledge term maintenance deferred") }
        }
    }

    func readWithTermIndex<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let (result, pending) = try await databaseQueue.read { db in
            (try body(db), try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM knowledge_terms_pending)") == true)
        }
        if pending { scheduleIndexMaintenance() }
        return result
    }

    /// Rank a bounded set of same-space term matches before loading item text.
    public func searchCandidates(tokens: [String], limit: Int, allowedItemIDs: Set<UUID>? = nil) async throws -> [KnowledgeItem] {
        try await readWithTermIndex { db in
            try Self.searchCandidates(tokens: tokens, limit: limit, allowedItemIDs: allowedItemIDs, in: db)
        }
    }

    static func searchCandidates(tokens: [String], limit: Int, allowedItemIDs: Set<UUID>?, in db: Database) throws -> [KnowledgeItem] {
        let cleaned = Array(Set(tokens.map { $0.lowercased() }.filter { !$0.isEmpty })).sorted().prefix(Self.maxSearchTokens)
        guard !cleaned.isEmpty, limit > 0, allowedItemIDs?.isEmpty != true else { return [] }
        let allowedJSON = try allowedItemIDs.map { ids in
            String(decoding: try JSONEncoder().encode(ids.map(\.uuidString).sorted()), as: UTF8.self)
        }
        let indexed = terms.prefixHits(Array(cleaned))
        let queries = String(decoding: try JSONEncoder().encode(Array(cleaned)), as: UTF8.self)
        var arguments = indexed.arguments
        arguments += [queries]
        let scope = allowedJSON == nil ? "" : "WHERE k.id IN (SELECT value FROM json_each(?))"
        if let allowedJSON { arguments += [allowedJSON] }
        arguments += [limit]
        // Ignore stale postings and examine only pending owners in this reader's snapshot.
        let sql = """
            WITH indexed AS (\(indexed.sql)), hits AS (
              SELECT itemId, score FROM indexed WHERE itemId NOT IN (SELECT id FROM knowledge_terms_pending)
              UNION ALL
              SELECT p.id, SUM(MIN(12,length(q.value))) FROM knowledge_terms_pending p
              CROSS JOIN knowledge_items i ON i.id=p.id CROSS JOIN json_each(?) q
              WHERE instr(swiftLowercaseString(i.title),q.value)>0 OR instr(swiftLowercaseString(i.content),q.value)>0
                OR instr(swiftLowercaseString(i.tagsJSON),q.value)>0 GROUP BY p.id
            )
            SELECT k.* FROM hits JOIN knowledge_items k ON k.id=hits.itemId \(scope)
            ORDER BY hits.score DESC, k.updatedAt DESC, k.id LIMIT ?
            """
        return try KnowledgeItemRow.fetchAll(db, sql: sql, arguments: arguments).compactMap { $0.toItem() }
    }

    static let maxSearchTokens = 24

    /// 指定知识库的全部条目（folderId 为 nil 时取库内全部；非 nil 时取该文件夹直接条目）
    public func getItems(baseId: UUID, folderId: UUID? = nil) async throws -> [KnowledgeItem] {
        try await databaseQueue.read { db in
            var query = KnowledgeItemRow.filter(Column("baseId") == baseId.uuidString)
            if let folderId {
                query = query.filter(Column("folderId") == folderId.uuidString)
            }
            return try query
                .order(Column("updatedAt").desc)
                .fetchAll(db)
                .compactMap { $0.toItem() }
        }
    }

    public func getItems(kind: KnowledgeKind) async throws -> [KnowledgeItem] {
        try await databaseQueue.read { db in
            try KnowledgeItemRow
                .filter(Column("kind") == kind.rawValue)
                .order(Column("updatedAt").desc)
                .fetchAll(db)
                .compactMap { $0.toItem() }
        }
    }

    public func delete(id: UUID, allowedBaseIDs: Set<UUID>? = nil) async throws {
        try await databaseQueue.maintenanceWrite { db in
            if let row = try KnowledgeItemRow.fetchOne(db, key: id.uuidString) {
                guard WorkspaceKnowledgeSelection.allows(row.baseId.flatMap(UUID.init(uuidString:)), in: allowedBaseIDs) else { throw WorkspaceProjectError.outsideKnowledgeScope }
            }
            _ = try KnowledgeItemRow.filter(Column("id") == id.uuidString).deleteAll(db)
        }
    }

    /// 把未归库的旧条目收编进指定知识库（一次性迁移）
    public func adoptOrphans(into baseId: UUID) async throws {
        try await databaseQueue.maintenanceWrite { db in
            try db.execute(
                sql: "UPDATE knowledge_items SET baseId = ? WHERE baseId IS NULL",
                arguments: [baseId.uuidString]
            )
        }
    }
}

// MARK: - Rows

struct KnowledgeBaseRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "knowledge_bases"

    var id: String
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var sortOrder: Int

    init(from base: KnowledgeBase) {
        self.id = base.id.uuidString
        self.name = base.name
        self.createdAt = base.createdAt
        self.updatedAt = base.updatedAt
        self.sortOrder = base.sortOrder
    }

    func toBase() -> KnowledgeBase? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        var base = KnowledgeBase(id: uuid, name: name)
        base.createdAt = createdAt
        base.updatedAt = updatedAt
        base.sortOrder = sortOrder
        return base
    }
}

struct KnowledgeFolderRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "knowledge_folders"

    var id: String
    var baseId: String
    var parentId: String?
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var sortOrder: Int

    init(from folder: KnowledgeFolder) {
        self.id = folder.id.uuidString
        self.baseId = folder.baseId.uuidString
        self.parentId = folder.parentId?.uuidString
        self.name = folder.name
        self.createdAt = folder.createdAt
        self.updatedAt = folder.updatedAt
        self.sortOrder = folder.sortOrder
    }

    func toFolder() -> KnowledgeFolder? {
        guard let uuid = UUID(uuidString: id),
              let baseUUID = UUID(uuidString: baseId) else { return nil }
        var folder = KnowledgeFolder(
            id: uuid,
            baseId: baseUUID,
            parentId: parentId.flatMap(UUID.init(uuidString:)),
            name: name
        )
        folder.createdAt = createdAt
        folder.updatedAt = updatedAt
        folder.sortOrder = sortOrder
        return folder
    }
}

struct KnowledgeItemRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "knowledge_items"

    var id: String
    var title: String
    var content: String
    var kind: String
    var tagsJSON: String
    var baseId: String?
    var folderId: String?
    var createdAt: Date
    var updatedAt: Date
    var sortOrder: Int

    init(from item: KnowledgeItem) throws {
        self.id = item.id.uuidString
        self.title = item.title
        self.content = item.content
        self.kind = item.kind.rawValue
        self.baseId = item.baseId?.uuidString
        self.folderId = item.folderId?.uuidString
        self.createdAt = item.createdAt
        self.updatedAt = item.updatedAt
        self.sortOrder = item.sortOrder
        let data = try JSONEncoder().encode(item.tags)
        self.tagsJSON = String(data: data, encoding: .utf8) ?? "[]"
    }

    func toItem() -> KnowledgeItem? {
        guard let uuid = UUID(uuidString: id),
              let kind = KnowledgeKind(rawValue: kind) else { return nil }
        var tags: [String] = []
        if let data = tagsJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            tags = decoded
        }
        var item = KnowledgeItem(
            id: uuid,
            title: title,
            content: content,
            kind: kind,
            tags: tags,
            baseId: baseId.flatMap(UUID.init(uuidString:)),
            folderId: folderId.flatMap(UUID.init(uuidString:))
        )
        item.createdAt = createdAt
        item.updatedAt = updatedAt
        item.sortOrder = sortOrder
        return item
    }
}
