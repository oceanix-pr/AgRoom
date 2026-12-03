import AppKit
import CoreText
import SwiftUI
import AgRoomCore

@MainActor extension NativeAppFontDescriptor {
    var nativeFont: NSFont {
        let selected = (name.isEmpty || name.hasPrefix(".")) ? NSFont.systemFont(ofSize: size) : NSFont(name: name, size: size) ?? .systemFont(ofSize: size)
        var attributes = selected.fontDescriptor.fontAttributes
        if let weight { attributes[.traits] = [NSFontDescriptor.TraitKey.weight: weight] }
        if let variations {
            var values: [NSNumber: NSNumber] = [:]
            for (tag, value) in variations {
                let identifier = tag.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                values[NSNumber(value: identifier)] = NSNumber(value: value)
            }
            attributes[.variation] = values
        }
        var font = NSFont(descriptor: NSFontDescriptor(fontAttributes: attributes), size: size) ?? selected
        if let bold { font = bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : NSFontManager.shared.convert(font, toNotHaveTrait: .boldFontMask) }
        if let italic { font = italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : NSFontManager.shared.convert(font, toNotHaveTrait: .italicFontMask) }
        return font
    }
    @MainActor static func capturing(_ font: NSFont) -> Self {
        var value = Self(name: font.fontName.hasPrefix(".") ? "" : font.fontName, size: font.pointSize)
        let traits = NSFontManager.shared.traits(of: font)
        value.bold = traits.contains(.boldFontMask); value.italic = traits.contains(.italicFontMask)
        if let weight = (font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? NSNumber { value.weight = weight.doubleValue }
        if let variations = font.fontDescriptor.object(forKey: .variation) as? [NSNumber: NSNumber] {
            var values: [String: Double] = [:]
            for (identifier, number) in variations {
                let tag = identifier.uint32Value
                let bytes = [UInt8((tag >> 24) & 255), UInt8((tag >> 16) & 255), UInt8((tag >> 8) & 255), UInt8(tag & 255)]
                if bytes.allSatisfy({ (32...126).contains($0) }) { values[String(decoding: bytes, as: UTF8.self)] = number.doubleValue }
            }
            if !values.isEmpty { value.variations = values }
        }
        return value
    }
}

struct NativeAppFontEditor: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var row: HostDataRow?
    private var descriptor: NativeAppFontDescriptor { (try? NativeAppFontDescriptor.parse(model.inputValue(node) ?? .null)) ?? .init() }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(node.textKey.map(model.text) ?? "").font(.headline)
                NativeAppDescriptorFontButton(descriptor: descriptor, active: model.isActive, generation: model.generation) { next in
                    var selected = next
                    selected.color = descriptor.color; selected.underline = descriptor.underline; selected.strikethrough = descriptor.strikethrough
                    selected.alignment = descriptor.alignment; selected.lineSpacing = descriptor.lineSpacing
                    set(selected)
                }
            }
            Stepper(L.format("apps.font.size", Int(descriptor.size)), value: field(\.size), in: 4...288, step: 1)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))], alignment: .leading) {
                Toggle(L.string("apps.font.bold"), isOn: flag(\.bold)).toggleStyle(.checkbox)
                Toggle(L.string("apps.font.italic"), isOn: flag(\.italic)).toggleStyle(.checkbox)
                Toggle(L.string("apps.font.underline"), isOn: flag(\.underline)).toggleStyle(.checkbox)
                Toggle(L.string("apps.font.strike"), isOn: flag(\.strikethrough)).toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 8) {
                Picker(L.string("apps.font.alignment"), selection: Binding(get: { descriptor.alignment ?? "leading" }, set: { value in var next = descriptor; next.alignment = value; set(next) })) {
                    ForEach(["leading", "center", "trailing", "justified"], id: \.self) { Text(L.string("apps.font." + $0)).tag($0) }
                }
                Stepper(L.string("apps.font.lineSpacing"), value: Binding(get: { descriptor.lineSpacing ?? 0 }, set: { value in var next = descriptor; next.lineSpacing = value; set(next) }), in: 0...96)
                ColorPicker(L.string("apps.font.color"), selection: Binding(get: { NativeAppInputControl.color(descriptor.color ?? "#222222FF") }, set: { color in
                    var next = descriptor; next.color = Self.hex(NSColor(color)); set(next)
                }))
            }
            if node.configuration?.advanced?.font?.allowsVariations != false {
                ForEach(axes) { axis in
                    HStack {
                        Text(axis.name).frame(minWidth: 90, alignment: .leading)
                        Slider(value: Binding(get: { descriptor.variations?[axis.id] ?? axis.defaultValue }, set: { value in
                            var next = descriptor; var variations = next.variations ?? [:]; variations[axis.id] = value; next.variations = variations; set(next)
                        }), in: axis.minimum...axis.maximum)
                    }
                }
            }
            if node.configuration?.advanced?.font?.showsPreview != false {
                Text(node.configuration?.advanced?.font?.sampleKey.map(model.text) ?? L.string("apps.font.sample"))
                    .font(Font(descriptor.nativeFont)).underline(descriptor.underline == true).strikethrough(descriptor.strikethrough == true)
                    .foregroundStyle(descriptor.color.map(NativeAppInputControl.color) ?? .primary)
                    .lineSpacing(descriptor.lineSpacing ?? 0).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: descriptor.alignment.nativeAlignment)
                    .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
    private func set(_ descriptor: NativeAppFontDescriptor) {
        do { model.userSetValue(try .encoding(descriptor), node: node, row: row) }
        catch { model.error = L.errorDescription(error) }
    }
    private func field(_ path: WritableKeyPath<NativeAppFontDescriptor, Double>) -> Binding<Double> {
        Binding(get: { descriptor[keyPath: path] }, set: { value in var next = descriptor; next[keyPath: path] = value; set(next) })
    }
    private func flag(_ path: WritableKeyPath<NativeAppFontDescriptor, Bool?>) -> Binding<Bool> {
        Binding(get: { descriptor[keyPath: path] == true }, set: { value in var next = descriptor; next[keyPath: path] = value; set(next) })
    }
    static func hex(_ color: NSColor) -> String {
        let color = color.usingColorSpace(.sRGB) ?? .black
        return "#" + [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent].map { String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded())) }.joined()
    }
    private struct Axis: Identifiable {
        let id: String, name: String
        let minimum: Double, maximum: Double, defaultValue: Double
    }
    private var axes: [Axis] {
        let font: CTFont
        if descriptor.name.isEmpty || descriptor.name.hasPrefix(".") {
            guard let system = CTFontCreateUIFontForLanguage(.system, descriptor.size, nil) else { return [] }; font = system
        } else { font = CTFontCreateWithName(descriptor.nativeFont.fontName as CFString, descriptor.size, nil) }
        guard let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] else { return [] }
        return axes.compactMap { entry in
            guard let id = entry[kCTFontVariationAxisIdentifierKey] as? NSNumber,
                  let minimum = (entry[kCTFontVariationAxisMinimumValueKey] as? NSNumber)?.doubleValue,
                  let maximum = (entry[kCTFontVariationAxisMaximumValueKey] as? NSNumber)?.doubleValue,
                  let defaultValue = (entry[kCTFontVariationAxisDefaultValueKey] as? NSNumber)?.doubleValue,
                  minimum.isFinite, maximum.isFinite, minimum < maximum else { return nil }
            let value = id.uint32Value
            let bytes = [UInt8((value >> 24) & 255), UInt8((value >> 16) & 255), UInt8((value >> 8) & 255), UInt8(value & 255)]
            guard bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
            let tag = String(decoding: bytes, as: UTF8.self)
            return Axis(id: tag, name: entry[kCTFontVariationAxisNameKey] as? String ?? tag, minimum: minimum, maximum: maximum, defaultValue: defaultValue)
        }
    }
}

private struct NativeAppDescriptorFontButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let descriptor: NativeAppFontDescriptor
    let active: Bool
    let generation: UUID
    let set: (NativeAppFontDescriptor) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSButton { NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.choose)) }
    func updateNSView(_ view: NSButton, context: Context) {
        if !active || !enabled || context.coordinator.parent.generation != generation { context.coordinator.close() }
        context.coordinator.parent = self; view.title = descriptor.nativeFont.displayName ?? L.string("apps.control.font")
        view.isEnabled = active && enabled
    }
    static func dismantleNSView(_ view: NSButton, coordinator: Coordinator) { coordinator.close() }
    @MainActor final class Coordinator: NSObject {
        var parent: NativeAppDescriptorFontButton
        var request: UUID?
        init(_ parent: NativeAppDescriptorFontButton) { self.parent = parent }
        @objc func choose() {
            guard parent.active, parent.enabled else { return }
            request = parent.generation
            let manager = NSFontManager.shared; manager.target = self; manager.action = #selector(changed(_:))
            manager.setSelectedFont(parent.descriptor.nativeFont, isMultiple: false); manager.orderFrontFontPanel(nil)
        }
        @objc func changed(_ manager: NSFontManager) {
            guard parent.active, parent.enabled, request == parent.generation else { close(); return }
            parent.set(.capturing(manager.convert(parent.descriptor.nativeFont)))
        }
        func close() {
            request = nil
            if NSFontManager.shared.target as AnyObject? === self { NSFontPanel.shared.orderOut(nil); NSFontManager.shared.target = nil }
        }
    }
}
