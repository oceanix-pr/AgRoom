import AgRoomCore
import AppKit
import SwiftUI

/// Persistent animated desktop cursor overlay owned by ForegroundInteractions.
/// Shows on desktop for foreground actions (unless cursor style is hidden) and for
/// background actions when cursor style is `.desktop`, with smooth glide and post-action dwell.
@MainActor
final class ComputerDesktopCursor {
    private var panel: NSPanel?
    private var lastPoint: CGPoint?
    private var fadeTask: Task<Void, Never>?
    private var lastAction = "click"
    nonisolated init() {}

    static func shouldShow(style: ComputerCursorStyle, foreground: Bool) -> Bool {
        switch style {
        case .hidden: false
        case .desktop: true
        case .preview: foreground
        }
    }

    func show(at point: CGPoint, action: String, foreground: Bool, space: AppSpace) {
        guard Self.shouldShow(style: ComputerCursorStyle.current(space), foreground: foreground) else {
            hideImmediately()
            return
        }
        guard let primary = NSScreen.screens.first else { return }
        fadeTask?.cancel()
        fadeTask = nil
        lastAction = action
        let at = CGPoint(x: point.x, y: primary.frame.height - point.y)
        let size: CGFloat = 48
        // Center the pulse ring on `at`; pointer tip sits right at the center.
        let targetFrame = CGRect(x: at.x - size / 2, y: at.y - size / 2, width: size, height: size)
        let pulseID = UUID()
        let rootView = ComputerDesktopCursorView(pulseID: pulseID, action: action)
        if let existing = panel {
            let host = NSHostingView(rootView: rootView)
            host.sizingOptions = []
            existing.contentView = host
            existing.alphaValue = 1
            existing.orderFrontRegardless()
            if lastPoint != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    existing.animator().setFrame(targetFrame, display: true)
                }
            } else {
                existing.setFrame(targetFrame, display: true)
            }
        } else {
            let overlay = Self.makeCursorPanel(targetFrame)
            let host = NSHostingView(rootView: rootView)
            host.sizingOptions = []
            overlay.contentView = host
            overlay.alphaValue = 1
            overlay.orderFrontRegardless()
            panel = overlay
        }
        lastPoint = point
    }

    func setVisible(_ visible: Bool, at point: CGPoint?, action: String) {
        if visible {
            fadeTask?.cancel()
            fadeTask = nil
            if let point, let primary = NSScreen.screens.first {
                let at = CGPoint(x: point.x, y: primary.frame.height - point.y)
                let size: CGFloat = 48
                let targetFrame = CGRect(x: at.x - size / 2, y: at.y - size / 2, width: size, height: size)
                if let existing = panel {
                    existing.alphaValue = 1
                    existing.setFrame(targetFrame, display: true)
                    existing.orderFrontRegardless()
                } else {
                    let overlay = Self.makeCursorPanel(targetFrame)
                    let host = NSHostingView(rootView: ComputerDesktopCursorView(pulseID: UUID(), action: action))
                    host.sizingOptions = []
                    overlay.contentView = host
                    overlay.alphaValue = 1
                    overlay.orderFrontRegardless()
                    panel = overlay
                }
                lastPoint = point
            } else {
                panel?.alphaValue = 1
                panel?.orderFrontRegardless()
            }
        } else {
            hideImmediately()
        }
    }

    func scheduleFadeOut(delay: Duration = .milliseconds(850)) {
        guard panel != nil else { return }
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, let activePanel = self.panel else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.hideImmediately()
                return
            }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                activePanel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.fadeTask != nil, !Task.isCancelled else { return }
                    self.hideImmediately()
                }
            })
        }
    }

    func hideImmediately() {
        fadeTask?.cancel()
        fadeTask = nil
        if let existing = panel {
            existing.orderOut(nil)
            existing.contentView = nil
            existing.close()
        }
        panel = nil
        lastPoint = nil
    }

    private static func makeCursorPanel(_ rect: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }
}

private struct ComputerDesktopCursorView: View {
    let pulseID: UUID
    let action: String
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.accentColor.opacity(expanded ? 0.0 : 0.85), lineWidth: 2.5)
                .frame(width: expanded ? 40 : 12, height: expanded ? 40 : 12)
                .animation(reducedMotion ? nil : .easeOut(duration: 0.45), value: expanded)
            Circle()
                .fill(Color.accentColor.opacity(0.22))
                .frame(width: 14, height: 14)
            Image(systemName: "cursorarrow.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .shadow(color: .white.opacity(0.95), radius: 1.5, x: 0, y: 0)
                .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 1)
                .offset(x: 6, y: 7)
        }
        .frame(width: 48, height: 48)
        .onAppear {
            expanded = false
            if !reducedMotion {
                withAnimation(.easeOut(duration: 0.45)) { expanded = true }
            }
        }
        .id(pulseID)
    }
}

/// Uses a nonactivating panel so the stop button never takes keyboard focus from the target.
@MainActor
final class ComputerControl {
    private let monitor = ComputerInterruption()
    private let run: InteractionRun
    private let registration = UUID()
    private var panel: NSPanel?
    private init(run: InteractionRun) { self.run = run }

