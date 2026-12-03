import SwiftUI
import AgRoomCore

struct NativeAppNavigationView: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    private var children: [NativeAppDefinition.Node] { node.children ?? [] }
    private var navigation: NativeAppAdvancedConfiguration.Navigation { node.configuration?.advanced?.navigation ?? .init() }
    private var mode: String { navigation.style ?? (node.source == nil ? "pages" : "data") }
    private var selection: Binding<String?> {
        Binding(get: { let value = model.inputValue(node)?.string ?? ""; return value.isEmpty ? nil : value }, set: { value in
            guard let value else { return }
            model.userSetValue(.string(value), node: node)
            if node.source != nil, let row = model.rows(for: node.source).first(where: { $0.id == value }) { model.selectRow(row, node: node) }
        })
    }
    private var visibility: Binding<NavigationSplitViewVisibility> {
        Binding(get: {
            let value = model.values[navigation.visibilityKey ?? ""]?.string
            return value == "detailOnly" ? .detailOnly : value == "doubleColumn" ? .doubleColumn : .all
        }, set: { value in
            if let key = navigation.visibilityKey { model.setValue(.string(value == .detailOnly ? "detailOnly" : value == .doubleColumn ? "doubleColumn" : "all"), key: key) }
        })
    }
    var body: some View {
        Group {
            if node.type == .navigationStack { stack }
            else if mode == "columns", children.count == 3 {
                NavigationSplitView(columnVisibility: visibility) {
                    NativeAppNodeView(node: children[0], model: model).navigationSplitViewColumnWidth(navigation.sidebarWidth ?? 220)
                } content: { NativeAppNodeView(node: children[1], model: model) }
                detail: { NativeAppNodeView(node: children[2], model: model) }
            } else if mode == "columns", children.count == 2 {
                NavigationSplitView(columnVisibility: visibility) {
                    NativeAppNodeView(node: children[0], model: model).navigationSplitViewColumnWidth(navigation.sidebarWidth ?? 220)
                } detail: { NativeAppNodeView(node: children[1], model: model) }
            } else {
                NavigationSplitView(columnVisibility: visibility) { sidebar.navigationSplitViewColumnWidth(navigation.sidebarWidth ?? 220) }
                detail: { detail }
            }
        }.frame(height: node.configuration?.height ?? 460)
            .onChange(of: model.rows(for: node.source).map(\.id), initial: true) { _, _ in syncSelection() }
            .onChange(of: model.inputValue(node)) { _, _ in syncSelection() }
    }
    private var sidebar: some View {
        VStack(spacing: 0) {
            List(selection: selection) {
                if node.source != nil {
                    ForEach(model.rows(for: node.source)) { row in SwiftUI.Text(row.title).tag(row.id) }
                } else {
                    ForEach(children) { child in SwiftUI.Text(child.textKey.map(model.text) ?? child.id).tag(child.id) }
                }
            }.listStyle(.sidebar)
            NativeAppCollectionStatus(query: model.queries[node.source ?? ""])
        }
    }
    @ViewBuilder private var detail: some View {
        if node.source != nil {
            if model.queries[node.source ?? ""]?.isContentReady == true, let child = children.first {
                ScrollView { NativeAppNodeView(node: child, model: model, row: model.rows(for: node.source).first { $0.id == model.inputValue(node)?.string }).padding(12) }
            } else { ContentUnavailableView(L.string("apps.navigation.select"), systemImage: "sidebar.left") }
        } else if let selected = children.first(where: { $0.id == model.inputValue(node)?.string }) {
            ScrollView { NativeAppNodeView(node: selected, model: model).padding(12) }
        }
    }
    private var stack: some View {
        NavigationStack(path: Binding(get: { model.inputValue(node)?.array?.map(\.string) ?? [] }, set: { model.userSetValue(.array($0.map(NativeAppValue.string)), node: node) })) {
            Group {
                if let first = children.first { NativeAppNodeView(node: first, model: model).navigationTitle(first.textKey.map(model.text) ?? "") }
            }.navigationDestination(for: String.self) { id in
                if let page = children.first(where: { $0.id == id }) { NativeAppNodeView(node: page, model: model).navigationTitle(page.textKey.map(model.text) ?? "") }
            }
        }
    }
    private func syncSelection() {
        guard let sourceID = node.source, let query = model.queries[sourceID], let id = model.inputValue(node)?.string,
              let row = model.rows(for: sourceID).first(where: { $0.id == id }) else { return }
        let target = query.source.kind == .state || query.source.kind == .result ? row.stableUUID : UUID(uuidString: row.id) ?? row.stableUUID
        if query.selectedID != target { query.select(target) }
    }
}

extension NativeAppRuntime {
    func canInteract(_ node: NativeAppDefinition.Node, row: HostDataRow? = nil) -> Bool {
        guard definition.manifest.dslVersion >= 7 else { return isVisible(node, row: row) && isEnabled(node, row: row) }
        guard let path = definition.nodePath(to: node.id) else { return false }
        for (index, ancestor) in path.enumerated() {
            guard isVisible(ancestor, row: row), isEnabled(ancestor, row: row) else { return false }
            guard index + 1 < path.count else { continue }
            let child = path[index + 1]
            if ancestor.children?.contains(where: { $0.id == child.id }) == true, ancestor.type == .tabs || (ancestor.type == .navigationSplitView && ancestor.source == nil && ancestor.configuration?.advanced?.navigation?.style != "columns") {
                guard inputValue(ancestor)?.string == child.id else { return false }
            }
            if ancestor.type == .navigationStack, ancestor.children?.contains(where: { $0.id == child.id }) == true {
                let selected = inputValue(ancestor)?.array?.last?.string ?? ancestor.children?.first?.id
                guard selected == child.id else { return false }
            }
            if [.sheet, .popover, .alert, .window].contains(ancestor.type), inputValue(ancestor) != .bool(true) { return false }
            if ancestor.type == .disclosureGroup, inputValue(ancestor) != .bool(true) { return false }
            if let childIndex = ancestor.children?.firstIndex(where: { $0.id == child.id }) {
                if let stepKey = ancestor.configuration?.advanced?.dialog?.stepKey, values[stepKey]?.number != Double(childIndex) { return false }
                if ancestor.type == .navigationSplitView, ancestor.configuration?.advanced?.navigation?.style == "columns" {
                    let visibility = ancestor.configuration?.advanced?.navigation?.visibilityKey.flatMap { values[$0]?.string } ?? "all"
                    if visibility == "detailOnly", childIndex != (ancestor.children?.count ?? 1) - 1 { return false }
                    if visibility == "doubleColumn", (ancestor.children?.count ?? 0) == 3, childIndex == 0 { return false }
                }
            }
        }
        return true
    }
}
