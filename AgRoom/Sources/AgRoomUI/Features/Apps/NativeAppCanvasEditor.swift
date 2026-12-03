import AppKit
import SwiftUI
import AgRoomCore

struct NativeAppCanvasEditor: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    @State private var localTool = "select"
    private var tools: [String] { ["select", "rectangle", "ellipse", "line", "freehand", "text", "image", "erase"] }
    private var tool: Binding<String> {
        Binding(get: { node.configuration?.advanced?.canvas?.toolKey.flatMap { model.values[$0]?.string } ?? localTool }, set: {
            if let key = node.configuration?.advanced?.canvas?.toolKey { model.setValue(.string($0), key: key) }
            else { localTool = $0 }
        })
    }
    private var toolPicker: some View {
        Picker(L.string("apps.canvas.tool"), selection: tool) { ForEach(tools, id: \.self) { Text(L.string("apps.canvas." + $0)).tag($0) } }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(node.textKey.map(model.text) ?? "").font(.headline)
            if node.configuration?.advanced?.canvas?.editable != false {
                ViewThatFits(in: .horizontal) { toolPicker.pickerStyle(.segmented); toolPicker.pickerStyle(.menu) }
            }
            NativeAppCanvasSurface(node: node, model: model, tool: tool.wrappedValue)
                .frame(height: node.configuration?.height ?? 360)
        }
    }
}

