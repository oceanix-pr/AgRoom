import AppKit
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import AgRoomCore
@testable import AgRoomUI

@MainActor
@Suite("Native app photo input", .serialized, .appKitHost)
struct NativeAppImagePickerTests {
    private func legacyApp() throws -> NativeAppDefinition {
        try NativeAppDefinition.decode(Data(#"""
        {"manifest":{"id":"photo-text-watermark","version":3,"dslVersion":2,"nameKey":"name","summaryKey":"name","icon":"photo"},
         "i18n":{"en":{"name":"Watermark","photo":"Photo","font":"Font"},
                 "zh-Hans":{"name":"水印","photo":"照片","font":"字体"},"zh-Hant":{"name":"浮水印","photo":"照片","font":"字體"}},
         "state":{"photo":{"initial":"","persistent":true},"font":{"initial":"","persistent":true},"caption":{"initial":"","persistent":true}},
         "dataSources":{},"actions":{},
         "views":{"id":"form","type":"vstack","children":[{"id":"photo","type":"filePicker","textKey":"photo","stateKey":"photo"},
                                                          {"id":"font","type":"filePicker","textKey":"font","stateKey":"font"}]}}
        """#.utf8))
    }

    private func upgrade(_ app: NativeAppDefinition) -> NativeAppDefinition {
        var update = app
        update.manifest.version += 1
        update.manifest.dslVersion = 5
        update.views.children?[0].type = .imagePicker
        return update
    }

    private func photo(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setStrokeColor(CGColor(red: 0.9, green: 0.7, blue: 0.3, alpha: 1))
        context.setLineWidth(20)
        context.stroke(CGRect(x: 10, y: 10, width: width - 20, height: height - 20))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    private func snapshot(_ host: NSView, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["AGROOM_NATIVE_APP_SNAPSHOT_DIR"] else { return }
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(size: host.bounds.size)
        image.lockFocus()
        NSColor.windowBackgroundColor.setFill()
        host.bounds.fill()
        if let cgImage = bitmap.cgImage {
            NSImage(cgImage: cgImage, size: host.bounds.size)
                .draw(in: host.bounds, from: .zero, operation: .sourceOver, fraction: 1)
        }
        image.unlockFocus()
        let tiff = try #require(image.tiffRepresentation)
        let data = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    @Test("The schema advertises a versioned photo input and preserves existing script and font bindings")
    func generatedContract() async throws {
        let schema = NativeAppSchemaTool(space: .work, makeStore: { nil })
        #expect(try await schema.execute(argumentsJSON: "{}").contains("imagePicker"))
        #expect(try await schema.execute(argumentsJSON: #"{"section":"python"}"#).contains("imagePicker"))
        var old = try legacyApp()
        old.scripts = ["stamp": .init(source: "def main(inputs, context):\n    return {}", inputTypes: [:], outputTypes: [:])]
        old.actions["stamp"] = .init(type: .runPython, script: "stamp", inputs: [:], resultBindings: [:],
                                    fileInputs: ["photo": .init(state: "photo"), "font": .init(state: "font")])
        try old.validate()
        let update = upgrade(old)
        #expect(try NativeAppGenerator.validateOutput(String(decoding: update.encoded(), as: UTF8.self), updating: old) == update)
        #expect(update.actions == old.actions && update.views.children?[1] == old.views.children?[1])
        for version in 1...4 {
            var invalid = update; invalid.manifest.dslVersion = version
            #expect(throws: NativeAppError.self) { try invalid.validate() }
        }
        var invalid = update; invalid.state["photo"]?.initial = .bool(false)
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = update; invalid.state["photo"]?.initial = .string("/outside/photo.jpg")
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = update; invalid.views.children?[0].action = "stamp"
        #expect(throws: NativeAppError.self) { try invalid.validate() }
    }

    @Test("Preparing and installing an upgrade preserves attachments and drafts; replacement binds only confirmed original bytes")
    func updateAndReplace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("work/apps"), space: .work)
        let drafts = NativeAppDraftStore(directoryURL: root.appendingPathComponent("work/drafts"), space: .work)
        let old = try legacyApp()
        try await store.install(old, replacing: nil)
        let workspace = try await store.workspace(for: old)
        let oldPhoto = UUID(), font = UUID(), record = UUID()
        try await workspace.saveFile(id: oldPhoto, name: "old.jpg", data: photo(width: 60, height: 90))
        try await workspace.saveFile(id: font, name: "old.ttf", data: Data("font".utf8))
        try await workspace.saveRecord(id: record, collection: "presets", title: "Stamp", content: "Saved", replacing: nil)
        let saved: [String: NativeAppValue] = ["photo": .string(oldPhoto.uuidString), "font": .string(font.uuidString), "caption": .string("Saved")]
        try await store.saveState(saved, for: old)

        let schema = NativeAppSchemaTool(space: .work, makeStore: { store })
        let current = try await schema.execute(argumentsJSON: #"{"section":"current","app_id":"photo-text-watermark"}"#)
        let payload = current.split(separator: "\n").dropFirst().dropLast().joined(separator: "\n")
        let update = upgrade(try NativeAppDefinition.decode(Data(payload.utf8)))
        let prepare = NativeAppPrepareTool(space: .work, makeStore: { store }, publish: { definition, id in
            try await drafts.save(definition, updatingAppID: id)
        })
        let arguments = try JSONSerialization.data(withJSONObject: ["definition_json": String(decoding: update.encoded(), as: UTF8.self), "app_id": old.id])
        _ = try await prepare.execute(argumentsJSON: String(decoding: arguments, as: UTF8.self))
        let draft = try #require(try await drafts.catalog().drafts.first)
        #expect(draft.updatingAppID == old.id && draft.definition == update)
        #expect(try await store.load(id: old.id).definition == old)
        let installation = NativeAppInstallation(definition: draft.definition, store: store)
        await installation.load()
        let snapshot = try await installation.confirmInstallation()
        let model = NativeAppRuntime(definition: snapshot.definition, space: .work, store: store)
        await model.activate()
        defer { model.suspend() }
        #expect(model.values == saved)
        #expect(try await workspace.record(id: record).content == "Saved")
        let local = root.appendingPathComponent("replacement.jpg")
        let original = try photo(width: 160, height: 80)
        try original.write(to: local)
        model.selectImage(from: local, stateKey: "photo")
        try await until { model.pending != nil || !model.isBusy }
        #expect(model.values == saved)
        #expect(try await workspace.files().count == 2)
        let denied = try #require(model.pending)
        model.decide(denied, approved: false)
        try await until { !model.isBusy }
        #expect(model.values == saved)
        #expect(try await workspace.files().count == 2)

        model.selectImage(from: local, stateKey: "photo")
        try await until { model.pending != nil || !model.isBusy }
        let approved = try #require(model.pending)
        try Data("changed after selection".utf8).write(to: local)
        model.decide(approved, approved: true)
        try await until { !model.isBusy }
        let selected = try #require(UUID(uuidString: model.values["photo"]?.string ?? ""))
        #expect(selected != oldPhoto && model.values["font"] == saved["font"])
        #expect(try await workspace.scriptInputs(values: [:], records: [:], files: ["photo": selected]).files["photo"] == original)
        #expect(await model.flush())
        let reopened = NativeAppRuntime(definition: update, space: .work, store: store)
        await reopened.activate()
        defer { reopened.suspend() }
        #expect(reopened.values["photo"] == .string(selected.uuidString))
        reopened.selectImage(from: local, stateKey: "photo")
        try await until { !reopened.isBusy }
        #expect(reopened.error == L.string("apps.image.unreadable") && reopened.values["photo"] == .string(selected.uuidString))
        reopened.setValue(.string(""), key: "photo")
        #expect(await reopened.flush())
        #expect(try await workspace.loadDraft(for: update).values["photo"] == .string(""))
        #expect(try await workspace.files().count == 3)

        try original.write(to: local)
        reopened.selectImage(from: local, stateKey: "photo")
        try await until { reopened.pending != nil || !reopened.isBusy }
        let stale = try #require(reopened.pending)
        reopened.suspend(); await reopened.activate()
        reopened.decide(stale, approved: true)
        #expect(reopened.values["photo"] == .string(""))
        #expect(try await workspace.files().count == 3)
    }

    @Test("Preview fits a rotated photo, zooms without changing state, and discards selections without storage")
    func previewAndZoom() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try photo(width: 3200, height: 800, orientation: 6).write(to: url)
        let model = NativeAppRuntime(definition: upgrade(try legacyApp()), space: .personal, preview: true)
        await model.activate()
        _ = NSApplication.shared
        let host = NSHostingView(rootView: NativeAppRenderer(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { model.suspend(); window.close() }
        func canvas(in view: NSView) -> ImageZoomScrollView? {
            if let scroll = view as? ImageZoomScrollView { return scroll }
            return view.subviews.lazy.compactMap { canvas(in: $0) }.first
        }
        host.layoutSubtreeIfNeeded()
        #expect(canvas(in: host) == nil && model.values["photo"] == .string(""))
        try snapshot(host, name: "photo-empty")
        model.selectImage(from: url, stateKey: "photo")
        try await until { !model.isBusy }
        let id = try #require(UUID(uuidString: model.values["photo"]?.string ?? ""))
        let sample = try #require(model.previewImages[id])
        #expect(sample.image.size == CGSize(width: 512, height: 2048))
        try await until { host.layoutSubtreeIfNeeded(); return canvas(in: host)?.contentView.bounds.height ?? 0 > 0 }
        let scroll = try #require(canvas(in: host))
        let image = try #require(scroll.documentView?.subviews.first as? NSImageView)
        #expect(image.frame.width > 0 && image.frame.width <= scroll.contentView.bounds.width)
        #expect(image.frame.height <= scroll.contentView.bounds.height + 1)
        #expect(abs(image.frame.height / image.frame.width - 4) < 0.01)
        try snapshot(host, name: "photo-fit")
        scroll.onZoom?(1)
        try await until { host.layoutSubtreeIfNeeded(); return image.frame.height == sample.image.size.height }
        #expect(model.values["photo"] == .string(id.uuidString))
        try snapshot(host, name: "photo-zoom")
        #expect(model.workspace == nil && model.pending == nil && !model.isDirty)
        model.setValue(.string(""), key: "photo")
        try await until { host.layoutSubtreeIfNeeded(); return canvas(in: host) == nil }
        #expect(model.previewImages.isEmpty && !model.isDirty)
        model.selectImage(from: url, stateKey: "photo")
        try await until { !model.isBusy }
        model.suspend()
        #expect(model.previewImages.isEmpty && model.values["photo"] == .string(""))
    }

    @Test("Image validation rejects bad bytes and linked selections; stored IDs remain app and space scoped")
    func decodingAndIsolation() async throws {
        await #expect(throws: NativeAppImageError.self) { _ = try await NativeAppImageDecoder.shared.thumbnail(Data("not an image".utf8)) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("photo.jpg"), link = root.appendingPathComponent("link.jpg")
        try photo(width: 80, height: 120).write(to: url)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        await #expect(throws: NativeAppImageError.self) { _ = try await NativeAppImageDecoder.shared.readSelection(link) }

        let app = upgrade(try legacyApp())
        let work = NativeAppStore(directoryURL: root.appendingPathComponent("work/apps"), space: .work)
        let personal = NativeAppStore(directoryURL: root.appendingPathComponent("personal/apps"), space: .personal)
        try await work.install(app, replacing: nil); try await personal.install(app, replacing: nil)
        let model = NativeAppRuntime(definition: app, space: .work, store: work)
        await model.activate()
        defer { model.suspend() }
        model.selectImage(from: url, stateKey: "photo")
        try await until { model.pending != nil || !model.isBusy }
        model.decide(try #require(model.pending), approved: true)
        try await until { !model.isBusy }
        #expect(await model.flush())
        let id = try #require(UUID(uuidString: model.values["photo"]?.string ?? ""))
        let other = try await personal.workspace(for: app)
        await #expect(throws: NativeAppError.self) { _ = try await other.fileData(id: id) }
        var neighbor = app; neighbor.manifest.id = "neighbor"
        try await work.install(neighbor, replacing: nil)
        let neighboring = try await work.workspace(for: neighbor)
        await #expect(throws: NativeAppError.self) { _ = try await neighboring.fileData(id: id) }

        let backup = try await work.backup(id: app.id, space: .work)
        let restored = NativeAppStore(directoryURL: root.appendingPathComponent("restored/apps"), space: .work)
        try await restored.restore(backup, space: .work, replacing: nil)
        let workspace = try await restored.workspace(for: app)
        #expect(try await workspace.loadDraft(for: app).values["photo"] == .string(id.uuidString))
        #expect(try await workspace.fileData(id: id) == Data(contentsOf: url))
    }
}
