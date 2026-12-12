import AppKit
import CoreGraphics
import Foundation
import GRDB
import ImageIO
import PDFKit
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

private struct EvidenceEmbedder: KnowledgeEmbeddingProvider {
    let indexIdentity = "evidence-test-model"
    func embed(_ texts: [String], isQuery: Bool) async throws -> [[Float]] {
        texts.map { _ in var vector = [Float](repeating: 0, count: 1024); vector[0] = 1; return vector }
    }
}

@Suite("Knowledge evidence, history and restoration", .appKitHost)
struct KnowledgeEvidenceHistoryTests {
    private func database() throws -> DatabaseQueue {
        let db = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(db); return db
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-evidence-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }
    @discardableResult private func ingest(_ extraction: KnowledgeExtraction, url: URL, service: KnowledgeService) async throws -> (KnowledgeItem, UUID) {
        let importer = KnowledgeImportService(service: service, space: .work, extract: { _, _ in extraction })
        let preview = try await importer.prepare(url: url)
        let batch = try await importer.beginBatch(candidates: [preview.candidate], baseID: nil, folderID: nil, options: preview.options)
        let revision = try #require(try await importer.commit(preview, decision: .save, batchID: batch.id, taskID: preview.id))
        let item = try #require(try await service.getAll().first)
        return (item, revision)
    }

    @Test("Unicode passage offsets resolve exact PDF pages and cells and survive citation serialization")
    func sourceLocations() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.txt"); try Data("Synthetic source".utf8).write(to: url)
        let service = KnowledgeService(databaseQueue: try database())
        let first = KnowledgeBlock(text: String(repeating: "前言👩‍👩‍👧‍👧e\u{301} ", count: 600), location: .init(page: 2))
        let hit = KnowledgeBlock(kind: "tableRow", text: "quota-marker limit 2048", location: .init(page: 7, sheet: "Plan", cellRange: "A2:B2"),
            cells: [.init(reference: "B2", value: "2048")])
        let extraction = KnowledgeExtraction(title: "Plan", blocks: [first, hit], parser: "pdf-evidence-test")
        let (item, versionID) = try await ingest(extraction, url: url, service: service)
        let search = try await KnowledgeRetrievalService(service: service).search(query: "quota-marker")
        let passage = try #require(search.passages.first { $0.content.contains("quota-marker") })
        let evidence = try #require(passage.evidence)
        #expect(evidence.revisionID == versionID)
        #expect(evidence.anchors.contains { $0.blockID == hit.id && $0.location.page == 7 && $0.location.cellRange == "A2:B2" })
        #expect(evidence.anchors.first { $0.blockID == hit.id }?.offset == extraction.blocks[1].startOffset)
        let result = try await KnowledgeSearchTool(service: service).execute(argumentsJSON: #"{"query":"quota-marker"}"#)
        let citation = try #require(KnowledgeCitation.from(result: result).first { $0.excerpt?.contains("quota-marker") == true })
        #expect(citation.evidence?.revisionID == versionID)
        #expect(citation.link.contains("?revision="))
        #expect(KnowledgeCitation.used(in: "Value [Plan](\(citation.link))", candidates: [citation]) == [citation])
        #expect(citation.matches(try #require(URL(string: citation.link))))
        let encoded = try JSONEncoder().encode(citation)
        #expect(try JSONDecoder().decode(KnowledgeCitation.self, from: encoded) == citation)
        let history = KnowledgeHistoryService(service: service, space: .work)
        #expect(try await history.evidenceRevision(for: citation).id == versionID)
        try FileManager.default.removeItem(at: url)
        #expect(try await history.evidenceRevision(for: citation).item.id == item.id)
    }

