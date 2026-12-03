import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Knowledge images and structured table imports")
struct KnowledgeAssetTests {
    private func database(path: String? = nil) throws -> DatabaseQueue {
        let db = try path.map { try DatabaseQueue(path: $0) } ?? DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        return db
    }
    private func image(red: CGFloat = 0) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        let data = NSMutableData(), bitmap = try #require(context.makeImage())
        let output = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(output, bitmap, nil)
        #expect(CGImageDestinationFinalize(output))
        return data as Data
    }
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-assets-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Unsaved previews have no durable bytes; entry and space identities restrict image reads")
    func scopedImages() async throws {
        let work = KnowledgeService(databaseQueue: try database()), personal = KnowledgeService(databaseQueue: try database())
        let asset = try KnowledgeAsset(contents: image(), name: "diagram.png")
        let other = try KnowledgeAsset(contents: image(red: 1), name: "private.png")
        let item = KnowledgeItem(title: "Diagram", content: asset.markdown)
        #expect(try await work.assetReader(itemID: item.id, pending: [asset]).read("knowledge-asset://" + asset.id) == asset.contents)
        #expect(try await work.get(id: item.id) == nil)
        await #expect(throws: KnowledgeImportError.sourceMissing) { try await work.assetReader(itemID: item.id).read("knowledge-asset://" + asset.id) }
        try await work.saveWithAssets(item, assets: [asset])
        var privateItem = item; privateItem.content = other.markdown
        try await personal.saveWithAssets(privateItem, assets: [other])
        let loader = MarkdownImageLoader()
        #expect(try await loader.load("knowledge-asset://" + asset.id,
            context: MarkdownSourceContext(knowledgeAssets: work.assetReader(itemID: item.id))) == asset.contents)
        await #expect(throws: KnowledgeImportError.sourceMissing) { try await personal.assetReader(itemID: item.id).read("knowledge-asset://" + asset.id) }
        await #expect(throws: KnowledgeImportError.sourceMissing) { try await work.assetReader(itemID: UUID()).read("knowledge-asset://" + asset.id) }
        await #expect(throws: (any Error).self) { try await loader.load("knowledge-asset://" + asset.id, context: MarkdownSourceContext()) }
        #expect(KnowledgeAsset.identifier(in: "knowledge-asset://" + asset.id + "/../other") == nil)
        try await work.delete(id: item.id)
        await #expect(throws: KnowledgeImportError.sourceMissing) { try await work.assetReader(itemID: item.id).read("knowledge-asset://" + asset.id) }
        #expect(try await personal.get(id: item.id) != nil)
    }

    @Test("Edits preserve image history and reject stale forms without reversing folder moves")
    func revisionsAndConflicts() async throws {
        let db = try database(), service = KnowledgeService(databaseQueue: db)
        let asset = try KnowledgeAsset(contents: image(), name: "reference.png")
        let original = KnowledgeItem(title: "Before", content: asset.markdown)
        try await service.saveWithAssets(original, assets: [asset])
        let base = KnowledgeBase(name: "Library"); try await service.saveBase(base)
        try await service.move(.item(original.id), toBase: base.id, folder: nil)
        var edited = original; edited.title = "After"; edited.content = "New explanation"
        try await service.saveWithAssets(edited, assets: [], replacing: original)
        #expect(try await service.get(id: original.id)?.baseId == base.id)
        await #expect(throws: KnowledgeImportError.conflict) { try await service.saveWithAssets(original, assets: [], replacing: original) }
        let history = try await KnowledgeImportService(service: service, space: .work).revisions(itemID: original.id)
        #expect(history.map(\.item.content).contains(asset.markdown))
        #expect(history.first?.item.content == "New explanation")
        #expect(try await service.assetReader(itemID: original.id).read("knowledge-asset://" + asset.id) == asset.contents)
        try await service.delete(id: original.id)
        await #expect(throws: KnowledgeImportError.conflict) { try await service.saveWithAssets(edited, assets: [], replacing: original) }
    }

    @Test("Image limits roll back the whole entry, versions and all staged images")
    func atomicLimitFailure() async throws {
        let db = try database(), service = KnowledgeService(databaseQueue: db), png = try image()
        let assets = try (0..<5).map { index in
            try KnowledgeAsset(contents: png + Data(repeating: UInt8(index), count: 7 * 1024 * 1024), name: "\(index).png")
        }
        let item = KnowledgeItem(title: "Too many bytes", content: assets.map(\.markdown).joined(separator: "\n"))
        await #expect(throws: KnowledgeImportError.imageLimit) { try await service.saveWithAssets(item, assets: assets) }
        #expect(try await service.getAll().isEmpty)
        #expect(try await db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM knowledge_assets") } == 0)
        #expect(try await KnowledgeImportService(service: service, space: .work).revisions(itemID: item.id).isEmpty)
    }

    @Test("A picture with no text is importable, previewable and retained after its source disappears")
    func noTextImage() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let service = KnowledgeService(databaseQueue: try database()), imports = KnowledgeImportService(service: service, space: .work)
        let url = root.appendingPathComponent("picture.png"), png = try image()
        try png.write(to: url)
        let preview = try await imports.prepare(url: url)
        #expect(preview.extraction.warnings == ["imageWithoutText"])
        #expect(preview.extraction.pendingAssets.count == 1)
        #expect(try await service.getAll().isEmpty)
        let batch = try await imports.beginBatch(candidates: [preview.candidate], baseID: nil, folderID: nil, options: preview.options)
        _ = try await imports.commit(preview, decision: .save, batchID: batch.id, taskID: preview.id)
        try FileManager.default.removeItem(at: url)
        let saved = try #require(try await service.getAll().first), asset = try #require(preview.extraction.pendingAssets.first)
        #expect(try await service.assetReader(itemID: saved.id).read("knowledge-asset://" + asset.id) == png)
        let copy = root.appendingPathComponent("different-name.png"); try png.write(to: copy)
        #expect(try await imports.prepare(url: copy).disposition == .duplicate)
        let revision = try #require(try await imports.revisions(itemID: saved.id).first)
        #expect(!String(decoding: try JSONEncoder().encode(revision), as: UTF8.self).contains(png.base64EncodedString()))
    }

    @Test("Binary image backups validate digests, restore to a different space and roll back after reopening")
    func portableImages() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let source = try database(path: root.appendingPathComponent("work.sqlite").path)
        let service = KnowledgeService(databaseQueue: source), asset = try KnowledgeAsset(contents: image(), name: "saved.png")
        let item = KnowledgeItem(title: "Portable", content: asset.markdown)
        try await service.saveWithAssets(item, assets: [asset])
        let blobs = SpaceBackupBlobs(root: root.appendingPathComponent("blobs"))
        let archive = try await SpaceDatabaseBackupStore(queue: source, space: "work", blobs: blobs, noteCipher: .plaintext).export()
        let table = try #require(archive.tables.first { $0.name == "knowledge_assets" })
        let column = try #require(table.columns.firstIndex(of: "contents"))
        guard case .blobFile = table.rows[0][column] else { Issue.record("Image bytes must be stored as binary backup content"); return }
        let target = try database(path: root.appendingPathComponent("personal.sqlite").path)
        let store = SpaceDatabaseBackupStore(queue: target, space: "personal", blobs: blobs, noteCipher: .plaintext)
        var corrupt = archive
        let tableIndex = try #require(corrupt.tables.firstIndex { $0.name == "knowledge_assets" })
        let idIndex = try #require(table.columns.firstIndex(of: "id"))
        corrupt.tables[tableIndex].rows[0][idIndex] = .text(String(repeating: "0", count: 64))
        await #expect(throws: KnowledgeImportError.corrupt) { try await store.inspect(corrupt, sourceSpace: "work") }
        let plan = try await store.plan(archive, sourceSpace: "work")
        let applied = try await store.apply(plan, willCommit: { _ in })
        try await store.verify(applied)
        let reopened = try database(path: root.appendingPathComponent("personal.sqlite").path)
        #expect(try await KnowledgeService(databaseQueue: reopened).assetReader(itemID: item.id).read("knowledge-asset://" + asset.id) == asset.contents)
        try await store.rollback(applied)
        #expect(try await KnowledgeService(databaseQueue: target).getAll().isEmpty)
        #expect(try await target.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM knowledge_assets") } == 0)
        #expect(try await service.get(id: item.id) != nil)
    }

    @Test("Reselecting an older OCR-only image upgrades its parser and retains its original")
    func upgradeImageSource() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let db = try database(), service = KnowledgeService(databaseQueue: db)
        let url = root.appendingPathComponent("legacy.png"); try image().write(to: url)
        let legacy = KnowledgeImportService(service: service, space: .work, extract: { _, _ in
            .init(title: "Legacy", blocks: [.init(text: "Previously recognized text")], parser: "vision-image-v1")
        })
        let old = try await legacy.prepare(url: url)
        let batch = try await legacy.beginBatch(candidates: [old.candidate], baseID: nil, folderID: nil, options: old.options)
        _ = try await legacy.commit(old, decision: .save, batchID: batch.id, taskID: old.id)
        let current = KnowledgeImportService(service: service, space: .work)
        let updated = try await current.prepare(url: url)
        #expect(updated.disposition == .update && updated.extraction.pendingAssets.count == 1)
        let next = try await current.beginBatch(candidates: [updated.candidate], baseID: nil, folderID: nil, options: updated.options)
        _ = try await current.commit(updated, decision: .save, batchID: next.id, taskID: updated.id)
        let item = try #require(try await service.getAll().first), asset = try #require(updated.extraction.pendingAssets.first)
        #expect(try await service.assetReader(itemID: item.id).read("knowledge-asset://" + asset.id) == asset.contents)
        #expect(try await current.revisions(itemID: item.id).contains { $0.item.content == "Previously recognized text" })
    }

    @Test("CSV and TSV retain quoted multiline cells, coordinates and literal formulas")
    func tables() throws {
        let csv = try KnowledgeTableExtractor.extract("项目,说明,数量\r\n手机,\"包含,逗号和\"\"引号\"\"\n第二行\",=1+2\r\n", title: "Inventory", separator: ",")
        #expect(csv.blocks.count == 2)
        #expect(csv.blocks[1].cells?[1].value == "包含,逗号和\"引号\"\n第二行")
        #expect(csv.blocks[1].cells?[2].value == "=1+2" && csv.blocks[1].cells?[2].formula == nil)
        #expect(csv.blocks[1].location.cellRange == "A2:C2")
        #expect(csv.blocks[1].text.contains("数量") && csv.blocks[1].text.contains("=1+2"))
        let tsv = try KnowledgeTableExtractor.extract("name\tvalue\nitem\t\"two\tparts\"", title: "Data", separator: "\t")
        #expect(tsv.blocks[1].cells?[1].value == "two\tparts")
        #expect(throws: KnowledgeImportError.corrupt) { try KnowledgeTableExtractor.extract("a,b\nx,\"unclosed", title: "Bad", separator: ",") }
    }
}