private struct NativeAppCanvasSurface: NSViewRepresentable {
    @Environment(\.isEnabled) private var enabled
    let node: NativeAppDefinition.Node
    let model: NativeAppRuntime
    let tool: String
    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) {
        if !model.isActive { view.imageTask?.cancel(); view.images = [:]; view.dragScene = nil; view.imageSignature = "" }
        view.model = model; view.node = node; view.tool = tool
        view.setAccessibilityLabel(node.textKey.map(model.text) ?? "")
        view.editable = enabled && model.isReady && model.isActive && !model.isBusy && node.configuration?.advanced?.canvas?.editable != false
        if let scene = model.inputValue(node).flatMap({ try? NativeAppCanvasScene.parse($0) }), scene != view.scene {
            view.scene = scene; view.dragScene = nil; view.needsDisplay = true
        }
        if model.isActive { view.loadImages() }
        if view.focusRequest != model.interaction.focusRequest, model.interaction.focusID == node.id, enabled {
            view.focusRequest = model.interaction.focusRequest; view.window?.makeFirstResponder(view)
        }
    }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.imageTask?.cancel(); view.model = nil }

    @MainActor final class Surface: NSView {
        weak var model: NativeAppRuntime?
        var node: NativeAppDefinition.Node?
        var scene = NativeAppCanvasScene(), dragScene: NativeAppCanvasScene?
        var tool = "select", editable = false
        var selected: String?, start = NSPoint.zero, resize = false, focusRequest: UUID?
        var images: [String: NSImage] = [:], imageSignature = ""
        var imageTask: Task<Void, Never>?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        private var scale: CGFloat { max(0.001, min(bounds.width / scene.width, bounds.height / scene.height)) }
        override func becomeFirstResponder() -> Bool { if let node { model?.dispatchUserEvent(node.onFocus, node: node) }; return true }
        override func resignFirstResponder() -> Bool { if let node { model?.dispatchUserEvent(node.onBlur, node: node) }; return true }
        func loadImages() {
            guard let model else { return }
            let references = Set(scene.items.compactMap(\.file))
            let signature = model.generation.uuidString + references.sorted().map { $0 + model.mediaSignature(reference: $0) }.joined()
            guard signature != imageSignature else { return }
            imageSignature = signature; imageTask?.cancel(); images = images.filter { references.contains($0.key) }
            let generation = model.generation
            imageTask = Task { [weak self, weak model] in
                for reference in references.sorted() {
                    guard let model else { return }
                    do {
                        let data = try await model.mediaBytes(reference: reference)
                        let pixels = try await NativeAppImageDecoder.shared.thumbnail(data)
                        try Task.checkCancellation()
                        guard let self, model.isActive, model.generation == generation, imageSignature == signature else { return }
                        images[reference] = NativeAppInputImage(name: reference, thumbnail: pixels).image; needsDisplay = true
                    } catch { if Task.isCancelled { return } }
                }
            }
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlBackgroundColor.setFill(); bounds.fill()
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.saveGState(); context.scaleBy(x: scale, y: scale)
            let current = dragScene ?? scene
            NativeAppInputControl.nsColor(current.background ?? "#FFFFFFFF").setFill()
            NSRect(x: 0, y: 0, width: current.width, height: current.height).fill()
            for item in current.items {
                context.saveGState()
                let box = NSRect(x: item.x, y: item.y, width: item.width, height: item.height)
                context.translateBy(x: box.midX, y: box.midY); context.rotate(by: (item.rotation ?? 0) * .pi / 180); context.translateBy(x: -box.midX, y: -box.midY)
                let path: NSBezierPath
                switch item.type {
                case .ellipse: path = NSBezierPath(ovalIn: box)
                case .rectangle: path = NSBezierPath(roundedRect: box, xRadius: item.cornerRadius ?? 0, yRadius: item.cornerRadius ?? 0)
                case .line: path = NSBezierPath(); path.move(to: box.origin); path.line(to: NSPoint(x: box.maxX, y: box.maxY))
                case .polyline:
                    path = NSBezierPath()
                    for (index, point) in (item.points ?? []).enumerated() { if index == 0 { path.move(to: NSPoint(x: point.x, y: point.y)) } else { path.line(to: NSPoint(x: point.x, y: point.y)) } }
                case .text:
                    let descriptor = item.font ?? .init()
                    (item.text ?? "" as String).draw(in: box, withAttributes: [.font: descriptor.nativeFont, .foregroundColor: NativeAppInputControl.nsColor(descriptor.color ?? item.fill ?? "#222222FF")])
                    context.restoreGState(); continue
                case .image:
                    if let image = images[item.file ?? ""] { image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
                    else { NSColor.secondaryLabelColor.setStroke(); NSBezierPath(rect: box).stroke() }
                    context.restoreGState(); continue
                }
                if let fill = item.fill, item.type != .line && item.type != .polyline { NativeAppInputControl.nsColor(fill).setFill(); path.fill() }
                NativeAppInputControl.nsColor(item.stroke ?? "#303030FF").setStroke(); path.lineWidth = item.lineWidth ?? 2; path.stroke()
                context.restoreGState()
            }
            if let item = current.items.first(where: { $0.id == selected }) {
                NSColor.controlAccentColor.setStroke(); let box = NSRect(x: item.x, y: item.y, width: item.width, height: item.height)
                let path = NSBezierPath(rect: box.insetBy(dx: -2 / scale, dy: -2 / scale)); path.lineWidth = 1 / scale; path.stroke()
                if item.type != .polyline { NSColor.controlAccentColor.setFill(); NSRect(x: box.maxX - 4 / scale, y: box.maxY - 4 / scale, width: 8 / scale, height: 8 / scale).fill() }
            }
            context.restoreGState()
        }
        private func point(_ event: NSEvent) -> NSPoint {
            let p = convert(event.locationInWindow, from: nil)
            return NSPoint(x: max(0, min(scene.width, p.x / scale)), y: max(0, min(scene.height, p.y / scale)))
        }
        override func mouseDown(with event: NSEvent) {
            guard let model, let node, model.canInteract(node) else { return }
            window?.makeFirstResponder(self); start = point(event); dragScene = nil
            let hit = scene.items.reversed().first { NSRect(x: $0.x, y: $0.y, width: max($0.width, 6 / scale), height: max($0.height, 6 / scale)).insetBy(dx: -4 / scale, dy: -4 / scale).contains(start) }
            if tool == "select" || !editable { selected = hit?.id }
            if event.clickCount == 2 { model.dispatchUserEvent(node.onDoubleClick, node: node, event: eventValue(start)) }
            if editable {
                if tool == "erase" { var next = scene; next.items.removeAll { $0.id == hit?.id }; commit(next) }
                else if tool == "select" {
                    if let hit { resize = hit.type != .polyline && hypot(start.x - hit.x - hit.width, start.y - hit.y - hit.height) < 10 / scale }
                } else if scene.items.count < 128 {
                    var next = scene
                    let kind: NativeAppCanvasScene.Item.Kind = tool == "freehand" ? .polyline : .init(rawValue: tool) ?? .rectangle
                    var item = NativeAppCanvasScene.Item(id: "item-" + UUID().uuidString.lowercased(), type: kind, x: start.x, y: start.y, width: 0, height: 0)
                    item.fill = kind == .line || kind == .polyline ? nil : "#B7D5FFFF"; item.stroke = "#2458AAFF"; item.lineWidth = 2
                    if kind == .polyline { item.points = [.init(x: start.x, y: start.y), .init(x: start.x, y: start.y)] }
                    if kind == .text { item.text = node.configuration?.advanced?.canvas?.textKey.flatMap { model.values[$0]?.string } ?? L.string("apps.canvas.text"); item.width = min(160, scene.width - start.x); item.height = min(40, scene.height - start.y) }
                    if kind == .image {
                        guard let file = node.configuration?.advanced?.canvas?.imageKey.flatMap({ model.values[$0]?.string }), !file.isEmpty else { model.error = L.string("apps.script.selectFile"); return }
                        item.file = file; item.width = min(180, scene.width - start.x); item.height = min(120, scene.height - start.y)
                    }
                    next.items.append(item); selected = item.id; dragScene = next
                }
            }
            model.dispatchUserEvent(node.onSelect, node: node, event: eventValue(start)); needsDisplay = true
        }
        override func mouseDragged(with event: NSEvent) {
            guard editable, let selected, let original = scene.items.first(where: { $0.id == selected }) ?? dragScene?.items.last else { return }
            let p = point(event); var next = dragScene ?? scene
            guard let index = next.items.firstIndex(where: { $0.id == selected }) else { return }
            if tool == "select" {
                if resize { next.items[index].width = max(1, p.x - original.x); next.items[index].height = max(1, p.y - original.y) }
                else {
                    let dx = max(-original.x, min(scene.width - original.x - original.width, p.x - start.x)), dy = max(-original.y, min(scene.height - original.y - original.height, p.y - start.y))
                    next.items[index].x = original.x + dx; next.items[index].y = original.y + dy
                    next.items[index].points = original.points?.map { .init(x: $0.x + dx, y: $0.y + dy) }
                }
            } else if tool == "freehand" {
                if (next.items[index].points?.count ?? 0) < 128 { next.items[index].points?.append(.init(x: p.x, y: p.y)) }
                let points = next.items[index].points ?? []
                next.items[index].x = points.map(\.x).min() ?? 0; next.items[index].y = points.map(\.y).min() ?? 0
                next.items[index].width = (points.map(\.x).max() ?? 0) - next.items[index].x; next.items[index].height = (points.map(\.y).max() ?? 0) - next.items[index].y
            } else if tool != "text" && tool != "image" {
                next.items[index].x = min(start.x, p.x); next.items[index].y = min(start.y, p.y)
                next.items[index].width = abs(p.x - start.x); next.items[index].height = abs(p.y - start.y)
            }
            dragScene = next; needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) { if let next = dragScene { commit(next) }; dragScene = nil; needsDisplay = true }
        override func keyDown(with event: NSEvent) {
            guard let model, let node else { return }
            if event.keyCode == 53 { dragScene = nil; selected = nil; needsDisplay = true; model.dispatchUserEvent(node.onEscape, node: node); return }
            guard editable, let selected, let index = scene.items.firstIndex(where: { $0.id == selected }) else { super.keyDown(with: event); return }
            var next = scene
            if [51, 117].contains(event.keyCode) { next.items.remove(at: index); self.selected = nil; commit(next) }
            else { super.keyDown(with: event) }
        }
        private func commit(_ value: NativeAppCanvasScene) {
            guard let model, let node else { return }
            do { try value.validate(); model.userSetValue(try .encoding(value), node: node) }
            catch { model.error = L.errorDescription(error) }
        }
        private func eventValue(_ point: NSPoint) -> [String: NativeAppValue] {
            var event = node.map { model?.valueEvent($0, value: model?.inputValue($0)) ?? [:] } ?? [:]
            event["point"] = .object(["x": .number(point.x), "y": .number(point.y)])
            event["selection"] = .array(selected.map { [.string($0)] } ?? []); return event
        }
    }
}
