import SwiftUI
import AgRoomCore

struct NativeAppCollectionView: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    @State private var localSelection: Set<String> = []
    private var rows: [HostDataRow] { model.rows(for: node.source) }
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    private var selected: Binding<Set<String>> {
        Binding(get: { config.selectionKey.map { Set(model.values[$0]?.array?.map(\.string) ?? []) } ?? localSelection }, set: {
            if let key = config.selectionKey { model.setValue(.array($0.sorted().map(NativeAppValue.string)), key: key) }
            else { localSelection = $0 }
        })
    }
    private var listSelection: Binding<Set<String>> {
        Binding(get: { selected.wrappedValue }, set: { next in
            let added = next.subtracting(selected.wrappedValue)
            selected.wrappedValue = next
            if let row = (outlineRows ?? rows).last(where: { added.contains($0.id) }) { model.selectRow(row, node: node) }
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                switch node.type {
                case .grid: grid
                case .outline: outline
                default: list
                }
            }
            NativeAppCollectionActions(node: node, model: model)
            NativeAppCollectionStatus(query: model.queries[node.source ?? ""])
        }.environment(\.defaultMinListRowHeight, node.configuration?.advanced?.collection?.rowHeight ?? 24)
    }
    private var grid: some View {
        let columns = config.cellWidth.map { [GridItem(.adaptive(minimum: $0))] }
            ?? Array(repeating: GridItem(.flexible()), count: config.gridColumns ?? 3)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
            if node.source != nil {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(node.children ?? []) { child in NativeAppNodeView(node: child, model: model, row: row) }
                    }
                    .padding(8)
                    .background(selected.wrappedValue.contains(row.id) ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .modifier(NativeAppRowInteractions(node: node, row: row, model: model))
                    .onTapGesture {
                        toggleSelection(row)
                        model.selectRow(row, node: node)
                    }
                }
            } else {
                ForEach(node.children ?? []) { NativeAppNodeView(node: $0, model: model) }
            }
        }
    }
    private var list: some View {
        List(selection: listSelection) {
            ForEach(rows) { row in
                rowContent(row).modifier(NativeAppRowInteractions(node: node, row: row, model: model)).tag(row.id)
            }
        }.frame(minHeight: 140, idealHeight: config.height ?? 300, maxHeight: config.height ?? 300)
    }
    private var outline: some View {
        Group {
            if let tree = tree {
                List(selection: listSelection) {
                    OutlineGroup(tree, children: \.children) { item in
                        rowContent(item.row).modifier(NativeAppRowInteractions(node: node, row: item.row, model: model)).tag(item.id)
                    }
                }
            } else {
                Label(L.string("apps.control.invalidTree"), systemImage: "exclamationmark.triangle")
            }
        }.frame(height: config.height ?? 300)
    }
    @ViewBuilder private func rowContent(_ row: HostDataRow) -> some View {
        if let children = node.children, !children.isEmpty {
            VStack(alignment: .leading) {
                ForEach(children) { NativeAppNodeView(node: $0, model: model, row: row) }
            }
        } else {
            VStack(alignment: .leading) {
                Text(row.title).font(.headline)
                if !row.content.isEmpty { Text(row.content).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func toggleSelection(_ row: HostDataRow) {
        var ids = selected.wrappedValue
        if !ids.insert(row.id).inserted { ids.remove(row.id) }
        selected.wrappedValue = ids
    }
    private var tree: [NativeAppOutlineItem]? {
        let parentKey = config.parentKey ?? "parent"
        guard let rows = outlineRows else { return nil }
        func children(of parent: String) -> [NativeAppOutlineItem] {
            rows.filter { ($0.fields[parentKey]?.string ?? "") == parent }.map { row in
                let descendants = children(of: row.id)
                return NativeAppOutlineItem(row: row, children: descendants.isEmpty ? nil : descendants)
            }
        }
        return children(of: "")
    }
    private var outlineRows: [HostDataRow]? {
        guard node.type == .outline, let table = model.queries[node.source ?? ""]?.dataset else { return node.type == .outline ? nil : rows }
        return try? NativeAppStructuredData.includingAncestors(in: table, matching: Set(rows.map(\.id)), parentKey: config.parentKey ?? "parent")
    }
}

struct NativeAppCollectionStatus: View {
    let query: NativeAppQueryModel?
    var body: some View {
        if let query {
            if query.isLoading { ProgressView().controlSize(.small) }
            if let error = query.error { Text(error).font(.caption).foregroundStyle(.red) }
            if query.hasMore { Button(L.string("apps.query.more")) { query.loadMore() }.disabled(query.isLoading) }
        }
    }
}

private struct NativeAppOutlineItem: Identifiable {
    let row: HostDataRow
    let children: [NativeAppOutlineItem]?
    var id: String { row.id }
}

struct NativeAppCollectionActions: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var body: some View {
        if let options = node.configuration?.advanced?.collection {
            HStack {
                if options.insertable == true { Button(L.string("apps.control.addRow"), systemImage: "plus") { model.insertSourceRow(node) } }
                if options.deletable == true {
                    Button(L.string("apps.control.deleteRows"), systemImage: "minus") { model.deleteSourceRows(node) }
                        .disabled(model.values[node.configuration?.selectionKey ?? ""]?.array?.isEmpty != false)
                }
                if let key = options.visibilityKey {
                    Menu(L.string("apps.control.columns")) {
                        ForEach(node.configuration?.columns ?? []) { column in
                            Toggle(model.text(column.labelKey), isOn: Binding(get: { model.values[key]?.array?.contains(.string(column.key)) == true }, set: { visible in
                                var columns = model.values[key]?.array ?? []; columns.removeAll { $0 == .string(column.key) }
                                if visible { columns.append(.string(column.key)) }
                                model.setValue(.array(columns), key: key, recordUndo: true)
                            }))
                        }
                    }
                }
                Spacer()
            }
        }
    }
}

private struct NativeAppRowInteractions: ViewModifier {
    let node: NativeAppDefinition.Node
    let row: HostDataRow
    let model: NativeAppRuntime
    private var token: String { [model.generation.uuidString, node.id, row.id].joined(separator: ":") }
    func body(content: Content) -> some View {
        content
            .simultaneousGesture(TapGesture(count: 2).onEnded { model.dispatchUserEvent(node.onDoubleClick, node: node, row: row) })
            .contextMenu { ForEach(node.contextMenu ?? []) { NativeAppNodeView(node: $0, model: model, row: row) } }
            .draggable(token) { Text(row.title).padding(6) }
            .dropDestination(for: String.self) { items, _ in
                guard node.configuration?.advanced?.collection?.reorderable == true,
                      items.count == 1, let item = items.first else { return false }
                let parts = item.split(separator: ":", maxSplits: 2).map(String.init)
                guard parts.count == 3, parts[0] == model.generation.uuidString, parts[1] == node.id,
                      let source = model.definition.dataSources[node.source ?? ""],
                      let array = model.definition.stateSourceValue(source, values: model.values)?.array,
                      let destination = array.firstIndex(where: { $0.object?["id"]?.string == row.id }) else { return false }
                return model.moveSourceRows(node, ids: [parts[2]], to: destination)
            }
    }
}
