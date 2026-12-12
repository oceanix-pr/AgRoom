import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@MainActor @Suite("Advanced native DSL", .serialized, .appKitHost)
struct NativeAppAdvancedTests {
    private func changed(_ app: NativeAppDefinition, node id: String, _ update: (inout NativeAppDefinition.Node) -> Void) -> NativeAppDefinition {
        var app = app
        func visit(_ node: inout NativeAppDefinition.Node) {
            if node.id == id { update(&node) }
            for index in (node.children ?? []).indices { visit(&node.children![index]) }
        }
        visit(&app.views); return app
    }
    private func node(_ id: String, _ app: NativeAppDefinition) throws -> NativeAppDefinition.Node { try #require(app.allNodes.first { $0.id == id }) }
    private func action(_ json: String) throws -> NativeAppDefinition.Action { try JSONDecoder().decode(NativeAppDefinition.Action.self, from: Data(json.utf8)) }
    private func binding(_ json: String) throws -> NativeAppDefinition.Binding { try JSONDecoder().decode(NativeAppDefinition.Binding.self, from: Data(json.utf8)) }

    @Test("The complete workbench, schema and preparation retain every translated contract")
    func templateAndSchema() async throws {
        let app = try NativeAppTemplates.workbench()
        #expect(app.manifest.dslVersion == 7)
        #expect(try NativeAppDefinition.decode(app.encoded()) == app)
        #expect(app.i18n.count == 7)
        #expect(Set(app.i18n.values.map { Set($0.keys) }).count == 1)
        let tool = NativeAppSchemaTool(space: .personal, makeStore: { nil })
        for section in ["advanced", "example"] {
            var full = "", offset = 0
            while true {
                let data = try JSONSerialization.data(withJSONObject: ["section": section, "example": "workbench", "offset": offset])
                let response = try await tool.execute(argumentsJSON: String(decoding: data, as: UTF8.self))
                let start = try #require(response.firstIndex(of: "\n")), end = try #require(response.range(of: "\n[end of page]", options: .backwards)?.lowerBound)
                let content = String(response[response.index(after: start)..<end]); full += content; offset += content.count
                if response[..<start].contains("next_offset=none") { break }
                #expect(offset < NativeAppDefinition.maximumBytes)
            }
            if section == "advanced" { #expect(full == NativeAppGenerator.advancedInstructions) }
            else { #expect(try NativeAppDefinition.decode(Data(full.utf8)) == app) }
        }
        for version in 1...6 { var old = app; old.manifest.dslVersion = version; #expect(throws: NativeAppError.self) { try old.validate() } }
    }

    @Test("Nested edits and typed expressions see prior mutations and fail atomically")
    func expressionsAndMutations() async throws {
        var app = try NativeAppTemplates.workbench()
        app.actions["computed"] = try action(#"{"type":"updateState","advanced":{"mutations":[{"operation":"set","stateKey":"workspace","path":["title"],"value":{"literal":"changed"}},{"operation":"set","stateKey":"tags","value":{"expression":{"operation":"array","arguments":[{"state":"workspace","path":["title"]}]}}}]}}"#)
        app.actions["invalid"] = try action(#"{"type":"updateState","advanced":{"mutations":[{"operation":"set","stateKey":"workspace","path":["title"],"value":{"literal":"must roll back"}},{"operation":"set","stateKey":"rating","value":{"literal":999}}]}}"#)
        app.actions["branch"] = try action(#"{"type":"branch","advanced":{"condition":{"operation":"all","conditions":[{"binding":{"state":"rating"},"operation":"greaterOrEqual","value":{"literal":3}},{"binding":{"state":"tags"},"operation":"isNotEmpty"}]},"then":["computed"],"otherwise":["back"]}}"#)
        try app.validate()
        let model = NativeAppRuntime(definition: app, space: .personal, preview: true); await model.activate(); defer { model.suspend() }
        let input = try node("nested-title", app)
        model.setValue(.string("data-page"), key: "page")
        model.userSetValue(.string("Nested"), node: input)
        #expect(model.values["workspace"]?.object?["title"] == .string("Nested"))
        #expect(model.rows(for: "rows").count == 1)
        model.perform("branch")
        #expect(model.values["tags"] == .array([.string("changed")]))
        let before = model.values; model.perform("invalid")
        #expect(model.values == before); #expect(model.error != nil)
        var invalidLeaf = before
        invalidLeaf["workspace"] = try before["workspace"]?.setting(["title"], to: .number(1))
        #expect(throws: NativeAppError.self) { try app.validateRuntimeState(invalidLeaf) }
        invalidLeaf["workspace"] = try before["workspace"]?.setting(["title"], to: nil)
        #expect(throws: NativeAppError.self) { try app.validateRuntimeState(invalidLeaf) }
        let dynamic = try binding(#"{"state":"dialog-result","path":["missing"],"fallback":12}"#)
        #expect(try app.type(of: dynamic) == .number); #expect(model.resolve(dynamic) == .number(12))
        let lazy = try binding(#"{"expression":{"operation":"choose","arguments":[{"literal":true},{"literal":5},{"expression":{"operation":"divide","arguments":[{"literal":1},{"literal":0}]}}]}}"#)
        #expect(try app.type(of: lazy) == .number); #expect(model.resolve(lazy) == .number(5))
        #expect(try NativeAppValue.object(["a": .array([.number(1), .number(2)])]).setting(["a", "0"], to: nil) == .object(["a": .array([.number(2)])]))
    }

    @Test("Dialog cancellation restores fields, persistence and undo history; commit returns an object")
    func dialogTransactions() async throws {
        let app = try NativeAppTemplates.workbench(), wizard = try node("wizard", app), title = try node("wizard-title", app)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NativeAppStore(directoryURL: root.appendingPathComponent("apps"), space: .personal)
        try await store.install(app, replacing: nil)
        let model = NativeAppRuntime(definition: app, space: .personal, store: store); await model.activate(); defer { model.suspend() }
        let original = model.values["workspace"]
        model.perform("edit"); #expect(model.interaction.dialogs.count == 1)
        model.userSetValue(.string("Temporary"), node: title)
        #expect(model.inputValue(title) == .string("Temporary"))
        #expect(model.persistableValues()["workspace"] == original)
        model.setValue(.number(4), key: "rating"); #expect(await model.flush())
        #expect(try await model.workspace?.loadDraft(for: app).values["workspace"] == original)
        model.cancelDialog(wizard, userInitiated: true)
        #expect(model.values["workspace"] == original); #expect(model.interaction.undo.isEmpty)
        model.perform("edit"); model.userSetValue(.string("Committed"), node: title)
        model.advanceDialog(wizard, forward: true); #expect(model.values["dialog-step"] == .number(1))
        model.commitDialog(wizard)
        #expect(model.values["dialog-result"]?.object?["workspace"]?.object?["title"] == .string("Committed"))
        #expect(model.interaction.dialogs.isEmpty)
        model.perform("undo"); #expect(model.values["workspace"] == original)
        #expect(model.values["dialog-open"] == .bool(false))
        model.perform("redo"); #expect(model.inputValue(title) == .string("Committed"))
        model.perform("edit"); model.userSetValue(.string("Suspended"), node: title); model.suspend()
        #expect(model.inputValue(title) == .string("Committed")); #expect(model.values["dialog-open"] == .bool(false))
    }

    @Test("User events cannot act from hidden navigation pages, disabled ancestors or suspended windows")
    func eventOwnership() async throws {
        var app = try NativeAppTemplates.workbench()
        app = changed(app, node: "nested-title") { $0.onChange = "uppercase"; $0.configuration = .init(); $0.configuration?.debounceMilliseconds = 10 }
        app = changed(app, node: "wizard-title") { $0.onChange = "uppercase"; $0.configuration?.debounceMilliseconds = 10 }
        let model = NativeAppRuntime(definition: app, space: .work, preview: true); await model.activate(); defer { model.suspend() }
        let input = try node("nested-title", app)
        model.userSetValue(.string("hidden"), node: input); #expect(model.inputValue(input) == .string("Draft"))
        model.setValue(.string("data-page"), key: "page")
        model.userSetValue(.string("visible"), node: input)
        model.setValue(.string("documents-page"), key: "page")
        await model.waitForPendingControlChanges()
        #expect(model.inputValue(input) == .string("visible"))
        model.setValue(.string("data-page"), key: "page")
        model.userSetValue(.string("next"), node: input)
        await model.waitForPendingControlChanges()
        #expect(model.inputValue(input) == .string("NEXT"))
        model.perform("edit")
        let wizardTitle = try node("wizard-title", app), wizard = try node("wizard", app)
        model.userSetValue(.string("wizard page"), node: wizardTitle)
        model.advanceDialog(wizard, forward: true)
        await model.waitForPendingControlChanges()
        #expect(model.inputValue(wizardTitle) == .string("wizard page"))
        model.userSetValue(.string("hidden step"), node: wizardTitle)
        #expect(model.inputValue(wizardTitle) == .string("wizard page"))
        model.suspend(); model.userSetValue(.string("after close"), node: input)
        #expect(model.inputValue(input) == .string("Draft"))
    }

    @Test("Structured table edits, delete, move and undo preserve nested source identity")
    func sourceEditing() async throws {
        let app = try NativeAppTemplates.workbench(), table = try node("editable-table", app)
        let model = NativeAppRuntime(definition: app, space: .personal, preview: true); await model.activate(); defer { model.suspend() }
        model.setValue(.string("data-page"), key: "page")
        model.insertSourceRow(table); #expect(model.rows(for: "rows").count == 2)
        let row = try #require(model.rows(for: "rows").last)
        model.editCell(source: "rows", row: row, column: "score", value: .number(73), node: table)
        #expect(model.rows(for: "rows").last?.fields["score"] == .number(73))
        #expect(model.moveSourceRows(table, ids: [row.id], to: 0))
        #expect(model.rows(for: "rows").first?.id == row.id)
        model.setValue(.array([.string(row.id)]), key: "selected"); model.deleteSourceRows(table)
        #expect(model.rows(for: "rows").count == 1)
        model.perform("undo"); #expect(model.rows(for: "rows").count == 2)
        model.perform("redo"); #expect(model.rows(for: "rows").count == 1)
    }

    @Test("Strict structured documents reject invalid runs, unsafe images and invalid numeric domains")
    func corruptValues() throws {
        let app = try NativeAppTemplates.workbench()
        var badFont = NativeAppFontDescriptor(); badFont.size = 0
        #expect(throws: NativeAppError.self) { try NativeAppFontDescriptor.parse(.encoding(badFont)) }
        let text = NativeAppRichTextDocument(text: "🙂", runs: [.init(location: 1, length: 1)])
        #expect(throws: NativeAppError.self) { try text.validate() }
        var scene = NativeAppCanvasScene(); var item = NativeAppCanvasScene.Item(id: "unsafe", type: .image, x: 0, y: 0, width: 10, height: 10); item.file = "/etc/passwd"; scene.items = [item]
        #expect(throws: NativeAppError.self) { try scene.validate() }
        let invalids = [
            changed(app, node: "range-input") { $0.configuration?.maximum = 0 },
            changed(app, node: "rating-input") { $0.configuration = .init(); $0.configuration?.maximum = 5.5 },
            changed(app, node: "date-range") { $0.configuration?.maximum = 1e20 },
            changed(app, node: "wizard") { $0.configuration?.advanced?.dialog?.keys = ["inspector-open"] },
            changed(app, node: "tokens") { $0.configuration = .init(); $0.configuration?.advanced = .init(); $0.configuration?.advanced?.editor = .init(); $0.configuration?.advanced?.editor?.language = "python" }
        ]
        for invalid in invalids { #expect(throws: NativeAppError.self) { try invalid.validate() } }
        var state = app.state.mapValues(\.initial); state["tags"] = .array([.string("duplicate"), .string("duplicate")])
        #expect(throws: NativeAppError.self) { try app.validateRuntimeState(state) }
    }

    @Test("Expanded action paths, commit callbacks and expression trees are bounded before rendering")
    func complexityLimits() throws {
        var app = try NativeAppTemplates.workbench()
        app.actions["cycle"] = try action(#"{"type":"commitDialog","advanced":{"nodeID":"wizard"}}"#)
        app = changed(app, node: "wizard") { $0.configuration?.advanced?.dialog?.onCommit = "cycle" }
        #expect(throws: NativeAppError.self) { try app.validate() }
        let leaf: [String: Any] = ["literal": 1]
        let wide: [String: Any] = ["expression": ["operation": "add", "arguments": Array(repeating: ["expression": ["operation":"add", "arguments": Array(repeating: leaf, count:16)]], count:16)]]
        #expect(throws: NativeAppError.self) { try NativeAppBindingSyntax.check(wide, path: "wide") }
        var valid = try NativeAppTemplates.workbench()
        valid.actions["sequence"] = try action(#"{"type":"sequence","steps":["undo","redo","back"]}"#)
        valid.actions["nested"] = try action(#"{"type":"sequence","steps":["sequence","navigate"]}"#)
        try valid.validate()
        for index in 0..<10 {
            valid.actions["depth-\(index)"] = try action("{\"type\":\"sequence\",\"steps\":[\"" + (index == 9 ? "back" : "depth-\(index + 1)") + "\"]}")
        }
        #expect(throws: NativeAppError.self) { try valid.validate() }
    }

    @Test("Native code focus and Escape use the declared action path and preserve editor contents")
    func nativeFocusAndEscape() async throws {
        _ = NSApplication.shared
        var app = try NativeAppTemplates.workbench()
        app.state["focused"] = try JSONDecoder().decode(NativeAppDefinition.StateField.self, from: Data(#"{"initial":false,"persistent":false}"#.utf8))
        app.actions["mark-focus"] = try action(#"{"type":"setState","stateKey":"focused","value":{"literal":true}}"#)
        app.actions["clear-focus"] = try action(#"{"type":"setState","stateKey":"focused","value":{"literal":false}}"#)
        app.actions["focus-code"] = try action(#"{"type":"focus","advanced":{"nodeID":"code-input"}}"#)
        app = changed(app, node: "code-input") { $0.onFocus = "mark-focus"; $0.onEscape = "clear-focus" }
        try app.validate()
        let model = NativeAppRuntime(definition: app, space: .personal, preview: true); await model.activate()
        let host = NSHostingView(rootView: NativeAppRenderer(model: model).frame(width: 1100, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 900), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { model.suspend(); window.close() }
        func descendants(_ view: NSView) -> [NSTextView] { (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(descendants) }
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        let code = try #require(descendants(host).first { $0.string == model.values["code"]?.string })
        model.perform("focus-code")
        for _ in 0..<20 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        #expect(window.firstResponder === code)
        code.delegate?.textDidBeginEditing?(Notification(name: NSText.didBeginEditingNotification, object: code))
        #expect(model.values["focused"] == .bool(true))
        let before = code.string
        code.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(model.values["focused"] == .bool(false))
        #expect(code.string == before)
    }

    @Test("Directory snapshots reject links and partial over-budget imports, preserving selected bytes")
    func directorySnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dsl-folder-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("first".utf8).write(to: root.appendingPathComponent("a.txt"))
        let sub = root.appendingPathComponent("sub"); try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
        try Data("second".utf8).write(to: sub.appendingPathComponent("b.txt"))
        let files = try await NativeAppWorkspace.readSelectedDirectory(root, space: .work, contentTypes: ["public.plain-text"], recursive: true)
        #expect(Set(files.map(\.name)) == ["a.txt", "b.txt"])
        #expect(files.first { $0.name == "a.txt" }?.data == Data("first".utf8))
        await #expect(throws: NativeAppError.self) { try await NativeAppWorkspace.readSelectedDirectory(root, space: .work, contentTypes: nil, recursive: true, limit: 1) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: root.appendingPathComponent("a.txt"))
        await #expect(throws: NativeAppError.self) { try await NativeAppWorkspace.readSelectedDirectory(root, space: .work, contentTypes: nil, recursive: false) }
    }
}
