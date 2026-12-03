import AppKit
import CoreText
import SwiftUI
import AgRoomCore

struct NativeAppInputControl: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    private var label: String { node.textKey.map(model.text) ?? "" }
    private var config: NativeAppControlConfiguration { node.configuration ?? .init() }
    private var string: Binding<String> {
        Binding(get: { model.inputValue(node)?.string ?? "" }, set: { model.userSetValue(.string($0), node: node, row: row) })
    }
    private var number: Binding<Double> {
        Binding(get: { model.inputValue(node)?.number ?? 0 }, set: { model.userSetValue(.number($0), node: node, row: row) })
    }
    private var range: ClosedRange<Double> {
        let minimum = node.type == .datePicker ? Date.distantPast.timeIntervalSince1970 : -Double.greatestFiniteMagnitude
        let maximum = node.type == .datePicker ? Date.distantFuture.timeIntervalSince1970 : Double.greatestFiniteMagnitude
        return (config.minimum ?? minimum)...(config.maximum ?? maximum)
    }
    private var formatter: NumberFormatter {
        let formatter = NumberFormatter()
        formatter.numberStyle = switch config.advanced?.number?.style { case "currency": .currency; case "percent": .percent; case "scientific": .scientific; default: .decimal }
        if let currency = config.advanced?.number?.currencyCode { formatter.currencyCode = currency }
        formatter.usesGroupingSeparator = config.advanced?.number?.grouping ?? true
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = config.precision ?? 2
        formatter.minimum = config.minimum.map(NSNumber.init(value:))
        formatter.maximum = config.maximum.map(NSNumber.init(value:))
        return formatter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            input
            if let message = model.validationIssue(node) {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var input: some View {
        switch node.type {
        case .numberField:
            HStack {
                Text(label)
                TextField(label, value: number, formatter: formatter).textFieldStyle(.roundedBorder).modifier(NativeAppFocusEvents(node: node, model: model, row: row, direct: true))
                    .labelsHidden().accessibilityLabel(label)
                if let key = config.unitKey { Text(model.text(key)).foregroundStyle(.secondary) }
            }
        case .slider:
            VStack(alignment: .leading) {
                HStack { Text(label); Spacer(); Text(formattedNumber).monospacedDigit() }
                Slider(value: number, in: range, step: config.step ?? 0.01)
                    .accessibilityLabel(label)
            }
        case .stepper:
            Stepper(value: number, in: range, step: config.step ?? 1) {
                HStack { Text(label); Spacer(); Text(formattedNumber).monospacedDigit() }
            }
        case .datePicker:
            dateInput
        case .colorPicker:
            colorInput
        case .fontPicker:
            fontInput
        default: remainingInput
        }
    }
    @ViewBuilder private var dateInput: some View {
        if config.advanced?.date?.style == "graphical" { datePicker.datePickerStyle(.graphical) }
        else if config.advanced?.date?.style == "field" { datePicker.datePickerStyle(.field) }
        else { datePicker }
    }
    private var datePicker: some View {
            DatePicker(label, selection: Binding(get: { Date(timeIntervalSince1970: number.wrappedValue) },
                set: { number.wrappedValue = $0.timeIntervalSince1970 }),
                in: Date(timeIntervalSince1970: range.lowerBound)...Date(timeIntervalSince1970: range.upperBound),
                displayedComponents: dateComponents)
                .environment(\.timeZone, config.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current)
        }
    private var colorInput: some View {
            ColorPicker(label, selection: Binding(get: { Self.color(string.wrappedValue) }, set: {
                let color = NSColor($0).usingColorSpace(.sRGB) ?? .black
                let bytes = [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent].map { Int((min(1, max(0, $0)) * 255).rounded()) }
                string.wrappedValue = "#" + bytes.map { String(format: "%02X", $0) }.joined()
            }), supportsOpacity: true)
        }
    private var fontInput: some View {
            HStack {
                Text(label)
                NativeAppFontButton(name: string, generation: model.generation, active: model.isActive)
                if let key = config.fileStateKey {
                    Button(L.string("apps.control.fontFile")) { model.importFontFile(name: string.wrappedValue, stateKey: key) }
                        .disabled(NSFont(name: string.wrappedValue, size: 18) == nil)
                }
            }
        }
    @ViewBuilder private var remainingInput: some View {
        switch node.type {
        case .comboBox:
            HStack {
                Text(label)
                NativeAppComboInput(value: string, options: model.choices(for: node), node: node, model: model, row: row,
                                    submit: { model.submit(node, row: row) }).frame(minWidth: 160)
            }
        case .searchField:
            NativeAppSearchInput(label: label, value: string, node: node, model: model, row: row, submit: { model.submit(node, row: row) }).frame(height: 24)
        case .secureField:
            SecureField(label, text: string).textFieldStyle(.roundedBorder).modifier(NativeAppFocusEvents(node: node, model: model, row: row, direct: true))
        case .picker:
            switch config.pickerStyle ?? "menu" {
            case "segmented": picker.pickerStyle(.segmented)
            case "radio": picker.pickerStyle(.radioGroup)
            default: picker.pickerStyle(.menu)
            }
        case .multiPicker:
            VStack(alignment: .leading, spacing: 6) {
                Text(label).font(.headline)
                ForEach(model.choices(for: node), id: \.id) { option in
                    Toggle(option.title, isOn: Binding(get: {
                        model.inputValue(node)?.array?.contains(.string(option.id)) == true
                    }, set: { selected in
                        var values = model.inputValue(node)?.array ?? []
                        values.removeAll { $0 == .string(option.id) }
                        if selected { values.append(.string(option.id)) }
                        model.userSetValue(.array(values), node: node, row: row)
                    })).toggleStyle(.checkbox)
                }
            }
        default: EmptyView()
        }
    }

    private var picker: some View {
        Picker(label, selection: string) {
            if node.source != nil || model.definition.controlValue(node) == .string("") || string.wrappedValue.isEmpty {
                Text(L.string("apps.control.choose")).tag("")
            }
            if !string.wrappedValue.isEmpty, !model.choices(for: node).contains(where: { $0.id == string.wrappedValue }) {
                Text(string.wrappedValue).tag(string.wrappedValue)
            }
            ForEach(model.choices(for: node), id: \.id) { option in Text(option.title).tag(option.id) }
        }
    }
    private var formattedNumber: String {
        (formatter.string(from: NSNumber(value: number.wrappedValue)) ?? "") + (config.unitKey.map { " " + model.text($0) } ?? "")
    }
    private var dateComponents: DatePickerComponents {
        switch config.dateComponents {
        case "date": .date
        case "time": .hourAndMinute
        default: [.date, .hourAndMinute]
        }
    }
    static func nsColor(_ hex: String) -> NSColor { NSColor(color(hex)) }
    static func color(_ hex: String) -> Color {
        let digits = String(hex.dropFirst())
        guard let value = UInt64(digits, radix: 16) else { return .black }
        let rgba = digits.count == 6 ? (value << 8) | 255 : value
        return Color(.sRGB, red: Double((rgba >> 24) & 255) / 255, green: Double((rgba >> 16) & 255) / 255,
                     blue: Double((rgba >> 8) & 255) / 255, opacity: Double(rgba & 255) / 255)
    }
}

private struct NativeAppComboInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var value: String
    let options: [(id: String, title: String)]
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    let submit: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSComboBox {
        let view = NSComboBox()
        view.completes = true
        view.delegate = context.coordinator
        return view
    }
    func updateNSView(_ view: NSComboBox, context: Context) {
        context.coordinator.parent = self
        view.isEnabled = isEnabled
        if model.interaction.focusID == node.id, context.coordinator.focusRequest != model.interaction.focusRequest, isEnabled {
            context.coordinator.focusRequest = model.interaction.focusRequest; view.window?.makeFirstResponder(view)
        }
        let titles = options.map(\.title)
        if view.objectValues.compactMap({ $0 as? String }) != titles {
            view.removeAllItems(); view.addItems(withObjectValues: titles)
        }
        let displayed = options.first { $0.id == value }?.title ?? value
        if view.stringValue != displayed { view.stringValue = displayed }
    }
    @MainActor final class Coordinator: NSObject, NSComboBoxDelegate {
        var focusRequest: UUID?
        var parent: NativeAppComboInput
        init(_ parent: NativeAppComboInput) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onFocus, node: parent.node, row: parent.row) }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let action = parent.node.onEscape { parent.model.dispatchUserEvent(action, node: parent.node, row: parent.row); return true }; return false
        }
        func controlTextDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSComboBox else { return }
            parent.value = view.stringValue
        }
        func comboBoxSelectionDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSComboBox,
                  parent.options.indices.contains(view.indexOfSelectedItem) else { return }
            parent.value = parent.options[view.indexOfSelectedItem].id
        }
        func controlTextDidEndEditing(_ notification: Notification) {
            parent.model.dispatchUserEvent(parent.node.onBlur, node: parent.node, row: parent.row)
            if (notification.userInfo?["NSTextMovement"] as? Int) == NSReturnTextMovement { parent.submit() }
        }
    }
}

