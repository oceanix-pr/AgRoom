import SwiftUI
import Charts
import AgRoomCore

struct NativeAppExtendedNode: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    private var label: String { node.textKey.map(model.text) ?? "" }
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    private var children: [NativeAppDefinition.Node] { node.children ?? [] }
    private var boolean: Binding<Bool> {
        Binding(get: { model.inputValue(node) == .bool(true) },
                set: { model.userSetValue(.bool($0), node: node, row: row) })
    }
    @ViewBuilder var body: some View {
        switch node.type {
        case .numberField, .slider, .stepper, .datePicker, .colorPicker, .fontPicker, .comboBox, .searchField, .secureField, .multiPicker:
            NativeAppInputControl(node: node, model: model, row: row)
        case .form:
            Form {
                ForEach(children) { NativeAppNodeView(node: $0, model: model, row: row) }
            }.formStyle(.grouped).frame(height: config.height ?? 400)
        case .groupBox:
            GroupBox { content } label: { Text(label) }
        case .disclosureGroup:
            DisclosureGroup(label, isExpanded: boolean) { content }
        case .tabs:
            TabView(selection: Binding(get: { model.inputValue(node)?.string ?? "" },
                set: { model.userSetValue(.string($0), node: node, row: row) })) {
                ForEach(children) { child in
                    ScrollView { NativeAppNodeView(node: child, model: model, row: row).padding(8) }
                        .tabItem { Text(child.textKey.map(model.text) ?? child.id) }.tag(child.id)
                }
            }.frame(height: config.height ?? 400)
        case .splitView:
            NativeAppSplitView(node: node, model: model, row: row).frame(height: config.height ?? 400)
        case .grid, .outline:
            NativeAppCollectionView(node: node, model: model)
        case .menu:
            Menu(label) { content }
        case .toolbar:
            if !model.platformToolbarInstalled || model.preview {
                ControlGroup { content }.controlSize(.regular)
            }
        case .sheet:
            Color.clear.frame(height: 0).sheet(isPresented: dialogBinding) { dialog(resizable: true) }
        case .popover:
            Color.clear.frame(height: 0).popover(isPresented: dialogBinding) { dialog(resizable: false) }
        case .alert:
            Color.clear.frame(height: 0).alert(label, isPresented: dialogBinding) {
                ForEach(children) { child in
                    Button(child.textKey.map(model.text) ?? "", role: child.configuration?.role == "destructive" ? .destructive : child.configuration?.role == "cancel" ? .cancel : nil) {
                        model.closeDialog(node)
                        if let action = child.action { model.invoke(action, node: child, row: row) }
                    }
                }
            } message: { Text(config.messageKey.map(model.text) ?? "") }
        case .progress:
            if config.indeterminate == true { ProgressView(label) }
            else { ProgressView(label, value: progress, total: config.total ?? 1) }
        case .gauge:
            Gauge(value: progress, in: 0...(config.total ?? 1)) { Text(label) }
        case .chart:
            NativeAppChart(node: node, model: model)
        case .image, .pdf, .media, .webPreview:
            NativeAppMediaView(node: node, model: model, row: row)
        case .label:
            Label(label, systemImage: config.icon ?? "")
        case .filesPicker:
            NativeAppFileControl(node: node, model: model)
        case .folderPicker:
            HStack {
                Text(label)
                let id = UUID(uuidString: model.inputValue(node)?.string ?? "")
                Text(id.flatMap { model.selectedFolders[$0]?.lastPathComponent } ?? L.string("apps.control.choose"))
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(L.string("apps.control.folder")) { model.chooseFolder(node) }
                Button(L.string("apps.image.clear")) { model.clearFolder(node) }.disabled(id == nil)
            }
        default: EmptyView()
        }
    }
    private var progress: Double {
        min(config.total ?? 1, max(0, model.resolve(node.binding, row: row).number ?? 0))
    }
    private var dialogBinding: Binding<Bool> {
        Binding(get: { model.isActive && boolean.wrappedValue }, set: { if !$0 { model.closeDialog(node) } })
    }
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(children) { NativeAppNodeView(node: $0, model: model, row: row) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    @ViewBuilder
    private func dialog(resizable: Bool) -> some View {
        let base = VStack(alignment: .leading, spacing: 12) {
            if let pending = model.pending {
                NativeAppConfirmationView(command: pending, space: model.space,
                    decide: { model.decide(pending, approved: $0) },
                    authorizeVersion: { model.decide(pending, approved: true, authorizeVersion: true) },
                    resizable: false)
            } else {
                HStack {
                    Text(label).font(.headline)
                    Spacer()
                    Button(L.string("common.close")) { model.closeDialog(node) }.keyboardShortcut(.cancelAction)
                }
                if let key = config.messageKey { Text(model.text(key)) }
                ScrollView {
                    if let stepKey = config.advanced?.dialog?.stepKey {
                        let step = Int(model.values[stepKey]?.number ?? 0)
                        if children.indices.contains(step) { NativeAppNodeView(node: children[step], model: model, row: row) }
                    } else { content }
                }
                if let options = config.advanced?.dialog {
                    HStack {
                        Button(L.string("common.cancel")) { model.cancelDialog(node, userInitiated: true) }
                        Spacer()
                        if let stepKey = options.stepKey {
                            let step = Int(model.values[stepKey]?.number ?? 0)
                            Button(L.string("apps.dialog.previous")) { model.advanceDialog(node, forward: false) }.disabled(step == 0)
                            if step < children.count - 1 { Button(L.string("apps.dialog.next")) { model.advanceDialog(node, forward: true) } }
                            else { Button(L.string("apps.dialog.commit")) { model.commitDialog(node) }.buttonStyle(.borderedProminent) }
                        } else { Button(L.string("apps.dialog.commit")) { model.commitDialog(node) }.buttonStyle(.borderedProminent) }
                    }.disabled(model.isBusy)
                }
            }
        }
        .padding(16)
        .environment(\.isEnabled, model.isReady && model.isActive)

        if resizable {
            base.resizableSheet(
                minWidth: min(360, dialogSize.width),
                idealWidth: dialogSize.width,
                minHeight: min(260, dialogSize.height),
                idealHeight: dialogSize.height
            )
        } else {
            base.frame(width: dialogSize.width, height: dialogSize.height)
        }
    }
    private var dialogSize: CGSize {
        guard let pending = model.pending else { return CGSize(width: 600, height: config.height ?? 400) }
        if pending.versionApproval != nil { return CGSize(width: 752, height: 682) }
        if pending.presentation != nil { return CGSize(width: 712, height: 652) }
        return CGSize(width: 592, height: 452)
    }
}

