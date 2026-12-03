import AppKit
import SwiftUI
import AgRoomCore

struct NativeAppAdvancedNode: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    private var label: String { node.textKey.map(model.text) ?? "" }
    private var spacing: Double { config.advanced?.layout?.spacing ?? 12 }
    private var children: [NativeAppDefinition.Node] { node.children ?? [] }
    @ViewBuilder var body: some View {
        switch node.type {
        case .zstack:
            ZStack(alignment: (config.advanced?.layout?.alignment).nativeAlignment) { content }
        case .lazyVstack: LazyVStack(alignment: .leading, spacing: spacing) { content }
        case .lazyHstack: LazyHStack(alignment: .top, spacing: spacing) { content }
        case .scrollView:
            ScrollView(config.axis == "horizontal" ? .horizontal : .vertical) { VStack(alignment: .leading, spacing: spacing) { content } }
                .frame(height: config.height ?? 300)
        case .spacer: Spacer(minLength: config.advanced?.layout?.minHeight ?? config.advanced?.layout?.minWidth ?? 12)
        case .navigationSplitView, .navigationStack: NativeAppNavigationView(node: node, model: model)
        case .richTextEditor, .codeEditor, .markdownEditor: NativeAppDocumentEditor(node: node, model: model, row: row)
        case .markdown: NativeAppMarkdownPreview(source: model.resolve(node.binding, row: row).string).frame(height: config.height ?? 280)
        case .fontDescriptor: NativeAppFontEditor(node: node, model: model, row: row)
        case .tokenField:
            VStack(alignment: .leading, spacing: 5) {
                Text(label)
                NativeAppTokenInput(node: node, model: model, row: row).frame(height: 28)
            }
        case .rangeSlider: range
        case .dateRangePicker: dates
        case .rating:
            HStack { Text(label); NativeAppRating(node: node, model: model, row: row).frame(width: 180, height: 24) }
        case .pathControl:
            VStack(alignment: .leading) {
                Text(label)
                HStack {
                    NativeAppPath(node: node, model: model).frame(height: 26)
                    Button(L.string("apps.control.choose")) {
                        if config.advanced?.file?.mode == "file" { model.chooseFiles(node) } else { model.chooseFolder(node) }
                    }
                    Button(L.string("apps.image.clear")) {
                        if config.advanced?.file?.mode == "file" { model.userSetValue(.string(""), node: node, row: row) }
                        else { model.clearFolder(node) }
                    }.disabled(model.inputValue(node)?.string.isEmpty != false)
                }
            }
        case .canvas: NativeAppCanvasEditor(node: node, model: model)
        case .window:
            if model.preview, model.inputValue(node) == .bool(true) { GroupBox(label) { content } }
        case .badge:
            Text(node.binding.map { model.resolve($0, row: row).string } ?? label)
                .font(.caption.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
        case .link:
            Button(label) { if let action = node.action { model.invoke(action, node: node, row: row) } }
                .buttonStyle(.link).disabled(model.preview && !model.canPreviewAction(node.action ?? ""))
        default: EmptyView()
        }
    }
    @ViewBuilder private var content: some View { ForEach(children) { NativeAppNodeView(node: $0, model: model, row: row) } }
    private var range: some View {
        let value = model.inputValue(node)?.object ?? [:]
        let minimum = config.minimum ?? 0, maximum = config.maximum ?? 100
        let lower = value["lower"]?.number ?? minimum, upper = value["upper"]?.number ?? maximum
        return VStack(alignment: .leading) {
            Text(label).font(.headline)
            HStack {
                Text(L.string("apps.control.lower")); Text(formatted(lower)).monospacedDigit()
                Slider(value: Binding(get: { lower }, set: { setRange("lower", .number(min($0, upper))) }), in: minimum...maximum, step: config.step ?? 0.01)
            }
            HStack {
                Text(L.string("apps.control.upper")); Text(formatted(upper)).monospacedDigit()
                Slider(value: Binding(get: { upper }, set: { setRange("upper", .number(max($0, lower))) }), in: minimum...maximum, step: config.step ?? 0.01)
            }
        }
    }
    private var dates: some View {
        let value = model.inputValue(node)?.object ?? [:]
        let start = value["start"]?.number ?? 0, end = value["end"]?.number ?? 0
        let minimum = Date(timeIntervalSince1970: config.minimum ?? Date.distantPast.timeIntervalSince1970)
        let maximum = Date(timeIntervalSince1970: config.maximum ?? Date.distantFuture.timeIntervalSince1970)
        return VStack(alignment: .leading) {
            Text(label).font(.headline)
            let fields = Group {
                dateField(L.string("apps.control.start"), seconds: start, range: minimum...Date(timeIntervalSince1970: end)) { setRange("start", .number($0)) }
                dateField(L.string("apps.control.end"), seconds: end, range: Date(timeIntervalSince1970: start)...maximum) { setRange("end", .number($0)) }
            }
            ViewThatFits(in: .horizontal) { HStack(alignment: .top) { fields }; VStack(alignment: .leading) { fields } }
        }.environment(\.timeZone, config.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current)
    }
    @ViewBuilder private func dateField(_ label: String, seconds: Double, range: ClosedRange<Date>, set: @escaping (Double) -> Void) -> some View {
        let picker = DatePicker(label, selection: Binding(get: { Date(timeIntervalSince1970: seconds) }, set: { set($0.timeIntervalSince1970) }), in: range,
            displayedComponents: config.dateComponents == "time" ? .hourAndMinute : config.dateComponents == "dateAndTime" ? [.date, .hourAndMinute] : .date)
        if config.advanced?.date?.style == "graphical" { picker.datePickerStyle(.graphical) }
        else if config.advanced?.date?.style == "field" { picker.datePickerStyle(.field) }
        else { picker }
    }
    private func formatted(_ value: Double) -> String {
        let formatter = NumberFormatter(); formatter.numberStyle = .decimal; formatter.maximumFractionDigits = config.precision ?? 2
        return (formatter.string(from: NSNumber(value: value)) ?? "") + (config.unitKey.map { " " + model.text($0) } ?? "")
    }
    private func setRange(_ key: String, _ value: NativeAppValue) {
        guard var object = model.inputValue(node)?.object else { return }
        object[key] = value; model.userSetValue(.object(object), node: node, row: row)
    }
}