    @Test("Semantic-only hits get provenance; title edits keep locations and body edits invalidate them")
    func semanticAndEdits() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("source.txt"); try Data("fixture".utf8).write(to: url)
        let service = KnowledgeService(databaseQueue: try database())
        let extraction = KnowledgeExtraction(title: "计划", blocks: [.init(text: "合同续约的安排", location: .init(page: 3))], parser: "pdf-test")
        let (item, _) = try await ingest(extraction, url: url, service: service)
        let retrieval = KnowledgeRetrievalService(service: service, provider: EvidenceEmbedder())
        try await retrieval.synchronize()
        let semantic = try await retrieval.search(query: "retention")
        #expect(semantic.usedSemanticSearch && semantic.passages.first?.evidence?.anchors.first?.location.page == 3)
        var titleEdit = item; titleEdit.title = "Revised title"
        try await service.saveWithAssets(titleEdit, assets: [], replacing: item)
        let preserved = try await KnowledgeRetrievalService(service: service).search(query: "合同")
        #expect(preserved.passages.first?.evidence?.anchors.first?.location.page == 3)
        var bodyEdit = titleEdit; bodyEdit.content = "合同已经由用户改写"
        try await service.saveWithAssets(bodyEdit, assets: [], replacing: titleEdit)
        let edited = try await KnowledgeRetrievalService(service: service).search(query: "合同")
        #expect(edited.passages.first?.evidence?.anchors.allSatisfy { $0.location.page == nil } == true)
        var external = bodyEdit; external.content = "合同再次从其他入口改写"
        try await service.updateContent(external)
        let unversioned = try await KnowledgeRetrievalService(service: service).search(query: "合同")
        #expect(unversioned.passages.first?.evidence == nil)
    }

    @Test("Version-specific links cannot switch revisions or downgrade to legacy links")
    func citationValidation() throws {
        let itemID = UUID(), blockID = UUID(), revisionID = UUID()
        let evidence = KnowledgeEvidence(revisionID: revisionID, sourceID: nil, sourceHash: nil, imageAssetID: nil, parser: "test",
            anchors: [.init(blockID: blockID, offset: 0, length: 5, location: .init(page: 1))], truncated: false)
        let citation = KnowledgeCitation(itemID: itemID, title: "Source", passage: 1, offset: 0, excerpt: "Known", evidence: evidence)
        let legacy = KnowledgeCitation(itemID: itemID, title: "Legacy", passage: 1, offset: 0)
        #expect(KnowledgeCitation.used(in: "[bad](knowledge://\(itemID)/1?revision=------------------------------------)", candidates: [legacy]).isEmpty)
        #expect(KnowledgeCitation.used(in: "[bad](knowledge://\(itemID)/1)", candidates: [citation]).isEmpty)
        #expect(KnowledgeCitation.used(in: "[bad](knowledge://\(itemID)/1?revision=\(UUID()))", candidates: [citation]).isEmpty)
        #expect(!citation.matches(try #require(URL(string: citation.link + "&other=1"))))
        let historical = #"{"itemID":"\#(itemID)","title":"Legacy","passage":1,"offset":0}"#
        #expect(try JSONDecoder().decode(KnowledgeCitation.self, from: Data(historical.utf8)).evidence == nil)
        let invalid = KnowledgeEvidence(revisionID: revisionID, sourceID: nil, sourceHash: nil, imageAssetID: nil, parser: "test",
            anchors: [.init(blockID: blockID, offset: 0, length: 5, location: .init(rectangle: [0, 0, -1, 0.5]))], truncated: false)
        #expect(!invalid.isValid)
        let suspiciousName = "x](knowledge-asset://" + String(repeating: "0", count: 64) + ")"
        let actualID = String(repeating: "a", count: 64)
        #expect(KnowledgeAsset.identifier(inMarkdownImage: "![\(suspiciousName)](knowledge-asset://\(actualID))") == actualID)
    }

    @Test("Restoring appends history, preserves current metadata and keeps concurrent folder moves")
    func restoringVersions() async throws {
        let db = try database(), service = KnowledgeService(databaseQueue: db), history = KnowledgeHistoryService(service: service, space: .work)
        let original = KnowledgeItem(title: "Initial", content: "old line\nkept\n")
        try await service.saveWithAssets(original, assets: [])
        let initialID = try #require(try await history.page(itemID: original.id).items.first?.id)
        var changed = original; changed.content = "new line\nkept\n"; changed.title = "Current title"; changed.tags = ["priority"]
        try await service.saveWithAssets(changed, assets: [], replacing: original)
        let comparison = try await history.comparison(itemID: original.id, revisionID: initialID)
        #expect(comparison.difference.state == .available)
        #expect(comparison.difference.hunks.flatMap(\.lines).contains { $0.kind == .addition && $0.text == "old line" })
        let base = KnowledgeBase(name: "Moved"); try await service.saveBase(base)
        try await service.move(.item(original.id), toBase: base.id, folder: nil)
        let newID = try await history.restore(comparison)
        let restored = try #require(try await service.get(id: original.id))
        #expect(restored.content == original.content && restored.title == changed.title && restored.tags == changed.tags && restored.baseId == base.id)
        let version = try await history.revision(itemID: original.id, revisionID: newID)
        #expect(version.origin == "restore" && version.parentID != nil)
        #expect(try await history.revision(itemID: original.id, revisionID: initialID).item.content == original.content)
        await #expect(throws: KnowledgeImportError.conflict) { try await history.restore(comparison) }
    }

    @Test("Stale, cancelled and foreign-space comparisons cannot write or resurrect entries")
    func restoreBoundaries() async throws {
        let db = try database(), service = KnowledgeService(databaseQueue: db), history = KnowledgeHistoryService(service: service, space: .work)
        let original = KnowledgeItem(title: "Entry", content: "old")
        try await service.saveWithAssets(original, assets: [])
        let oldID = try #require(try await history.page(itemID: original.id).items.first?.id)
        var changed = original; changed.content = "new"
        try await service.saveWithAssets(changed, assets: [], replacing: original)
        let comparison = try await history.comparison(itemID: original.id, revisionID: oldID)
        let personal = KnowledgeHistoryService(service: service, space: .personal)
        await #expect(throws: KnowledgeImportError.permission) { try await personal.restore(comparison) }
        let another = KnowledgeHistoryService(service: KnowledgeService(databaseQueue: try database()), space: .work)
        await #expect(throws: KnowledgeImportError.permission) { try await another.restore(comparison) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await history.restore(comparison)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        var newer = changed; newer.content = "later user edit"
        try await service.updateContent(newer)
        await #expect(throws: KnowledgeImportError.conflict) { try await history.restore(comparison) }
        #expect(try await service.get(id: original.id)?.content == newer.content)
        try await service.delete(id: original.id)
        await #expect(throws: KnowledgeImportError.targetMissing) { try await history.restore(comparison) }
        #expect(try await service.get(id: original.id) == nil)
    }

    @Test("History summaries page across equal timestamps without truncating older versions")
    func historyPages() async throws {
        let db = try database(), service = KnowledgeService(databaseQueue: db), history = KnowledgeHistoryService(service: service, space: .work)
        var item = KnowledgeItem(title: "History", content: "0"); try await service.saveWithAssets(item, assets: [])
        for number in 1...24 {
            let before = item; item.content = String(number)
            try await service.saveWithAssets(item, assets: [], replacing: before)
        }
        try await db.write { db in try db.execute(sql: "UPDATE knowledge_revisions SET createdAt=?", arguments: [Date(timeIntervalSince1970: 1_000)]) }
        var cursor: KnowledgeRevisionCursor?, ids: [UUID] = []
        repeat {
            let page = try await history.page(itemID: item.id, after: cursor, limit: 4)
            ids += page.items.map(\.id); cursor = page.next
        } while cursor != nil
        #expect(ids.count == 25 && Set(ids).count == 25)
        #expect(try await history.revision(itemID: item.id, revisionID: #require(ids.last)).item.content == "0")
    }

    @Test("Original PDF selection validates frozen source bytes and cannot access application-private paths")
    func selectedOriginal() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("original.pdf"), bytes = NSMutableData()
        var bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let consumer = try #require(CGDataConsumer(data: bytes)), pdf = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        pdf.beginPDFPage(nil); pdf.endPDFPage(); pdf.beginPDFPage(nil); pdf.endPDFPage(); pdf.closePDF()
        try (bytes as Data).write(to: url)
        let service = KnowledgeService(databaseQueue: try database()), history = KnowledgeHistoryService(service: service, space: .work)
        let (item, revisionID) = try await ingest(.init(title: "PDF", blocks: [.init(text: "known", location: .init(page: 2))], parser: "pdf-test"), url: url, service: service)
        #expect(try await history.original(itemID: item.id, revisionID: revisionID, selectedURL: url).data == bytes as Data)
        let other = root.appendingPathComponent("other.pdf"); try Data("different bytes".utf8).write(to: other)
        await #expect(throws: KnowledgeImportError.changed) { try await history.original(itemID: item.id, revisionID: revisionID, selectedURL: other) }
        let privateURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgRoom/work/secret.pdf")
        await #expect(throws: KnowledgeImportError.permission) { try await history.original(itemID: item.id, revisionID: revisionID, selectedURL: privateURL) }
    }

    @Test("Restored historical evidence survives portable backup and rollback without replacing saved excerpts")
    func portableEvidence() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("data.txt"); try Data("source".utf8).write(to: url)
        let db = try database(), service = KnowledgeService(databaseQueue: db)
        let (item, oldID) = try await ingest(.init(title: "Policy", blocks: [.init(text: "quota 99", location: .init(page: 4))], parser: "pdf-test"), url: url, service: service)
        let result = try await KnowledgeSearchTool(service: service).execute(argumentsJSON: #"{"query":"quota"}"#)
        let citation = try #require(KnowledgeCitation.from(result: result).first)
        var changed = item; changed.content = "quota 120"
        try await service.saveWithAssets(changed, assets: [], replacing: item)
        let history = KnowledgeHistoryService(service: service, space: .work)
        _ = try await history.restore(try await history.comparison(itemID: item.id, revisionID: oldID))
        let archive = try await SpaceDatabaseBackupStore(queue: db, space: "work", noteCipher: .plaintext).export()
        let targetDB = try database(), targetService = KnowledgeService(databaseQueue: targetDB)
        let target = SpaceDatabaseBackupStore(queue: targetDB, space: "personal", noteCipher: .plaintext)
        let applied = try await target.apply(try await target.plan(archive, sourceSpace: "work"), willCommit: { _ in })
        try await target.verify(applied)
        #expect(try await KnowledgeHistoryService(service: targetService, space: .personal).evidenceRevision(for: citation).id == oldID)
        #expect(citation.excerpt == "quota 99")
        try await target.rollback(applied)
        await #expect(throws: KnowledgeImportError.targetMissing) { try await KnowledgeHistoryService(service: targetService, space: .personal).evidenceRevision(for: citation) }
        #expect(citation.excerpt == "quota 99")
    }

    @MainActor @Test("Region highlights use bottom-left source coordinates and a closed history view cannot restore")
    func uiBoundaries() async throws {
        let highlight = try #require(KnowledgeEvidenceImage.highlight([0.25, 0.2, 0.5, 0.1], in: CGSize(width: 200, height: 100)))
        #expect(abs(highlight.minX - 50) < 0.0001 && abs(highlight.minY - 70) < 0.0001 && abs(highlight.width - 100) < 0.0001 && abs(highlight.height - 10) < 0.0001)
        #expect(KnowledgeEvidenceImage.highlight([0, 0, -1, 0.5], in: CGSize(width: 200, height: 100)) == nil)
        let service = KnowledgeService(databaseQueue: try database()), history = KnowledgeHistoryService(service: service, space: .work)
        let context = MarkdownSourceContext.knowledgeHistory(service: history, itemID: UUID())
        #expect(throws: MarkdownResourceError.denied) { try context.resolveImage("https://example.com/image.png") }
        #expect(throws: (any Error).self) { try context.resolveImage("/private/tmp/unrelated.png") }
        let original = KnowledgeItem(title: "Closed", content: "old"); try await service.saveWithAssets(original, assets: [])
        let oldID = try #require(try await history.page(itemID: original.id).items.first?.id)
        var changed = original; changed.content = "new"; try await service.saveWithAssets(changed, assets: [], replacing: original)
        let model = KnowledgeHistoryModel(service: history, itemID: original.id)
        await model.select(oldID)
        let comparison = try #require(model.comparison)
        model.close()
        #expect(await model.restore(comparison) == false)
        #expect(try await service.get(id: original.id)?.content == "new")
    }

    @MainActor @Test("Native revision and cell-source sheets fit narrow and wide windows", .enabled(if: ProcessInfo.processInfo.environment["AGROOM_KNOWLEDGE_SNAPSHOT_DIR"] != nil))
    func nativeSheets() async throws {
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGROOM_KNOWLEDGE_SNAPSHOT_DIR"]))
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("planning.csv"); try Data("项目,额度\n首期,99".utf8).write(to: url)
        let service = KnowledgeService(databaseQueue: try database()), history = KnowledgeHistoryService(service: service, space: .work)
        let extraction = KnowledgeExtraction(title: "项目额度与阶段安排", blocks: [
            .init(kind: "tableRow", text: "quota 99", location: .init(sheet: "阶段计划", cellRange: "A2:B2"),
                  cells: [.init(reference: "A2", value: "首期交付"), .init(reference: "B2", value: "99")])
        ], parser: "delimited-table-v1")
        let (original, oldID) = try await ingest(extraction, url: url, service: service)
        let result = try await KnowledgeSearchTool(service: service).execute(argumentsJSON: #"{"query":"quota"}"#)
        let citation = try #require(KnowledgeCitation.from(result: result).first)
        var changed = original; changed.content = "quota 120\n后续额度以新方案为准。"; try await service.saveWithAssets(changed, assets: [], replacing: original)
        let summary = try #require(try await history.page(itemID: original.id).items.first { $0.id == oldID })
        let version = try await history.evidenceRevision(for: citation)
        for width in [720.0, 840.0] {
            let model = KnowledgeHistoryModel(service: history, itemID: original.id)
            await model.select(oldID)
            try await capture(KnowledgeRevisionSheet(model: model, summary: summary, onRestored: {}), width: width,
                to: output.appendingPathComponent("history-\(Int(width)).png"))
            try await capture(KnowledgeEvidenceSheet(citation: citation, version: version, service: history, isCurrentSpace: { true }), width: width,
                to: output.appendingPathComponent("evidence-\(Int(width)).png"))
        }
        let context = try #require(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.6, alpha: 1)); context.fill(CGRect(x: 80, y: 240, width: 560, height: 60))
        let image = try #require(context.makeImage()), bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil); #expect(CGImageDestinationFinalize(encoder))
        let asset = try KnowledgeAsset(contents: bytes as Data, name: "sample.png"), imageURL = root.appendingPathComponent("sample.png")
        try (bytes as Data).write(to: imageURL)
        var visual = KnowledgeExtraction(title: "图片来源区域", blocks: [
            .init(kind: "image", text: asset.markdown, location: .init(page: 1)),
            .init(kind: "ocr", text: "launch 2048", location: .init(page: 1, rectangle: [0.1, 0.6, 0.7, 0.15]))
        ], parser: "vision-image-v3")
        visual.pendingAssets = [asset]
        try await ingest(visual, url: imageURL, service: service)
        let imageResult = try await KnowledgeSearchTool(service: service).execute(argumentsJSON: #"{"query":"launch"}"#)
        let imageCitation = try #require(KnowledgeCitation.from(result: imageResult).first)
        let imageVersion = try await history.evidenceRevision(for: imageCitation)
        try await capture(KnowledgeEvidenceSheet(citation: imageCitation, version: imageVersion, service: history, isCurrentSpace: { true }), width: 720,
            to: output.appendingPathComponent("image-region.png"))
    }

    @MainActor private func capture<V: View>(_ view: V, width: Double, to url: URL) async throws {
        let hosting = NSHostingView(rootView: view.frame(width: width, height: 650).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 650), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = hosting
        defer { window.close(); window.contentView = nil }
        for _ in 0..<25 { hosting.layoutSubtreeIfNeeded(); window.displayIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(hosting.bounds.width == width && hosting.bounds.height == 650)
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let data = try #require(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url)
    }
}
