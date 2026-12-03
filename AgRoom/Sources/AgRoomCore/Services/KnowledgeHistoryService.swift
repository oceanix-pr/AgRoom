import Foundation
import GRDB
import Synchronization

public struct KnowledgeRevisionCursor: Equatable, Sendable {
    public let createdAt: Date
    public let position: Int64
}

public struct KnowledgeRevisionSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let origin: String
    public let cursor: KnowledgeRevisionCursor
}

public struct KnowledgeRevisionPage: Sendable {
    public let items: [KnowledgeRevisionSummary]
    public let next: KnowledgeRevisionCursor?
}

public struct KnowledgeRevisionComparison: Sendable, Identifiable {
    public var id: UUID { revision.id }
    public let revision: KnowledgeRevision
    public let current: KnowledgeItem
    public let difference: TaskArtifactComparison
    public let space: AppSpace
    let connectionIdentity: ObjectIdentifier
}

public struct KnowledgeOriginalPreview: Sendable {
    public let data: Data
    public let hash: String
}

/// History and provenance use exactly one space connection. Loading a version
/// never reads its former file path; original-file access requires a selected URL.
public final class KnowledgeHistoryService: Sendable {
    public let space: AppSpace
    private let service: KnowledgeService
    private var queue: any DatabaseWriter { service.databaseQueue }
    static let maximumRevisionBytes = 16 * 1024 * 1024

    public init(service: KnowledgeService, space: AppSpace) { self.service = service; self.space = space }
    public func assetReader(itemID: UUID) -> KnowledgeAssetReader { service.assetReader(itemID: itemID) }

    public func page(itemID: UUID, after: KnowledgeRevisionCursor? = nil, limit: Int = 20) async throws -> KnowledgeRevisionPage {
        let limit = min(50, max(1, limit))
        return try await queue.read { db in
            try Task.checkCancellation()
            guard try KnowledgeItemRow.exists(db, key: itemID.uuidString) else { throw KnowledgeImportError.targetMissing }
            var args: StatementArguments = [itemID.uuidString]
            let predicate: String
            if let after { predicate = "AND (createdAt,rowid) < (?,?)"; args += [after.createdAt, after.position] }
            else { predicate = "" }
            args += [limit + 1]
            let rows = try Row.fetchAll(db, sql: """
                SELECT id,createdAt,rowid AS position,
                    CASE WHEN json_valid(payload) THEN json_extract(payload,'$.origin') END AS origin
                FROM knowledge_revisions WHERE itemID=? \(predicate)
                ORDER BY createdAt DESC,rowid DESC LIMIT ?
                """, arguments: args)
            let summaries = try rows.prefix(limit).map { row -> KnowledgeRevisionSummary in
                guard let id = UUID(uuidString: row["id"]) else { throw KnowledgeImportError.corrupt }
                let date: Date = row["createdAt"]
                return .init(id: id, createdAt: date, origin: row["origin"] ?? "unknown",
                    cursor: .init(createdAt: date, position: row["position"]))
            }
            return KnowledgeRevisionPage(items: summaries, next: rows.count > limit ? summaries.last?.cursor : nil)
        }
    }

    public func revision(itemID: UUID, revisionID: UUID) async throws -> KnowledgeRevision {
        try await queue.read { db in try Self.load(itemID: itemID, revisionID: revisionID, in: db) }
    }

    public func evidenceRevision(for citation: KnowledgeCitation) async throws -> KnowledgeRevision {
        guard let evidence = citation.evidence, evidence.isValid, let excerpt = citation.excerpt else { throw KnowledgeImportError.changed }
        let version = try await revision(itemID: citation.itemID, revisionID: evidence.revisionID)
        guard evidence.sourceID == version.sourceID, evidence.sourceHash == version.assetHash, evidence.parser == version.parser,
              citation.offset >= 0, citation.offset <= version.item.content.count,
              excerpt.count <= version.item.content.count - citation.offset else { throw KnowledgeImportError.changed }
        let body = version.item.content.dropFirst(citation.offset).prefix(excerpt.count)
        guard body.utf8.elementsEqual(excerpt.utf8), evidence.anchors.allSatisfy({ anchor in
            version.blocks.contains { $0.id == anchor.blockID && $0.startOffset == anchor.offset && $0.text.count == anchor.length && $0.location == anchor.location }
        }) else { throw KnowledgeImportError.changed }
        if let imageID = evidence.imageAssetID {
            guard version.blocks.contains(where: { $0.kind == "image" && KnowledgeAsset.identifier(inMarkdownImage: $0.text) == imageID }) else { throw KnowledgeImportError.changed }
        }
        return version
    }

    public func comparison(itemID: UUID, revisionID: UUID) async throws -> KnowledgeRevisionComparison {
        let (version, current) = try await queue.read { db in
            guard let current = try KnowledgeItemRow.fetchOne(db, key: itemID.uuidString)?.toItem() else { throw KnowledgeImportError.targetMissing }
            return (try Self.load(itemID: itemID, revisionID: revisionID, in: db), current)
        }
        try Task.checkCancellation()
        let task = Task.detached {
            try Task.checkCancellation()
            return TaskArtifactComparison.compare(before: Data(current.content.utf8), after: Data(version.item.content.utf8), kind: .modified, interleaved: false)
        }
        let diff = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return .init(revision: version, current: current, difference: diff, space: space, connectionIdentity: ObjectIdentifier(queue))
    }

