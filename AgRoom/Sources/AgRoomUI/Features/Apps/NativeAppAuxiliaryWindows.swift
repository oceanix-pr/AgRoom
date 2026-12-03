import AppKit
import SwiftUI
import AgRoomCore

/// All auxiliary windows share the installation's fixed-space runtime and approval flow.
struct NativeAppAuxiliaryWindows: NSViewRepresentable {
    let model: NativeAppRuntime
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let nodes = model.definition.allNodes.filter { $0.type == .window }
        let state = nodes.map { (node: $0, opened: model.inputValue($0) == .bool(true), visible: model.isVisible($0), frame: $0.configuration?.advanced?.window?.frameKey.flatMap { model.values[$0] }) }
        let active = model.isActive && model.isReady && !model.preview, busy = model.isBusy
        context.coordinator.update(state, active: active, busy: busy)
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.closeAll() }
    @MainActor final class Coordinator: NSObject, NSWindowDelegate {
        weak var model: NativeAppRuntime?
        var windows: [String: NSWindow] = [:]
        var updating = false
        init(model: NativeAppRuntime) { self.model = model }
        func update(_ state: [(node: NativeAppDefinition.Node, opened: Bool, visible: Bool, frame: NativeAppValue?)], active: Bool, busy: Bool) {
            guard let model else { closeAll(); return }
            updating = true; defer { updating = false }
            for item in state {
                let node = item.node
                guard active, item.opened, item.visible else {
                    if let window = windows.removeValue(forKey: node.id) { window.delegate = nil; window.close() }
                    continue
                }
                let options = node.configuration?.advanced?.window ?? .init()
                if windows[node.id] == nil {
                    var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
                    if options.resizable != false { style.insert(.resizable) }
                    let rectangle = NSRect(x: 0, y: 0, width: options.width ?? 700, height: options.height ?? 500)
                    let window: NSWindow = options.inspector == true ? NSPanel(contentRect: rectangle, styleMask: style, backing: .buffered, defer: false) : NSWindow(contentRect: rectangle, styleMask: style, backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false; window.delegate = self
                    window.title = node.textKey.map(model.text) ?? ""
                    window.minSize = NSSize(width: options.minWidth ?? 320, height: options.minHeight ?? 240)
                    if let panel = window as? NSPanel { panel.isFloatingPanel = true; panel.hidesOnDeactivate = true }
                    window.contentView = NSHostingView(rootView: NativeAppAuxiliaryContent(node: node, model: model))
                    window.center(); windows[node.id] = window
                    if let frame = item.frame { apply(frame, to: window) }
                    window.makeKeyAndOrderFront(nil)
                } else if let frame = item.frame, let window = windows[node.id] { apply(frame, to: window) }
                windows[node.id]?.standardWindowButton(.closeButton)?.isEnabled = !busy
            }
        }
        private func apply(_ value: NativeAppValue, to window: NSWindow) {
            guard let object = value.object, let x = object["x"]?.number, let y = object["y"]?.number, let width = object["width"]?.number, let height = object["height"]?.number else { return }
            var frame = NSRect(x: x, y: y, width: width, height: height)
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersection(frame).width >= 80 && $0.visibleFrame.intersection(frame).height >= 80 }), let screen = NSScreen.main { frame.origin = NSPoint(x: screen.visibleFrame.midX - width / 2, y: screen.visibleFrame.midY - height / 2) }
            if window.frame != frame { window.setFrame(frame, display: true) }
        }
        func windowShouldClose(_ sender: NSWindow) -> Bool { model?.isBusy != true }
        func windowWillClose(_ notification: Notification) {
            guard !updating, let window = notification.object as? NSWindow, let id = windows.first(where: { $0.value === window })?.key, let model, let node = model.definition.allNodes.first(where: { $0.id == id }) else { return }
            windows.removeValue(forKey: id); model.userSetValue(.bool(false), node: node)
        }
        func windowDidResize(_ notification: Notification) { saveFrame(notification) }
        func windowDidMove(_ notification: Notification) { saveFrame(notification) }
        private func saveFrame(_ notification: Notification) {
            guard !updating, let model, !model.isBusy, let window = notification.object as? NSWindow, let id = windows.first(where: { $0.value === window })?.key,
                  let key = model.definition.allNodes.first(where: { $0.id == id })?.configuration?.advanced?.window?.frameKey else { return }
            let f = window.frame
            model.setValue(.object(["x": .number(f.minX), "y": .number(f.minY), "width": .number(f.width), "height": .number(f.height)]), key: key)
        }
        func closeAll() {
            updating = true
            for window in windows.values { window.delegate = nil; window.close() }
            windows = [:]; updating = false
        }
    }
}

private struct NativeAppAuxiliaryContent: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { ForEach(node.children ?? []) { NativeAppNodeView(node: $0, model: model) } }.padding(16)
        }.disabled(!model.isActive || !model.isReady || model.isBusy)
    }
}