extension Optional where Wrapped == String {
    var nativeAlignment: Alignment {
        switch self {
        case "leading": .leading
        case "trailing": .trailing
        case "top": .top
        case "bottom": .bottom
        case "topLeading": .topLeading
        case "topTrailing": .topTrailing
        case "bottomLeading": .bottomLeading
        case "bottomTrailing": .bottomTrailing
        default: .center
        }
    }
}

struct NativeAppAppearance: ViewModifier {
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    private var layout: NativeAppAdvancedConfiguration.Layout { node.configuration?.advanced?.layout ?? .init() }
    @ViewBuilder func body(content: Content) -> some View {
        if node.configuration?.advanced?.layout == nil { content }
        else { styled(content) }
    }
    @Environment(\.font) private var inheritedFont
    @ViewBuilder private func accessible(_ content: Content) -> some View {
        if let key = layout.accessibilityLabelKey { content.accessibilityLabel(model.text(key)) } else { content }
    }
    private func styled(_ content: Content) -> some View {
        let base = AnyView(accessible(content).font(font ?? inheritedFont).lineLimit(layout.lineLimit).padding(layout.padding ?? 0))
        let tinted = layout.foreground.flatMap(color).map { AnyView(base.foregroundStyle($0)) } ?? base
        let framed = AnyView(tinted.frame(width: layout.width.map { CGFloat($0) }).frame(minWidth: layout.minWidth.map { CGFloat($0) }, maxWidth: layout.maxWidth.map { CGFloat($0) }, minHeight: layout.minHeight.map { CGFloat($0) }, maxHeight: layout.maxHeight.map { CGFloat($0) }, alignment: layout.alignment.nativeAlignment))
        return framed
            .background(color(layout.background) ?? .clear, in: RoundedRectangle(cornerRadius: layout.cornerRadius ?? 0))
            .overlay(RoundedRectangle(cornerRadius: layout.cornerRadius ?? 0).stroke(color(layout.borderColor) ?? .clear, lineWidth: layout.borderWidth ?? 1))
            .opacity(layout.opacity ?? 1)
    }
    private var font: Font? {
        if let key = layout.fontKey, let value = model.values[key], let descriptor = try? NativeAppFontDescriptor.parse(value) { return Font(descriptor.nativeFont) }
        guard layout.fontSize != nil || layout.fontWeight != nil || layout.monospaced == true else { return nil }
        let weight: Font.Weight = switch layout.fontWeight {
        case "light": .light
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        default: .regular
        }
        return .system(size: layout.fontSize ?? 14, weight: weight, design: layout.monospaced == true ? .monospaced : .default)
    }
    private func color(_ value: String?) -> Color? {
        switch value {
        case nil: nil
        case "primary": .primary
        case "secondary": .secondary
        case "accent": .accentColor
        case "clear": .clear
        default: value.map(NativeAppInputControl.color)
        }
    }
}

struct NativeAppFocusEvents: ViewModifier {
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    var direct = false
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        Group {
            if [.richTextEditor, .codeEditor, .markdownEditor, .canvas, .tokenField, .numberField, .comboBox, .searchField, .secureField].contains(node.type) && !direct || node.type == .textEditor && !direct { content }
            else if node.onEscape != nil { focusedContent(content).onExitCommand { model.dispatchUserEvent(node.onEscape, node: node, row: row) } }
            else { focusedContent(content) }
        }
    }
    private func focusedContent(_ content: Content) -> some View {
        content.focused($focused)
            .onChange(of: model.interaction.focusRequest) { _, _ in if model.interaction.focusID == node.id { focused = true } }
            .onChange(of: focused) { _, value in
                model.dispatchUserEvent(value ? node.onFocus : node.onBlur, node: node, row: row,
                    event: model.valueEvent(node, value: .bool(value), row: row))
            }
    }
}

