import AppKit
import Foundation
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import AgRoomCore
@testable import AgRoomUI

@MainActor
@Suite("Native DSL controls", .serialized, .appKitHost)
struct NativeAppControlsTests {
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
    private func change(_ app: NativeAppDefinition, id: String, update: (inout NativeAppDefinition.Node) -> Void) -> NativeAppDefinition {
        var copy = app
        func visit(_ node: inout NativeAppDefinition.Node) {
            if node.id == id { update(&node) }
            for index in (node.children ?? []).indices { visit(&node.children![index]) }
            for index in (node.contextMenu ?? []).indices { visit(&node.contextMenu![index]) }
        }
        visit(&copy.views)
        return copy
    }

    @Test("The gallery validates, survives schema pagination and prepares through the normal draft entry")
    func galleryAndGeneration() async throws {
        let app = try NativeAppTemplates.controls()
        #expect(app.manifest.dslVersion == 6)
        #expect(try NativeAppDefinition.decode(app.encoded()) == app)
        #expect(app.i18n.count == 7)
        let tool = NativeAppSchemaTool(space: .work, makeStore: { nil })
        for section in ["controls", "example"] {
            var full = "", offset = 0
            repeat {
                let args = try JSONSerialization.data(withJSONObject: ["section": section, "example": "controls", "offset": offset])
                let page = try await tool.execute(argumentsJSON: String(decoding: args, as: UTF8.self))
                let start = try #require(page.firstIndex(of: "\n"))
                let end = try #require(page.range(of: "\n[end of page]", options: .backwards)?.lowerBound)
                let content = String(page[page.index(after: start)..<end])
                full += content; offset += content.count
                if page[..<start].contains("next_offset=none") { break }
            } while offset < NativeAppDefinition.maximumBytes
            if section == "controls" { #expect(full == NativeAppGenerator.controlInstructions) }
            else { #expect(try NativeAppDefinition.decode(Data(full.utf8)) == app) }
        }
        // The no-script copy tests draft preparation without invoking a configured Python runtime.
        var local = app; local.scripts = nil; local.actions.removeValue(forKey: "generate")
        local = change(local, id: "generate") { $0.action = "show-dialog" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let drafts = NativeAppDraftStore(directoryURL: root, space: .work)
        let prepare = NativeAppPrepareTool(space: .work, makeStore: { nil }, publish: { definition, target in
            try await drafts.save(definition, updatingAppID: target)
        })
        let args = try JSONSerialization.data(withJSONObject: ["definition_json": String(decoding: local.encoded(), as: UTF8.self)])
        _ = try await prepare.execute(argumentsJSON: String(decoding: args, as: UTF8.self))
        #expect(try await drafts.catalog().drafts.first?.definition == local)
    }

    @Test("Closed versioned contracts reject invalid ranges, secret persistence, missing references and cyclic trees")
    func invalidDefinitions() throws {
        let app = try NativeAppTemplates.controls()
        for version in 1...5 {
            var old = app; old.manifest.dslVersion = version
            #expect(throws: NativeAppError.self) { try old.validate() }
        }
        let invalids = [
            change(app, id: "opacity") { $0.configuration?.maximum = 0 },
            change(app, id: "opacity") { $0.configuration?.step = -1 },
            change(app, id: "date") { $0.configuration?.timeZone = "invalid-zone" },
            change(app, id: "amount") { $0.configuration?.form = "unknown" },
            change(app, id: "rows-table") { $0.configuration?.columns?[0].key = "unknown" },
            change(app, id: "rows-chart") { $0.configuration?.yKey = "name" },
            change(app, id: "choice") { $0.onChange = "unknown" },
            change(app, id: "amount") { $0.configuration?.chartStyle = "line" }
        ]
        for invalid in invalids { #expect(throws: NativeAppError.self) { try invalid.validate() } }
        var invalid = app; invalid.state["secret"]?.persistent = true
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = app; invalid.state["folder"]?.persistent = true
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = app; invalid.state["items"]?.initial = .array([.object(["id": .string("a"), "name": .string("A"), "title": .string("A"), "value": .number(2), "parent": .string("a")])])
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = app; invalid.state["color"]?.initial = .string("#GG0000")
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        var value = NativeAppValue.string("leaf")
        for _ in 0..<10 { value = .array([value]) }
        #expect(!value.isBounded)
    }

    @Test("Deep layouts keep a bounded node representation and structured drafts cannot be mistaken for legacy editor envelopes")
    func depthAndDraftCompatibility() async throws {
        var app = try NativeAppTemplates.note()
        app.manifest.dslVersion = 6
        var view = NativeAppDefinition.Node(id: "leaf", type: .text, textKey: "name")
        for index in 0..<12 { view = .init(id: "group-\(index)", type: .groupBox, textKey: "name", children: [view]) }
        app.views = view
        for _ in 0..<10 { #expect(try NativeAppDefinition.decode(app.encoded()) == app) }
        let deep = app
        #expect(try await Task.detached { try NativeAppDefinition.decode(deep.encoded()) == deep }.value)
        var excessive = deep
        excessive.views = .init(id: "excessive", type: .vstack, children: [deep.views])
        let rejected = excessive
        let invalidBytes = try excessive.encoded()
        await #expect(throws: NativeAppError.self) { try await Task.detached { try rejected.validate() }.value }
        await #expect(throws: NativeAppError.self) { _ = try await Task.detached { try NativeAppDefinition.decode(invalidBytes) }.value }
        #expect(MemoryLayout<NativeAppDefinition.Node>.size < 512)
        let values: [String: NativeAppValue] = ["values": .object(["nested": .array([.number(2), .null])]), "editors": .object(["name": .string("data")])]
        let draft = NativeAppDraftState(values: values)
        let restored = try NativeAppDraftState.decode(draft.encoded())
        #expect(restored.values == values && restored.editors.isEmpty)
        let editor = NativeAppEditingContext(id: UUID(), collection: "notes", revision: 2)
        let envelope = NativeAppDraftState(values: ["title": .string("legacy")], editors: ["notes": editor])
        var raw = try #require(JSONSerialization.jsonObject(with: envelope.encoded()) as? [String: Any])
        raw.removeValue(forKey: "$format")
        let legacy = try NativeAppDraftState.decode(JSONSerialization.data(withJSONObject: raw))
        #expect(legacy.editors == ["notes": editor] && legacy.values["title"] == .string("legacy"))
        let flat = NativeAppDraftState(values: ["title": .string("flat")])
        #expect(try JSONDecoder().decode([String: String].self, from: flat.encoded()) == ["title": "flat"])
    }

    @Test("User callbacks debounce, local sequences run in preview, form constraints and suspension preserve state")
    func eventsAndValidation() async throws {
        var app = try NativeAppTemplates.calculator()
        app.manifest.dslVersion = 6
        app.state = ["name": .init(initial: .string(""), persistent: true), "changed": .init(initial: .bool(false), persistent: false),
                     "accepted": .init(initial: .bool(false), persistent: false)]
        var config = NativeAppControlConfiguration(); config.required = true; config.debounceMilliseconds = 20
        let field = NativeAppDefinition.Node(id: "name", type: .textField, textKey: "name", stateKey: "name", configuration: config, onChange: "changed")
        var buttonConfig = NativeAppControlConfiguration(); buttonConfig.form = "form"
        let button = NativeAppDefinition.Node(id: "submit", type: .button, textKey: "name", action: "accept", configuration: buttonConfig)
        app.views = .init(id: "root", type: .vstack, children: [.init(id: "form", type: .form, children: [field]), button])
        app.actions = [
            "changed": .init(type: .setState, stateKey: "changed", value: .init(literal: .bool(true))),
            "accept": .init(type: .setState, stateKey: "accepted", value: .init(literal: .bool(true))),
            "assign": .init(type: .setState, stateKey: "name", value: .init(literal: .string("automatic"))),
            "reset": .init(type: .setState, stateKey: "changed", value: .init(literal: .bool(false))),
            "local-sequence": .init(type: .sequence, steps: ["assign", "accept"])
        ]
        try app.validate()
        let model = NativeAppRuntime(definition: app, space: .work, preview: true)
        await model.activate()
        model.invoke("accept", node: button)
        #expect(model.values["accepted"] == .bool(false) && model.error != nil)
        model.userSetValue(.string("typed"), node: field)
        try await until { model.values["changed"] == .bool(true) }
        model.invoke("accept", node: button)
        #expect(model.values["accepted"] == .bool(true))
        model.perform("reset"); model.perform("local-sequence")
        try await Task.sleep(for: .milliseconds(60))
        #expect(model.values["changed"] == .bool(false) && model.values["name"] == .string("automatic"))
        model.userSetValue(.string("late"), node: field); model.suspend()
        try await Task.sleep(for: .milliseconds(60))
        #expect(model.values["changed"] == .bool(false) && model.pending == nil)
    }

    @Test("Structured edits are atomic, survive a compatible update and backup, and leave the other space isolated")
    func structuredPersistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try NativeAppTemplates.controls()
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("work/apps"), space: .work)
        let personal = NativeAppStore(directoryURL: root.appendingPathComponent("personal/apps"), space: .personal)
        try await store.install(app, replacing: nil); try await personal.install(app, replacing: nil)
        let model = NativeAppRuntime(definition: app, space: .work, store: store)
        await model.activate()
        let row = try #require(model.rows(for: "rows").first)
        model.editCell(source: "rows", row: row, column: "value", value: .number(42))
        #expect(model.rows(for: "rows").first?.fields["value"] == .number(42))
        let before = model.values
        model.editCell(source: "rows", row: row, column: "value", value: .string("invalid"))
        #expect(model.values == before && model.error != nil)
        #expect(await model.flush())
        let workspace = try #require(model.workspace)
        model.suspend()
        var update = app; update.manifest.version += 1
        let current = try await store.load(id: app.id)
        try await store.install(update, replacing: current.revision)
        let reopened = NativeAppRuntime(definition: update, space: .work, store: store)
        await reopened.activate()
        #expect(reopened.rows(for: "rows").first?.fields["value"] == .number(42))
        let backup = try await store.backup(id: app.id, space: .work)
        let target = NativeAppStore(directoryURL: root.appendingPathComponent("restored/apps"), space: .work)
        try await target.restore(backup, space: .work, replacing: nil)
        #expect(try await target.workspace(for: update).loadDraft(for: update).values["items"] == reopened.values["items"])
        #expect(try await personal.workspace(for: app).loadDraft(for: app).values.isEmpty)
        #expect(try await workspace.loadDraft(for: update).values["secret"] == nil)
        reopened.suspend()
    }

    @Test("Native table columns resize, sort and commit typed edits through the normal state source")
    func nativeTable() async throws {
        _ = NSApplication.shared
        let app = try NativeAppTemplates.controls()
        let node = try #require(app.allNodes.first { $0.id == "rows-table" })
        let model = NativeAppRuntime(definition: app, space: .work, preview: true)
        await model.activate()
        let host = NSHostingView(rootView: NativeAppDataTable(node: node, model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { model.suspend(); window.close() }
        func table(_ view: NSView) -> NSTableView? {
            (view as? NSTableView) ?? view.subviews.lazy.compactMap(table).first
        }
        try await until { host.layoutSubtreeIfNeeded(); return table(host) != nil }
        let native = try #require(table(host))
        #expect(native.numberOfRows == 2 && native.tableColumns.count == 3 && native.allowsColumnResizing)
        native.sortDescriptors = [NSSortDescriptor(key: "value", ascending: false)]
        native.dataSource?.tableView?(native, sortDescriptorsDidChange: [])
        let column = try #require(native.tableColumns.first { $0.identifier.rawValue == "value" })
        #expect((native.dataSource?.tableView?(native, objectValueFor: column, row: 0) as? NSNumber)?.doubleValue == 70)
        native.dataSource?.tableView?(native, setObjectValue: NSNumber(value: 91), for: column, row: 0)
        #expect(model.rows(for: "rows").first { $0.id == "second" }?.fields["value"] == .number(91))
    }

    @Test("Native split panes begin balanced and preserve user divider positions across state and view updates")
    func nativeSplit() async throws {
        _ = NSApplication.shared
        let app = try NativeAppTemplates.controls()
        let node = try #require(app.allNodes.first { $0.id == "rows-split" })
        let model = NativeAppRuntime(definition: app, space: .work, preview: true)
        await model.activate()
        let host = NSHostingView(rootView: NativeAppSplitView(node: node, model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { model.suspend(); window.close() }
        func find(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(find).first }
        try await until { host.layoutSubtreeIfNeeded(); return find(host)?.subviews.count == 2 }
        let split = try #require(find(host))
        split.layoutSubtreeIfNeeded()
        #expect(abs(split.subviews[0].frame.width - split.subviews[1].frame.width) < 2)
        split.setPosition(220, ofDividerAt: 0)
        let position = split.subviews[0].frame.width
        model.setValue(.string("Unrelated edit"), key: "note")
        host.rootView = NativeAppSplitView(node: node, model: model)
        try await Task.sleep(for: .milliseconds(60)); host.layoutSubtreeIfNeeded()
        #expect(abs(split.subviews[0].frame.width - position) < 2)
        #expect(split.subviews.allSatisfy { $0.frame.width > 100 && $0.frame.height > 0 })
    }
}

extension NativeAppControlsTests {
    @Test("Null bindings survive JSON and tree searches retain ancestors without accepting malformed row metadata")
    func structuredContracts() async throws {
        let binding = NativeAppDefinition.Binding(literal: .null)
        #expect(try JSONDecoder().decode(NativeAppDefinition.Binding.self, from: JSONEncoder().encode(binding)) == binding)
        let app = try NativeAppTemplates.controls()
        let source = try #require(app.dataSources["rows"])
        let table = try NativeAppStructuredData.table(try #require(app.state["items"]?.initial), columns: source.columns ?? [:])
        let filtered = try NativeAppStructuredData.includingAncestors(in: table, matching: ["second"], parentKey: "parent")
        #expect(filtered.map(\.id) == ["first", "second"])
        let bad = NativeAppValue.array([.object(["id": .string("row"), "title": .number(2)])])
        #expect(throws: NativeAppError.self) { _ = try NativeAppStructuredData.table(bad, columns: [:]) }
        let value = NativeAppValue.array([.object(["id": .string("row")])])
        let edited = try NativeAppStructuredData.editing(value, rowID: "row", column: "title", replacement: .string("New"))
        #expect(try NativeAppStructuredData.table(edited, columns: [:]).rows.first?.title == "New")
        for id in ["amount", "rows-chart"] {
            let invalid = change(app, id: id) { $0.onSelect = "show-dialog" }
            #expect(throws: NativeAppError.self) { try invalid.validate() }
        }
        var invalid = app; invalid.dataSources["rows"]?.columns?["id"] = .number
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        invalid = app; invalid.state["date"]?.initial = .number(Double.greatestFiniteMagnitude)
        #expect(throws: NativeAppError.self) { try invalid.validate() }
        let model = NativeAppRuntime(definition: app, space: .work, preview: true)
        await model.activate()
        model.setValue(.string("private"), key: "secret")
        model.perform("show-dialog"); #expect(model.hasPresentedDialog)
        model.perform("show-popover")
        #expect(model.values["dialog"] == .bool(false) && model.values["popover"] == .bool(true))
        model.suspend()
        #expect(model.values["secret"] == .string("") && !model.hasPresentedDialog)
    }

    @Test("Batch Python inputs preserve selected order and frozen bytes while rejecting unavailable and other-space files")
    func fileGroupSnapshots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try NativeAppTemplates.controls()
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("work/apps"), space: .work)
        try await store.install(app, replacing: nil)
        let workspace = try await store.workspace(for: app)
        let first = UUID(), second = UUID()
        try await workspace.saveFile(id: first, name: "first.txt", data: Data("one".utf8))
        try await workspace.saveFile(id: second, name: "second.txt", data: Data("two".utf8))
        let frozen = try await workspace.scriptInputs(values: ["rows": try #require(app.state["items"]?.initial)], records: [:], files: [:], fileGroups: ["batch": [second, first]])
        let payload = try JSONDecoder().decode(NativeAppScriptInputs.Payload.self, from: frozen.payload)
        let keys = try #require(payload.fileGroups?["batch"])
        #expect(keys.count == 2 && keys.allSatisfy(NativeAppDefinition.validID))
        #expect(payload.files[keys[0]]?.name == "second.txt" && payload.files[keys[1]]?.name == "first.txt")
        let file = try #require(try await workspace.files().first { $0.id == second })
        try await workspace.deleteFile(file)
        #expect(frozen.files[keys[0]] == Data("two".utf8))
        await #expect(throws: NativeAppError.self) {
            _ = try await workspace.scriptInputs(values: [:], records: [:], files: [:], fileGroups: ["batch": [second]])
        }
        await #expect(throws: NativeAppError.self) {
            _ = try await workspace.scriptInputs(values: [:], records: [:], files: [:], fileGroups: ["batch": [first, first]])
        }
        let other = NativeAppStore(directoryURL: root.appendingPathComponent("personal/apps"), space: .personal)
        try await other.install(app, replacing: nil)
        let personal = try await other.workspace(for: app)
        await #expect(throws: NativeAppError.self) {
            _ = try await personal.scriptInputs(values: [:], records: [:], files: [:], fileGroups: ["batch": [first]])
        }
    }

    @Test("Typed record cell edits use confirmation and revision checks without replacing unrelated record fields")
    func recordCellEditing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try NativeAppTemplates.note(); app.manifest.dslVersion = 6
        app.dataSources["notes"]?.columns = ["score": .number, "flag": .bool]
        app.views = .init(id: "table", type: .table, source: "notes")
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("apps"), space: .work)
        try await store.install(app, replacing: nil)
        let workspace = try await store.workspace(for: app), id = UUID()
        try await workspace.saveRecord(id: id, collection: "notes", title: "Record", content: "Body", fields: ["score": .number(1), "flag": .bool(true)], replacing: nil)
        let model = NativeAppRuntime(definition: app, space: .work, store: store)
        await model.activate()
        defer { model.suspend() }
        try await until { !model.rows(for: "notes").isEmpty }
        let row = try #require(model.rows(for: "notes").first)
        model.editCell(source: "notes", row: row, column: "score", value: .number(2))
        try await until { model.pending != nil || !model.isBusy }
        model.decide(try #require(model.pending), approved: false)
        try await until { !model.isBusy }
        #expect(try await workspace.record(id: id).fields["score"] == .number(1))
        model.editCell(source: "notes", row: row, column: "score", value: .number(2))
        try await until { model.pending != nil || !model.isBusy }
        let stale = try #require(model.pending)
        try await workspace.saveRecord(id: id, collection: "notes", title: "Other writer", content: "Body", fields: ["score": .number(3), "flag": .bool(true)], replacing: 1)
        model.decide(stale, approved: true)
        try await until { !model.isBusy }
        let afterRace = try await workspace.record(id: id)
        #expect(model.error != nil && afterRace.fields["score"] == .number(3))
        let fresh = HostDataRow(id: id.uuidString, title: "Other writer", content: "Body", fields: ["score": .number(3), "flag": .bool(true)])
        model.editCell(source: "notes", row: fresh, column: "score", value: .number(4))
        try await until { model.pending != nil || !model.isBusy }
        model.decide(try #require(model.pending), approved: true)
        try await until { !model.isBusy }
        let saved = try await workspace.record(id: id)
        #expect(saved.title == "Other writer" && saved.fields["score"] == .number(4) && saved.fields["flag"] == .bool(true))
    }

    @Test("Local HTML preview disables page scripts and rejects external navigation")
    func inertHTMLPreview() async throws {
        _ = NSApplication.shared
        let html = "<title>dsl-local</title><script>document.title='executed'</script><p>Preview</p><a href='https://example.invalid/'>link</a>"
        let host = NSHostingView(rootView: NativeAppWebPreview(content: html, html: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        func find(_ view: NSView) -> WKWebView? { (view as? WKWebView) ?? view.subviews.lazy.compactMap(find).first }
        try await until { host.layoutSubtreeIfNeeded(); return find(host)?.title == "dsl-local" }
        let web = try #require(find(host))
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript && !web.configuration.websiteDataStore.isPersistent)
        _ = try await web.evaluateJavaScript("document.querySelector('a').click(); 0")
        try await Task.sleep(for: .milliseconds(100))
        #expect(web.url?.absoluteString == "about:blank" && web.title == "dsl-local")
    }

    @Test("Signed controls gallery consumes frozen batch attachments and publishes valid image and PDF artifacts",
          .enabled(if: ProcessInfo.processInfo.environment["AGROOM_TEST_SANDBOX_APP"] != nil))
    func signedGallery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var app = try NativeAppTemplates.controls()
        app.actions["generate"]?.fileInputs = ["attachments": .init(state: "files")]
        let source = try #require(app.scripts?["preview"]?.source)
        app.scripts?["preview"]?.source = source.replacingOccurrences(of: "    output =", with: "    assert len(context['fileGroups']['attachments']) == 1\n    assert Path(context['fileGroups']['attachments'][0]['path']).read_text() == 'frozen'\n    output =")
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("apps"), space: .work)
        try await store.install(app, replacing: nil)
        let workspace = try await store.workspace(for: app), id = UUID()
        try await workspace.saveFile(id: id, name: "sample.txt", data: Data("frozen".utf8))
        let executor = try ScriptAppSandboxTests().makeExecutor(root: root.appendingPathComponent("runs"))
        let model = NativeAppRuntime(definition: app, space: .work, store: store, scriptService: NativeAppScriptService(workspace: workspace, executor: executor))
        await model.activate(); defer { model.suspend() }
        model.setValue(.array([.string(id.uuidString)]), key: "files")
        model.perform("generate")
        try await until { model.pending != nil || !model.isBusy }
        let command = try #require(model.pending)
        let file = try #require(try await workspace.files().first)
        try await workspace.deleteFile(file)
        model.decide(command, approved: true)
        for _ in 0..<600 where model.isBusy { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.error == nil, "\(model.error ?? "")")
        #expect(model.values["ready"] == .bool(true))
        let image = try #require(model.scriptArtifacts.first { $0.name == "preview.png" })
        let pdf = try #require(model.scriptArtifacts.first { $0.name == "report.pdf" })
        #expect(NSImage(data: image.data)?.size == NSSize(width: 320, height: 160))
        #expect(PDFDocument(data: pdf.data)?.pageCount == 1)
        model.perform("save-image")
        try await until { model.pending != nil || !model.isBusy }
        model.decide(try #require(model.pending), approved: true)
        try await until { !model.isBusy }
        #expect(try await model.mediaBytes(reference: "artifact:preview.png") == image.data)
        #expect(try await workspace.files().first?.name == "preview.png")
    }

    @Test("Batch imports and exports require captured approval, reject collisions and changed targets, and remain installation-bound")
    func batchFilesAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("work/apps"), space: .work)
        let app = try NativeAppTemplates.controls()
        try await store.install(app, replacing: nil)
        let workspace = try await store.workspace(for: app)
        let files = [NativeAppFileImport(name: "a.txt", data: Data("A".utf8)), NativeAppFileImport(name: "b.txt", data: Data("B".utf8))]
        let denied = try workspace.makeImportFilesCommand(space: .work, files: files)
        _ = try await denied.0.executeCommand(denied.1)
        #expect(try await workspace.files().isEmpty)
        _ = try await denied.0.resume(.confirmed(approvalID: #require(denied.0.pendingApprovalID), approved: false, alwaysAllow: false, persistRule: false))
        #expect(try await workspace.files().isEmpty)
        let imported = try workspace.makeImportFilesCommand(space: .work, files: files)
        _ = try await imported.0.executeCommand(imported.1)
        _ = try await imported.0.resume(.confirmed(approvalID: #require(imported.0.pendingApprovalID), approved: true, alwaysAllow: false, persistRule: false))
        #expect(try await workspace.files().count == 2)
        #expect(throws: NativeAppError.self) { try workspace.makeImportFilesCommand(space: .personal, files: files) }
        let collision = try workspace.makeImportFilesCommand(space: .work, files: [files[0], .init(name: "c.txt", data: Data("C".utf8))])
        _ = try await collision.0.executeCommand(collision.1)
        _ = try await collision.0.resume(.confirmed(approvalID: #require(collision.0.pendingApprovalID), approved: true, alwaysAllow: false, persistRule: false))
        #expect(try await workspace.files().count == 2)

        let destination = root.appendingPathComponent("export.txt")
        let command = try await workspace.makeExportFileCommand(space: .work, data: files[0].data, destination: destination)
        _ = try await command.0.executeCommand(command.1)
        try Data("another writer".utf8).write(to: destination)
        _ = try await command.0.resume(.confirmed(approvalID: #require(command.0.pendingApprovalID), approved: true, alwaysAllow: false, persistRule: false))
        #expect(try Data(contentsOf: destination) == Data("another writer".utf8))
        let fresh = try await workspace.makeExportFileCommand(space: .work, data: files[0].data, destination: destination)
        _ = try await fresh.0.executeCommand(fresh.1)
        _ = try await fresh.0.resume(.confirmed(approvalID: #require(fresh.0.pendingApprovalID), approved: true, alwaysAllow: false, persistRule: false))
        #expect(try Data(contentsOf: destination) == files[0].data)
        await #expect(throws: NativeAppError.self) {
            _ = try await workspace.makeExportFileCommand(space: .work, data: files[0].data, destination: root.appendingPathComponent("personal/apps/private.txt"))
        }
    }
}