private struct NativeAppSearchInput: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let label: String
    @Binding var value: String
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    var row: HostDataRow?
    let submit: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSSearchField {
        let view = NSSearchField()
        view.delegate = context.coordinator
        view.target = context.coordinator
        view.action = #selector(Coordinator.submitSearch)
        return view
    }
    func updateNSView(_ view: NSSearchField, context: Context) {
        context.coordinator.parent = self
        view.isEnabled = isEnabled
        if model.interaction.focusID == node.id, context.coordinator.focusRequest != model.interaction.focusRequest, isEnabled {
            context.coordinator.focusRequest = model.interaction.focusRequest; view.window?.makeFirstResponder(view)
        }
        view.placeholderString = label
        view.setAccessibilityLabel(label)
        if view.stringValue != value { view.stringValue = value }
    }
    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var focusRequest: UUID?
        var parent: NativeAppSearchInput
        init(_ parent: NativeAppSearchInput) { self.parent = parent }
        func controlTextDidBeginEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onFocus, node: parent.node, row: parent.row) }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let action = parent.node.onEscape { parent.model.dispatchUserEvent(action, node: parent.node, row: parent.row); return true }; return false
        }
        func controlTextDidChange(_ notification: Notification) {
            if let view = notification.object as? NSSearchField { parent.value = view.stringValue }
        }
        func controlTextDidEndEditing(_ notification: Notification) { parent.model.dispatchUserEvent(parent.node.onBlur, node: parent.node, row: parent.row) }
        @objc func submitSearch() { parent.submit() }
    }
}