struct NativeAppActionButton: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    var expands = false
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    var body: some View {
        styled
            .disabled(!model.boardActionEnabled(node.action ?? ""))
            .disabled(model.preview && !model.canPreviewAction(node.action ?? ""))
            .modifier(NativeAppKeyboardShortcut(key: config.shortcut, modifiers: config.modifiers))
    }
    private var button: some View {
        Button(role: config.role == "destructive" ? .destructive : config.role == "cancel" ? .cancel : nil) {
            if let action = node.action { model.invoke(action, node: node, row: row) }
        } label: {
            Group {
                if let icon = config.icon { Label(node.textKey.map(model.text) ?? "", systemImage: icon) }
                else { Text(node.textKey.map(model.text) ?? "") }
            }.frame(maxWidth: expands ? .infinity : nil, minHeight: expands ? 28 : nil)
        }
    }
    @ViewBuilder private var styled: some View {
        switch config.buttonStyle {
        case "prominent": button.buttonStyle(.borderedProminent)
        case "borderless": button.buttonStyle(.borderless)
        default: button.buttonStyle(.bordered)
        }
    }
}

private struct NativeAppKeyboardShortcut: ViewModifier {
    let key: String?
    let modifiers: [String]?
    func body(content: Content) -> some View {
        if let key, let character = key.first {
            content.keyboardShortcut(KeyEquivalent(character), modifiers: flags)
        } else { content }
    }
    private var flags: EventModifiers {
        (modifiers ?? ["command"]).reduce(into: EventModifiers()) { result, item in
            switch item {
            case "command": result.insert(.command)
            case "shift": result.insert(.shift)
            case "option": result.insert(.option)
            case "control": result.insert(.control)
            default: break
            }
        }
    }
}

private struct NativeAppChart: View {
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    var body: some View {
        VStack(alignment: .leading) {
            if let key = node.textKey { Text(model.text(key)).font(.headline) }
            Chart(model.rows(for: node.source)) { row in
                let x = row.fields[config.xKey ?? ""] ?? .string("")
                let y = row.fields[config.yKey ?? ""]?.number ?? 0
                let series = config.seriesKey.flatMap { row.fields[$0]?.string } ?? ""
                if let value = x.number {
                    marks(x: .value(xLabel, value), y: .value(yLabel, y), series: series)
                } else {
                    marks(x: .value(xLabel, x.string), y: .value(yLabel, y), series: series)
                }
            }.chartLegend(config.seriesKey == nil ? .hidden : .automatic)
                .frame(height: config.height ?? 260)
        }
    }
    private var xLabel: String { (config.columns?.first { $0.key == config.xKey }?.labelKey).map(model.text) ?? config.xKey ?? "" }
    private var yLabel: String { (config.columns?.first { $0.key == config.yKey }?.labelKey).map(model.text) ?? config.yKey ?? "" }
    @ChartContentBuilder private func marks<X: Plottable, Y: Plottable>(x: PlottableValue<X>, y: PlottableValue<Y>, series: String) -> some ChartContent {
        switch config.chartStyle ?? "bar" {
        case "line": LineMark(x: x, y: y).foregroundStyle(by: .value("", series))
        case "point": PointMark(x: x, y: y).foregroundStyle(by: .value("", series))
        case "area": AreaMark(x: x, y: y).foregroundStyle(by: .value("", series))
        default: BarMark(x: x, y: y).foregroundStyle(by: .value("", series))
        }
    }
}
