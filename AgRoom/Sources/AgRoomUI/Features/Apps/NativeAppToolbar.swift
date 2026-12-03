import AppKit
import SwiftUI
import AgRoomCore

/// The native window owns this delegate. Views retain only that window's fixed-space runtime.
@MainActor
final class NativeAppToolbar: NSObject, NSToolbarDelegate {
    private let model: NativeAppRuntime
    private struct Item {
        let node: NativeAppDefinition.Node
        let ancestors: [NativeAppDefinition.Node]
    }
    private let items: [Item]
    init(model: NativeAppRuntime) {
        self.model = model
        func collect(_ node: NativeAppDefinition.Node, ancestors: [NativeAppDefinition.Node]) -> [Item] {
            if node.type == .toolbar { return (node.children ?? []).map { Item(node: $0, ancestors: ancestors + [node]) } }
            return (node.children ?? []).flatMap { collect($0, ancestors: ancestors + [node]) }
        }
        items = collect(model.definition.views, ancestors: [])
    }
    func install(in window: NSWindow) {
        guard !items.isEmpty else { return }
        let toolbar = NSToolbar(identifier: "agroom.app." + model.definition.id)
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        model.installToolbar()
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        items.map { $0.node.type == .divider ? .flexibleSpace : .init($0.node.id) }
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let entry = items.first(where: { $0.node.id == id.rawValue }) else { return nil }
        let node = entry.node
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = node.textKey.map(model.text) ?? ""
        let host = NSHostingView(rootView: NativeAppToolbarContent(node: node, ancestors: entry.ancestors, model: model))
        host.frame = NSRect(x: 0, y: 0, width: max(80, host.fittingSize.width), height: 30)
        item.view = host
        return item
    }
}

private struct NativeAppToolbarContent: View {
    let node: NativeAppDefinition.Node
    let ancestors: [NativeAppDefinition.Node]
    let model: NativeAppRuntime
    var body: some View {
        if ancestors.allSatisfy({ model.isVisible($0) }), isInSelectedTab {
            NativeAppNodeView(node: node, model: model)
                .disabled(!ancestors.allSatisfy { model.isEnabled($0) })
        }
    }
    private var isInSelectedTab: Bool {
        for (index, parent) in ancestors.enumerated() where parent.type == .tabs {
            let childID = index + 1 < ancestors.count ? ancestors[index + 1].id : node.id
            if model.values[parent.stateKey ?? ""]?.string != childID { return false }
        }
        return true
    }
}