    /// A confirmed restore changes only the body and appends a new immutable
    /// version. Recheck the exact comparison before writing; never replay a restore.
    @discardableResult public func restore(_ comparison: KnowledgeRevisionComparison) async throws -> UUID {
        guard comparison.space == space, comparison.connectionIdentity == ObjectIdentifier(queue) else { throw KnowledgeImportError.permission }
        let cancelled = Mutex(false)
        try Task.checkCancellation()
        let id = try await withTaskCancellationHandler {
            try await queue.maintenanceWrite { db in
                guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                let itemID = comparison.current.id
                let target = try Self.load(itemID: itemID, revisionID: comparison.revision.id, in: db)
                guard target == comparison.revision,
                      var current = try KnowledgeItemRow.fetchOne(db, key: itemID.uuidString)?.toItem(),
                      KnowledgeImportService.fingerprint(current) == KnowledgeImportService.fingerprint(comparison.current) else { throw KnowledgeImportError.conflict }
                guard target.item.content != current.content else { throw KnowledgeImportError.conflict }
                try KnowledgeService.preserveManualRevision(current, db: db)
                let parent = try String.fetchOne(db, sql: "SELECT id FROM knowledge_revisions WHERE itemID=? ORDER BY createdAt DESC,rowid DESC LIMIT 1", arguments: [itemID.uuidString]).flatMap(UUID.init(uuidString:))
                current.content = target.item.content; current.updatedAt = Date()
                try db.execute(sql: "UPDATE knowledge_items SET content=?,updatedAt=? WHERE id=?", arguments: [current.content, current.updatedAt, itemID.uuidString])
                try KnowledgeService.syncTerms(current, in: db)
                let extraction = KnowledgeExtraction(title: current.title, blocks: target.blocks, warnings: target.warnings,
                    parser: target.parser, metadata: target.metadata)
                var version = KnowledgeRevision(item: current, extraction: extraction, origin: "restore", sourceID: target.sourceID,
                    assetHash: target.assetHash, parentID: parent)
                // A legacy version may have incomplete blocks; its body remains authoritative.
                if extraction.content != current.content { version.blocks = [.init(text: current.content)] }
                try Self.persist(version, in: db)
                guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
                return version.id
            }
        } onCancel: { cancelled.withLock { $0 = true } }
        await MainActor.run { NotificationCenter.default.post(name: KnowledgeImportService.didChange, object: space.rawValue) }
        return id
    }

    public func original(itemID: UUID, revisionID: UUID, selectedURL: URL) async throws -> KnowledgeOriginalPreview {
        let version = try await revision(itemID: itemID, revisionID: revisionID)
        guard version.parser.hasPrefix("pdf-"), let expected = version.assetHash else { throw KnowledgeImportError.unsupported }
        let space = space
        let task = Task.detached { try KnowledgeSourceFile.read(selectedURL, space: space) }
        let snapshot = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard snapshot.hash == expected else { throw KnowledgeImportError.changed }
        guard try await revision(itemID: itemID, revisionID: revisionID) == version else { throw KnowledgeImportError.changed }
        return .init(data: snapshot.data, hash: snapshot.hash)
    }

    static func load(itemID: UUID, revisionID: UUID, in db: Database) throws -> KnowledgeRevision {
        guard let data = try Data.fetchOne(db, sql: """
            SELECT r.payload FROM knowledge_revisions r JOIN knowledge_items i ON i.id=r.itemID
            WHERE r.id=? AND r.itemID=? AND length(r.payload)<=?
            """, arguments: [revisionID.uuidString, itemID.uuidString, maximumRevisionBytes]) else { throw KnowledgeImportError.targetMissing }
        let value = try JSONDecoder().decode(KnowledgeRevision.self, from: data)
        guard value.id == revisionID, value.item.id == itemID else { throw KnowledgeImportError.corrupt }
        return value
    }

    static func persist(_ value: KnowledgeRevision, in db: Database) throws {
        var value = value
        if let latest = try Date.fetchOne(db, sql: "SELECT createdAt FROM knowledge_revisions WHERE itemID=? ORDER BY createdAt DESC,rowid DESC LIMIT 1", arguments: [value.item.id.uuidString]), value.createdAt < latest {
            value.createdAt = latest.addingTimeInterval(0.001)
        }
        let data = try JSONEncoder().encode(value)
        guard data.count <= maximumRevisionBytes else { throw KnowledgeImportError.tooLarge }
        try db.execute(sql: "INSERT INTO knowledge_revisions(id,itemID,createdAt,payload) VALUES(?,?,?,?)",
            arguments: [value.id.uuidString, value.item.id.uuidString, value.createdAt, data])
    }
}