    static func start(run: InteractionRun, plan: ComputerPlan, approved: ComputerObservation,
                      desktopCursor: ComputerDesktopCursor? = nil) throws -> ComputerControl {
        let control = ComputerControl(run: run)
        let background = plan.actions?.first?.executionMode == .background
        try control.monitor.start(run, background: background ? approved.target : nil)
        run.register(control.registration) { [weak control] in Task { @MainActor in control?.stop() } }
        do {
            try run.check()
            let cursor = ComputerCursorStyle.current(run.owner.space)
            if !background || cursor == .desktop {
                try control.show(plan: plan, approved: approved, desktopCursor: desktopCursor)
            }
            return control
        } catch { control.stop(); throw error }
    }

    private func show(plan: ComputerPlan, approved: ComputerObservation, desktopCursor: ComputerDesktopCursor?) throws {
        guard let primary = NSScreen.screens.first, let first = plan.actions?.first else { throw InteractionError.unavailable }
        let target = approved.target
        let rect = InteractionFrame.appKitRect(target.bounds, primaryHeight: primary.frame.height)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) ?? primary
        let area = screen.visibleFrame
        let point = try? first.point(in: approved)
        let at = point.map { CGPoint(x: $0.x, y: primary.frame.height - $0.y) }
        let width = min(414, area.width - 32)
        var frame = CGRect(x: area.maxX - width - 16, y: area.maxY - 102, width: width, height: 86)
        if let at, frame.insetBy(dx: -24, dy: -24).contains(at) { frame.origin.y = area.minY + 16 }
        let panel = Self.makePanel(frame)
        let followKey = ComputerCursorStyle.key(run.owner.space)
        let follow = ComputerCursorStyle.current(run.owner.space) == .desktop
        let actionName = first.kind.rawValue
        let status = ComputerStatus(target: target.bundle, action: actionName, run: run, follows: follow,
            toggle: { [weak desktopCursor] enabled in
                UserDefaults.standard.set((enabled ? ComputerCursorStyle.desktop : .preview).rawValue, forKey: followKey)
                desktopCursor?.setVisible(enabled, at: point, action: actionName)
            }, stop: { [weak self] in self?.stop() }, background: first.executionMode == .background)
            .environment(\.layoutDirection, LanguageManager.shared.layoutDirection)
        let host = NSHostingView(rootView: status)
        host.sizingOptions = []
        panel.contentView = host
        panel.orderFrontRegardless()
        self.panel = panel
    }

    static func makePanel(_ rect: CGRect) -> NSPanel {
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.animationBehavior = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .none : .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    func stop() {
        run.unregister(registration)
        monitor.stop()
        if let panel {
            panel.orderOut(nil); panel.contentView = nil; panel.close()
        }
        panel = nil
    }
}

struct ComputerStatus: View {
    let target: String
    let action: String
    let run: InteractionRun
    @State var follows: Bool
    let toggle: (Bool) -> Void
    let stop: () -> Void
    var background = false
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Label(L.string("computer.action." + action), systemImage: "cursorarrow.click.2")
                    .font(.headline).foregroundStyle(Color.accentColor)
                Text(verbatim: target).lineLimit(1).truncationMode(.middle).font(.caption)
            }
            Spacer(minLength: 4)
            Toggle(L.string("computer.follow"), isOn: $follows).toggleStyle(.checkbox)
                .onChange(of: follows) { _, value in toggle(value) }
            ComputerStopButton(background: background) {
                run.revoke(.stopRequested)
                stop()
            }
            .fixedSize()
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Keep the emergency action available on the very first click in an inactive panel.
private struct ComputerStopButton: NSViewRepresentable {
    let background: Bool
    let stop: () -> Void

    final class Button: NSButton {
        var onStop: (() -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        @objc func halt() { onStop?() }
    }

    func makeNSView(context: Context) -> Button {
        let button = Button()
        button.target = button
        button.action = #selector(Button.halt)
        button.bezelStyle = .rounded
        button.bezelColor = .systemRed
        button.refusesFirstResponder = true
        button.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.setAccessibilityIdentifier("computer.stop")
        return button
    }

    func updateNSView(_ button: Button, context: Context) {
        button.title = L.string("chat.stop")
        button.toolTip = L.string(background ? "computer.backgroundHelp" : "computer.interrupt")
        button.onStop = stop
    }

    static func dismantleNSView(_ button: Button, coordinator: ()) {
        button.onStop = nil
        button.target = nil
        button.action = nil
    }
}

/// One transient inspector per chat run. Only a thumbnail of the emitted,
/// redacted JPEG reaches this view. An AX observation needs no recording.
@MainActor
final class ComputerPreview: ObservableObject {
    struct Snapshot {
        let id: UUID
        let target: String
        let bounds: CGRect
        var controls: [CGRect]
        var image: CGImage?
        var point: CGPoint?
        var action: String?
        var path: [CGPoint]? = nil
    }
    var phase: String { history.last ?? "ready" }
    @Published private(set) var history: [String] = []
    func setPhase(_ value: String) {
        history = Array(history.suffix(7)) + [value]
    }
    @Published private(set) var snapshot: Snapshot?
    var onObserved: (@MainActor () -> Void)?
    nonisolated init() {}