private struct NativeAppRating: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSLevelIndicator {
        let view = NSLevelIndicator(); view.levelIndicatorStyle = .rating; view.isEditable = true
        view.target = context.coordinator; view.action = #selector(Coordinator.changed(_:)); return view
    }
    func updateNSView(_ view: NSLevelIndicator, context: Context) {
        context.coordinator.parent = self; view.isEnabled = enabled
        view.minValue = node.configuration?.minimum ?? 0; view.maxValue = node.configuration?.maximum ?? 5
        view.doubleValue = model.inputValue(node)?.number ?? 0
        view.setAccessibilityLabel(node.textKey.map(model.text) ?? "")
    }
    @MainActor final class Coordinator: NSObject {
        var parent: NativeAppRating
        init(_ parent: NativeAppRating) { self.parent = parent }
        @objc func changed(_ sender: NSLevelIndicator) { parent.model.userSetValue(.number(sender.doubleValue.rounded()), node: parent.node, row: parent.row) }
    }
}

private struct NativeAppTokenInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSTokenField {
        let view = NSTokenField(); view.delegate = context.coordinator; view.tokenStyle = .rounded
        view.target = context.coordinator; view.action = #selector(Coordinator.commit(_:)); return view
    }
    func updateNSView(_ view: NSTokenField, context: Context) {
        context.coordinator.parent = self; view.isEnabled = enabled
        let tokens = model.inputValue(node)?.array?.map(\.string) ?? []
        if (view.objectValue as? [String]) != tokens { view.objectValue = tokens }
        view.placeholderString = (node.configuration?.advanced?.editor?.placeholderKey ?? node.textKey).map(model.text)
        view.isEditable = enabled && node.configuration?.advanced?.editor?.readOnly != true
        if model.interaction.focusID == node.id, context.coordinator.focusRequest != model.interaction.focusRequest, enabled {
            context.coordinator.focusRequest = model.interaction.focusRequest; view.window?.makeFirstResponder(view)
        }
    }
    @MainActor final class Coordinator: NSObject, NSTokenFieldDelegate {
        var parent: NativeAppTokenInput
        var focusRequest: UUID?
        init(_ parent: NativeAppTokenInput) { self.parent = parent }
        @objc func commit(_ sender: NSTokenField) {
            let tokens = (sender.objectValue as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var seen: Set<String> = []
            parent.model.userSetValue(.array(tokens.filter { seen.insert($0).inserted }.map(NativeAppValue.string)), node: parent.node, row: parent.row)
        }
        func controlTextDidBeginEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onFocus, node: parent.node, row: parent.row) }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let action = parent.node.onEscape { parent.model.dispatchUserEvent(action, node: parent.node, row: parent.row); return true }; return false
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            parent.model.dispatchUserEvent(parent.node.onBlur, node: parent.node, row: parent.row)
            if let view = notification.object as? NSTokenField { commit(view) }
            if (notification.userInfo?["NSTextMovement"] as? Int) == NSReturnTextMovement { parent.model.submit(parent.node, row: parent.row) }
        }
        func tokenField(_ tokenField: NSTokenField, completionsForSubstring substring: String, indexOfToken tokenIndex: Int, indexOfSelectedItem selectedIndex: UnsafeMutablePointer<Int>?) -> [Any]? {
            parent.model.choices(for: parent.node).map(\.title).filter { $0.localizedCaseInsensitiveContains(substring) }
        }
    }
}

private struct NativeAppPath: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSPathControl {
        let view = NSPathControl(); view.isEditable = false; view.pathStyle = .standard
        view.target = context.coordinator; view.doubleAction = #selector(Coordinator.selected); return view
    }
    func updateNSView(_ view: NSPathControl, context: Context) {
        context.coordinator.parent = self; view.isEnabled = enabled
        let id = UUID(uuidString: model.inputValue(node)?.string ?? "")
        if let id, let url = model.selectedFolders[id] { view.url = url }
        else if let name = model.availableFiles.first(where: { $0.id == id })?.name ?? model.previewFiles.first(where: { $0.id == id })?.name { view.url = URL(fileURLWithPath: "/" + name) }
        else { view.url = nil }
    }
    @MainActor final class Coordinator: NSObject {
        var parent: NativeAppPath
        init(_ parent: NativeAppPath) { self.parent = parent }
        @objc func selected() { parent.model.dispatchUserEvent(parent.node.onSelect, node: parent.node) }
    }
}