private struct NativeAppFontButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Binding var name: String
    let generation: UUID
    let active: Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSButton {
        NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.choose))
    }
    func updateNSView(_ view: NSButton, context: Context) {
        if !active || !isEnabled || context.coordinator.parent.generation != generation { context.coordinator.close() }
        context.coordinator.parent = self
        view.title = NSFont(name: name, size: 13)?.displayName ?? L.string("apps.control.font")
        view.isEnabled = active && isEnabled
    }
    static func dismantleNSView(_ view: NSButton, coordinator: Coordinator) { coordinator.close() }
    @MainActor final class Coordinator: NSObject {
        var parent: NativeAppFontButton
        private var openedGeneration: UUID?
        init(_ parent: NativeAppFontButton) { self.parent = parent }
        @objc func choose() {
            guard parent.active, parent.isEnabled else { return }
            openedGeneration = parent.generation
            let manager = NSFontManager.shared
            manager.target = self
            manager.action = #selector(changeFont(_:))
            manager.setSelectedFont(NSFont(name: parent.name, size: 18) ?? .systemFont(ofSize: 18), isMultiple: false)
            manager.orderFrontFontPanel(nil)
        }
        @objc func changeFont(_ sender: NSFontManager) {
            guard parent.active, parent.isEnabled, openedGeneration == parent.generation else { close(); return }
            parent.name = sender.convert(NSFont(name: parent.name, size: 18) ?? .systemFont(ofSize: 18)).fontName
        }
        func close() {
            openedGeneration = nil
            if NSFontManager.shared.target as AnyObject? === self {
                NSFontPanel.shared.orderOut(nil)
                NSFontManager.shared.target = nil
            }
        }
    }
}
