import Foundation
import GRDB

public struct KnowledgeEvidenceAnchor: Codable, Equatable, Identifiable, Sendable {
    public let blockID: UUID
    public let offset: Int
    public let length: Int
    public let location: KnowledgeLocation
    public var id: UUID { blockID }
}

/// Small immutable provenance saved with an answer. Source files are never read
/// just because a citation contains a path, page number or asset identity.
public struct KnowledgeEvidence: Codable, Equatable, Sendable {
    public let revisionID: UUID
    public let sourceID: UUID?
    public let sourceHash: String?
    public let imageAssetID: String?
    public let parser: String
    public let anchors: [KnowledgeEvidenceAnchor]
    public let truncated: Bool

    public var isValid: Bool {
        parser.utf8.count <= 128 && anchors.count <= 64
            && sourceHash.map(Self.validDigest) != false && imageAssetID.map(Self.validDigest) != false
            && anchors.allSatisfy { anchor in
                anchor.offset >= 0 && anchor.offset <= KnowledgeDocumentExtractor.maximumContentBytes
                    && anchor.length >= 0 && anchor.length <= KnowledgeDocumentExtractor.maximumContentBytes - anchor.offset
                    && anchor.location.isValid
            }
    }
    private static func validDigest(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// Query only the selected passage's locations, after both retrieval lanes
    /// have been ranked. Keep Swift Character offsets; SQLite length() counts
    /// different units for combining marks and emoji.
    static func resolve(_ passage: KnowledgePassage, in db: Database) throws -> Self? {
        guard try db.tableExists("knowledge_revisions") else { return nil }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT r.id, CASE WHEN json_valid(r.payload) THEN
                json_extract(r.payload,'$.item.id') = i.id AND json_extract(r.payload,'$.item.content') = i.content ELSE 0 END AS matches,
                CASE WHEN json_valid(r.payload) THEN json_extract(r.payload,'$.sourceID') END AS sourceID,
                CASE WHEN json_valid(r.payload) THEN json_extract(r.payload,'$.assetHash') END AS sourceHash,
                CASE WHEN json_valid(r.payload) THEN json_extract(r.payload,'$.parser') END AS parser
            FROM knowledge_revisions r JOIN knowledge_items i ON i.id=r.itemID
            WHERE r.id=(SELECT id FROM knowledge_revisions WHERE itemID=? ORDER BY createdAt DESC,rowid DESC LIMIT 1)
            """, arguments: [passage.itemID.uuidString]), (row["matches"] as Bool?) == true,
              let revisionID = UUID(uuidString: row["id"]), let parser: String = row["parser"] else { return nil }
        let end = passage.startOffset + passage.content.count
        let blocks = try Row.fetchAll(db, sql: """
            SELECT json_extract(b.value,'$.id') AS blockID, json_extract(b.value,'$.startOffset') AS start,
                json_extract(b.value,'$.text') AS text, json_extract(b.value,'$.location') AS location
            FROM knowledge_revisions r, json_each(r.payload,'$.blocks') b
            WHERE r.id=? AND json_extract(b.value,'$.startOffset') < ?
                AND coalesce(json_extract(r.payload,'$.blocks['||(CAST(b.key AS INTEGER)+1)||'].startOffset'),?) > ?
            ORDER BY CAST(b.key AS INTEGER) LIMIT 65
            """, arguments: [revisionID.uuidString, end, Int.max, passage.startOffset])
        var anchors: [KnowledgeEvidenceAnchor] = []
        for block in blocks.prefix(64) {
            guard let id = (block["blockID"] as String?).flatMap(UUID.init(uuidString:)),
                  let offset: Int = block["start"], let text: String = block["text"],
                  let encoded: String = block["location"], let data = encoded.data(using: .utf8),
                  let location = try? JSONDecoder().decode(KnowledgeLocation.self, from: data), location.isValid,
                  offset >= 0, offset <= passage.startOffset + passage.content.count,
                  offset + text.count > passage.startOffset else { continue }
            anchors.append(.init(blockID: id, offset: offset, length: text.count, location: location))
        }
        let imageText = try String.fetchOne(db, sql: """
            SELECT substr(json_extract(b.value,'$.text'),1,2048)
            FROM knowledge_revisions r,json_each(r.payload,'$.blocks') b
            WHERE r.id=? AND json_extract(b.value,'$.kind')='image' ORDER BY CAST(b.key AS INTEGER) LIMIT 1
            """, arguments: [revisionID.uuidString])
        let imageID = imageText.flatMap(KnowledgeAsset.identifier(inMarkdownImage:))
        let result = Self(revisionID: revisionID, sourceID: (row["sourceID"] as String?).flatMap(UUID.init(uuidString:)),
            sourceHash: row["sourceHash"], imageAssetID: imageID, parser: parser, anchors: anchors, truncated: blocks.count > 64)
        return result.isValid ? result : nil
    }
}

extension KnowledgeLocation {
    public var isValid: Bool {
        guard page.map({ $0 > 0 }) != false, slide.map({ $0 > 0 }) != false,
              [sheet, cellRange, chapter, anchor].allSatisfy({ ($0?.utf8.count ?? 0) <= 512 }),
              startTime.map({ $0.isFinite && $0 >= 0 }) != false,
              endTime.map({ $0.isFinite && $0 >= (startTime ?? 0) }) != false else { return false }
        guard let rectangle else { return true }
        return rectangle.count == 4 && rectangle.allSatisfy(\.isFinite)
            && rectangle[0] >= 0 && rectangle[1] >= 0 && rectangle[2] > 0 && rectangle[3] > 0
            && rectangle[0] + rectangle[2] <= 1.000001 && rectangle[1] + rectangle[3] <= 1.000001
    }
}