    func observe(id: UUID, target: String, bounds: CGRect, controls: [CGRect], run: InteractionRun) {
        guard run.active, bounds.isUsable else { return }
        let visible = controls.compactMap { rect -> CGRect? in
            guard rect.isUsable else { return nil }
            let clipped = rect.intersection(bounds)
            return clipped.isUsable ? clipped : nil
        }
        snapshot = Snapshot(id: id, target: target, bounds: bounds, controls: visible)
        if ComputerCursorStyle.current(run.owner.space) == .preview {
            onObserved?()
        }
    }
    func attach(_ image: CGImage, id: UUID, bounds: CGRect, run: InteractionRun) {
        guard run.active, let previous = snapshot, previous.id == id, bounds.isUsable else { return }
        snapshot = Snapshot(id: id, target: previous.target, bounds: bounds, controls: [], image: image)
    }
    func mark(id: UUID, at point: CGPoint?, action: String, run: InteractionRun) {
        guard run.active, var current = snapshot, current.id == id else { return }
        let prior = current.point
        current.point = point.flatMap { current.bounds.contains($0) ? $0 : nil }
        current.action = action
        current.path = prior.flatMap { start in current.point.map { [start, $0] } }
        snapshot = current
    }
    func clear() { snapshot = nil; history.removeAll() }
}

struct ComputerPreviewView: View {
    @ObservedObject var preview: ComputerPreview
    let run: InteractionRun
    var context: ForegroundInteractions?
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @AppStorage private var style: ComputerCursorStyle

    init(preview: ComputerPreview, run: InteractionRun, context: ForegroundInteractions? = nil) {
        self.context = context
        self.preview = preview
        self.run = run
        _style = AppStorage(wrappedValue: .preview, ComputerCursorStyle.key(run.owner.space))
    }

    var body: some View {
        if let frame = preview.snapshot, run.active {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(frame.target, systemImage: "macwindow").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let context {
                        Button(L.string(run.isPaused ? "computer.resume" : "computer.pause")) {
                            if run.isPaused { context.resumeControl() } else { context.pauseControl() }
                        }.controlSize(.small)
                    }
                    Button(L.string("chat.stop"), role: .destructive) { run.revoke(.stopRequested) }
                        .controlSize(.small)
                }
                Text(L.string("computer.phase." + preview.phase)).font(.caption).foregroundStyle(.secondary)
                if style != .hidden {
                    Canvas { context, size in
                        let bounds = frame.bounds
                        let scale = min(size.width / bounds.width, size.height / bounds.height)
                        func position(_ p: CGPoint) -> CGPoint {
                            CGPoint(x: size.width / 2 + (p.x - bounds.midX) * scale,
                                    y: size.height / 2 + (p.y - bounds.midY) * scale)
                        }
                        func project(_ rect: CGRect) -> CGRect {
                            CGRect(origin: position(rect.origin), size: CGSize(width: rect.width * scale, height: rect.height * scale))
                        }
                        if let image = frame.image {
                            context.draw(Image(decorative: image, scale: 1), in: project(bounds))
                        } else {
                            for rect in frame.controls {
                                context.stroke(Path(roundedRect: project(rect), cornerRadius: 2),
                                               with: .color(.secondary.opacity(0.6)), lineWidth: 1)
                            }
                        }
                        if let point = frame.point {
                            let p = position(point)
                            let ring = Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10))
                            context.stroke(ring, with: .color(.white), lineWidth: 4)
                            context.stroke(ring, with: .color(.accentColor), lineWidth: 2)
                            if let path = frame.path, path.count > 1 {
                                var trail = Path()
                                trail.move(to: position(path[0]))
                                for next in path.dropFirst() { trail.addLine(to: position(next)) }
                                context.stroke(trail, with: .color(.accentColor.opacity(0.6)), lineWidth: 2)
                            }
                        }
                    }
                    .overlay {
                        GeometryReader { proxy in
                            if let point = frame.point {
                                let scale = min(proxy.size.width / frame.bounds.width, proxy.size.height / frame.bounds.height)
                                Image(systemName: "cursorarrow").foregroundStyle(Color.accentColor)
                                    .position(x: proxy.size.width / 2 + (point.x - frame.bounds.midX) * scale,
                                              y: proxy.size.height / 2 + (point.y - frame.bounds.midY) * scale)
                                    .animation(reducedMotion ? nil : .easeInOut(duration: 0.18), value: point)
                            }
                        }
                    }
                    .frame(height: 136)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .allowsHitTesting(false).accessibilityHidden(true)
                    Text(L.string(frame.image == nil ? "computer.outline" : "computer.snapshot"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !preview.history.isEmpty {
                    Text(preview.history.suffix(3).map { L.string("computer.phase." + $0) }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let action = frame.action { Text(L.string("computer.action." + action)).font(.callout) }
            }
            .padding(10)
            Divider()
        }
    }
}
