import AppKit
import SwiftUI
import AgRoomCore

struct NativeAppDataTable: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    private var columns: [NativeAppControlConfiguration.Column] {
        if let columns = node.configuration?.columns { return columns }
        return (model.queries[node.source ?? ""]?.dataset?.columns ?? []).map {
            .init(key: $0, labelKey: "apps.column." + $0, width: 160, editable: false)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = RowTable()
        table.menuForRow = { [weak coordinator = context.coordinator] index in coordinator?.menu(row: index) }
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.registerForDraggedTypes([.init("com.agroom.nativeapp.row")])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnResizing = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.headerView = NSTableHeaderView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self; coordinator.updating = true
        defer { coordinator.updating = false }
        let editingEnabled = model.isReady && model.isActive && !model.isBusy && isEnabled && model.isEnabled(node)
        let types = model.queries[node.source ?? ""]?.source.columns ?? [:]
        let configurationChanged = coordinator.configuredColumns != columns || coordinator.editingEnabled != editingEnabled || coordinator.types != types
        let identifiers = columns.map { NSUserInterfaceItemIdentifier($0.key) }
        if table.tableColumns.map(\.identifier) != identifiers {
            table.tableColumns.forEach { table.removeTableColumn($0) }
            for column in columns {
                let native = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.key))
                native.width = column.width ?? 160
                native.minWidth = 60; native.maxWidth = 800
                native.sortDescriptorPrototype = NSSortDescriptor(key: column.key, ascending: true)
                table.addTableColumn(native)
            }
        }
        for column in columns {
            guard let native = table.tableColumns.first(where: { $0.identifier.rawValue == column.key }) else { continue }
            native.title = model.definition.i18n.values.contains(where: { $0[column.labelKey] != nil }) ? model.text(column.labelKey) : L.string(column.labelKey)
            native.isEditable = column.editable == true && editingEnabled
            guard configurationChanged else { continue }
            if types[column.key] == .bool {
                let cell = NSButtonCell()
                cell.setButtonType(.switch); cell.title = ""
                native.dataCell = cell
            } else {
                let cell = NSTextFieldCell()
                cell.isEditable = native.isEditable
                native.dataCell = cell
            }
        }
        coordinator.configuredColumns = columns; coordinator.editingEnabled = editingEnabled; coordinator.types = types
        table.rowHeight = node.configuration?.advanced?.collection?.rowHeight ?? 24
        if let key = node.configuration?.advanced?.collection?.visibilityKey {
            let visible = Set(model.values[key]?.array?.map(\.string) ?? [])
            for column in table.tableColumns { column.isHidden = !visible.contains(column.identifier.rawValue) }
        }
        if let key = node.configuration?.advanced?.collection?.sortKey {
            let descriptors = (model.values[key]?.array ?? []).compactMap { item -> NSSortDescriptor? in
                guard let fields = item.object, let column = fields["key"]?.string else { return nil }
                return NSSortDescriptor(key: column, ascending: fields["ascending"] == .bool(true))
            }
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
        }
        table.allowsMultipleSelection = node.configuration?.selectionKey != nil
        let rows = coordinator.sorted(model.rows(for: node.source), by: table.sortDescriptors)
        if coordinator.rows != rows || configurationChanged {
            coordinator.rows = rows
            table.reloadData()
        }
        if let key = node.configuration?.selectionKey {
            let selected = Set(model.values[key]?.array?.map(\.string) ?? [])
            let indexes = IndexSet(coordinator.rows.indices.filter { selected.contains(coordinator.rows[$0].id) })
            if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 500, height: node.configuration?.height ?? 300)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeAppDataTable
        var rows: [HostDataRow] = []
        var updating = false
        var configuredColumns: [NativeAppControlConfiguration.Column] = []
        var editingEnabled = false
        var types: [String: NativeAppValue.ValueType] = [:]
        init(_ parent: NativeAppDataTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func selectionShouldChange(in tableView: NSTableView) -> Bool { editingEnabled }
        private func value(_ row: HostDataRow, key: String) -> NativeAppValue {
            switch key {
            case "id": .string(row.id)
            case "title": .string(row.title)
            case "content": .string(row.content)
            default: row.fields[key] ?? .string("")
            }
        }
        func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
            guard rows.indices.contains(row), let key = tableColumn?.identifier.rawValue else { return nil }
            let value = value(rows[row], key: key)
            let column = parent.columns.first { $0.key == key }
            if case .bool(let flag) = value { return flag }
            guard let number = value.number else { return value.string }
            if column?.editable == true { return NSNumber(value: number) }
            if column?.format == "date" { return Date(timeIntervalSince1970: number).formatted(date: .numeric, time: .omitted) }
            let formatter = NumberFormatter()
            formatter.numberStyle = column?.format == "currency" ? .currency : column?.format == "percent" ? .percent : .decimal
            formatter.maximumFractionDigits = 4
            return formatter.string(from: NSNumber(value: number))
        }
        func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool {
            editingEnabled && parent.columns.first { $0.key == tableColumn?.identifier.rawValue }?.editable == true
        }
        func tableView(_ tableView: NSTableView, setObjectValue object: Any?, for tableColumn: NSTableColumn?, row: Int) {
            guard editingEnabled, rows.indices.contains(row), let key = tableColumn?.identifier.rawValue,
                  parent.columns.first(where: { $0.key == key })?.editable == true else { return }
            let type = parent.model.queries[parent.node.source ?? ""]?.source.columns?[key] ?? .string
            let replacement: NativeAppValue
            switch type {
            case .number:
                let formatter = NumberFormatter(); formatter.numberStyle = .decimal
                guard let number = (object as? NSNumber)?.doubleValue ?? formatter.number(from: object as? String ?? "")?.doubleValue, number.isFinite else {
                    parent.model.error = L.string("apps.control.number"); tableView.reloadData(); return
                }
                replacement = .number(number)
            case .bool: replacement = .bool((object as? NSNumber)?.boolValue ?? false)
            default: replacement = .string(object as? String ?? "")
            }
            parent.model.editCell(source: parent.node.source ?? "", row: rows[row], column: key, value: replacement, node: parent.node)
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, editingEnabled, let table = notification.object as? NSTableView else { return }
            let selected = table.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0] }
            if let key = parent.node.configuration?.selectionKey {
                parent.model.setValue(.array(selected.map { .string($0.id) }), key: key)
            }
            if let row = selected.last { parent.model.selectRow(row, node: parent.node) }
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating else { return }
            if let key = parent.node.configuration?.advanced?.collection?.sortKey {
                parent.model.setValue(.array(tableView.sortDescriptors.prefix(4).map { .object(["key": .string($0.key ?? ""), "ascending": .bool($0.ascending)]) }), key: key)
            }
            let selected = tableView.selectedRowIndexes.filter { rows.indices.contains($0) }.map { rows[$0].id }
            updating = true
            rows = sorted(rows, by: tableView.sortDescriptors)
            tableView.reloadData()
            tableView.selectRowIndexes(IndexSet(rows.indices.filter { selected.contains(rows[$0].id) }), byExtendingSelection: false)
            updating = false
        }
        @objc func doubleClicked(_ table: NSTableView) {
            guard rows.indices.contains(table.clickedRow) else { return }
            parent.model.dispatchUserEvent(parent.node.onDoubleClick, node: parent.node, row: rows[table.clickedRow])
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard editingEnabled, tableView.sortDescriptors.isEmpty, parent.node.configuration?.advanced?.collection?.reorderable == true, rows.indices.contains(row) else { return nil }
            let item = NSPasteboardItem(); item.setString(rows[row].id, forType: .init("com.agroom.nativeapp.row")); return item
        }
        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            guard editingEnabled, info.draggingSource as? NSTableView === tableView, tableView.sortDescriptors.isEmpty, parent.node.configuration?.advanced?.collection?.reorderable == true else { return [] }
            tableView.setDropRow(row, dropOperation: .above); return .move
        }
        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard info.draggingSource as? NSTableView === tableView,
                  let items = info.draggingPasteboard.pasteboardItems,
                  let source = parent.model.definition.dataSources[parent.node.source ?? ""],
                  let array = parent.model.definition.stateSourceValue(source, values: parent.model.values)?.array else { return false }
            let ids = items.compactMap { $0.string(forType: .init("com.agroom.nativeapp.row")) }
            let destination = row < rows.count ? array.firstIndex(where: { $0.object?["id"]?.string == rows[row].id }) ?? array.count : array.count
            return parent.model.moveSourceRows(parent.node, ids: ids, to: destination)
        }
        var menuActions: [NSMenuItem: () -> Void] = [:]
        func menu(row index: Int) -> NSMenu? {
            guard rows.indices.contains(index), editingEnabled, !(parent.node.contextMenu ?? []).isEmpty else { return nil }
            menuActions = [:]
            let row = rows[index], generation = parent.model.generation
            func build(_ nodes: [NativeAppDefinition.Node]) -> NSMenu {
                let menu = NSMenu(); menu.autoenablesItems = false
                for node in nodes where parent.model.isVisible(node, row: row) {
                    if node.type == .divider { menu.addItem(.separator()); continue }
                    let item = NSMenuItem(title: node.textKey.map(parent.model.text) ?? "", action: nil, keyEquivalent: node.configuration?.shortcut ?? "")
                    item.isEnabled = parent.model.canInteract(node, row: row)
                    if node.type == .menu { item.submenu = build(node.children ?? []) }
                    else if let action = node.action {
                        item.target = self; item.action = #selector(runMenu(_:))
                        menuActions[item] = { [weak self] in
                            guard let self, parent.model.isActive, parent.model.generation == generation else { return }
                            parent.model.invoke(action, node: node, row: row)
                        }
                    }
                    menu.addItem(item)
                }
                return menu
            }
            return build(parent.node.contextMenu ?? [])
        }
        @objc func runMenu(_ item: NSMenuItem) { menuActions[item]?(); menuActions = [:] }
        func sorted(_ rows: [HostDataRow], by descriptors: [NSSortDescriptor]) -> [HostDataRow] {
            guard !descriptors.isEmpty else { return rows }
            return rows.sorted { left, right in
                for descriptor in descriptors {
                    let a = value(left, key: descriptor.key ?? ""), b = value(right, key: descriptor.key ?? "")
                    let order: ComparisonResult
                    if let x = a.number, let y = b.number { order = x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending }
                    else { order = a.string.localizedStandardCompare(b.string) }
                    if order != .orderedSame { return descriptor.ascending ? order == .orderedAscending : order == .orderedDescending }
                }
                return left.id < right.id
            }
        }
    }
}

private final class RowTable: NSTableView {
    var menuForRow: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? { menuForRow?(row(at: convert(event.locationInWindow, from: nil))) }
}
