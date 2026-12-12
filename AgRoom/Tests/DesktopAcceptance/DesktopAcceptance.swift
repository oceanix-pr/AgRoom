import AgRoomCore
import AppKit
import SwiftUI
import ApplicationServices
import Darwin
@testable import AgRoomUI

/// Xcode-only acceptance host with its own TCC identity. No network or access to chat data.
@main
@MainActor
enum DesktopAcceptance {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = Driver()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class Driver: NSObject, NSApplicationDelegate {
    private let fixtureID = "org.oceanix.DesktopFixture"
    private let stepCount = 64
    private var ownedWindow: NSWindow?
    private let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("desktop-qa-" + UUID().uuidString)
    private var rows = [[String: Any]]()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let mode = args.first, let output = args.dropFirst().first else { exit(64) }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try record(["event": "start", "mode": mode, "screens": NSScreen.screens.count,
                            "accessibility": AXIsProcessTrusted(), "recording": CGPreflightScreenCaptureAccess(),
                            "monitoring": CGPreflightListenEventAccess()], to: output)
                switch mode {
                case "preflight": break
                case "window-check": try await windowCheck(output)
                case "preview-check": try await previewCheck(output)
                case "local-memory": try await memory(output)
                case "native": try await native(output)
                case "background": try await background(output)
                case "interrupt", "revoke": try await interruption(mode, output)
                default: throw Failure("unknown mode")
                }
                try record(["event": "complete"], to: output)
                cleanup()
                exit(0)
            } catch {
                try? record(["event": "failed", "reason": String(describing: error)], to: output)
                cleanup()
                exit(1)
            }
        }
    }

    private func cleanup() {
        run.revoke()
        ownedWindow?.orderOut(nil)
        ownedWindow?.close()
        ownedWindow = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func record(_ row: [String: Any], to path: String) throws {
        rows.append(row)
        try JSONSerialization.data(withJSONObject: rows).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func footprint() throws -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw Failure("task_info \(status)") }
        return info.phys_footprint
    }

    /// Exercise the real window backing store, image sanitizer, encoder, LRU and disk cleanup
    /// even on a machine on which the user has only granted access to the app's own window.
    private func memory(_ output: String) async throws {
        let size = CGSize(width: 900, height: 550)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 48, y: 80), size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Desktop acceptance • memory"
        let canvas = Canvas(frame: CGRect(origin: .zero, size: size))
        window.contentView = canvas
        window.orderFrontRegardless()
        ownedWindow = window
        let storage = InteractionImages(run: run, files: .init(root: directory))
        try await Task.sleep(for: .seconds(2))
        for index in 1...stepCount {
            try run.consume()
            let captured = try autoreleasepool { () -> InteractionCapture in
                canvas.step = index
                canvas.needsDisplay = true
                window.displayIfNeeded()
                guard let rep = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) else { throw Failure("window bitmap") }
                canvas.cacheDisplay(in: canvas.bounds, to: rep)
                guard let image = rep.cgImage else { throw Failure("window image") }
                return .init(image: image, bounds: canvas.bounds,
                             masks: [CGRect(x: 32, y: 20, width: 80, height: 24)], sourceScale: window.backingScaleFactor)
            }
            let frame = try await storage.process(captured, tool: "computer_screenshot", target: "fixture", observation: UUID())
            guard frame.data != nil, frame.receipt.bytes <= InteractionLimits.imageBytes else { throw Failure("frame budget") }
            let usage = await storage.usage
            try record(["event": "step", "step": index, "footprint": try footprint(), "cacheEntries": usage.entries,
                        "cacheBytes": usage.bytes, "encodedBytes": frame.receipt.bytes], to: output)
            try await Task.sleep(for: .milliseconds(180))
        }
        await storage.clear()
        let usage = await storage.usage
        guard usage.entries == 0, usage.bytes == 0 else { throw Failure("cache release") }
        try record(["event": "released", "footprint": try footprint(), "cacheEntries": usage.entries], to: output)
        // Give the Leaks instrument multiple post-cleanup sampling intervals.
        try await Task.sleep(for: .seconds(25))
    }

    /// Compare live WindowServer rectangles with AppKit and the actual backing bitmap.
    /// Only the acceptance process's own window is inspected or pressed here.
    private func previewCheck(_ output: String) async throws {
        let preview = ComputerPreview()
        let area = CGRect(x: -500, y: -100, width: 800, height: 500)
        preview.observe(id: UUID(), target: "Desktop fixture", bounds: area,
            controls: [CGRect(x: -440, y: 0, width: 600, height: 36), CGRect(x: -440, y: 80, width: 180, height: 32)], run: run)
        let id = preview.snapshot!.id
        preview.mark(id: id, at: CGPoint(x: -350, y: 95), action: "setValue", run: run)
        preview.setPhase("verified")
        let host = NSHostingView(rootView: ComputerPreviewView(preview: preview, run: run).frame(width: 430, height: 320)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: CGRect(x: 20, y: 20, width: 430, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        ownedWindow = window
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("preview bitmap") }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw Failure("preview encoding") }
        let image = URL(fileURLWithPath: output).deletingPathExtension().appendingPathExtension("png")
        try data.write(to: image, options: .atomic)
        try record(["event": "preview-rendered", "width": rep.pixelsWide, "height": rep.pixelsHigh], to: output)
        preview.clear()
        guard preview.snapshot == nil, preview.history.isEmpty else { throw Failure("preview release") }
    }

    private func windowCheck(_ output: String) async throws {
        guard let primary = NSScreen.screens.first else { throw Failure("missing screen") }
        let topology = try ComputerAccessibility.topology()
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  topology.ids.contains(id) else { throw Failure("screen identity") }
            let area = screen.visibleFrame
            let rect = CGRect(x: floor(area.midX) - 207, y: floor(area.midY) - 43, width: 414, height: 86)
            let panel = ComputerControl.makePanel(rect)
            let lease = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
            let view = NSHostingView(rootView: ComputerStatus(target: fixtureID, action: "click", run: lease, follows: true,
                                                               toggle: { _ in }, stop: { [weak panel] in panel?.orderOut(nil) }))
            view.sizingOptions = []
            panel.contentView = view
            panel.orderFrontRegardless()
            defer { panel.orderOut(nil); panel.contentView = nil; panel.close() }
            try await Task.sleep(for: .milliseconds(350))
            view.layoutSubtreeIfNeeded()
            guard let row = ComputerAccessibility.windows().first(where: {
                $0.pid == getpid() && $0.id == CGWindowID(panel.windowNumber)
            }), let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("missing backing window") }
            view.cacheDisplay(in: view.bounds, to: rep)
            let expected = InteractionFrame.appKitRect(row.rect, primaryHeight: primary.frame.height)
            guard expected.equalTo(panel.frame), screen == panel.screen else { throw Failure("WindowServer coordinates") }
            let frame = try InteractionFrame(bounds: row.rect, width: rep.pixelsWide, height: rep.pixelsHigh)
            guard frame.scaleX == screen.backingScaleFactor, frame.scaleY == screen.backingScaleFactor else {
                throw Failure("window scale")
            }
            var error = 0.0
            for x in [8.0, rect.width / 2, rect.width - 8] {
                for y in [8.0, rect.height / 2, rect.height - 8] {
                    let pixel = panel.convertToBacking(CGRect(x: x, y: rect.height - y, width: 1, height: 1)).origin
                    let point = try frame.point(x: pixel.x, y: pixel.y)
                    let absolute = panel.convertPoint(toScreen: CGPoint(x: x, y: y))
                    error = max(error, hypot(absolute.x - point.x, primary.frame.height - absolute.y - point.y))
                }
            }
            guard error < 0.5 else { throw Failure("screen coordinate mismatch") }
            try record(["event": "coordinates", "display": id, "screenWidth": screen.frame.width,
                        "screenHeight": screen.frame.height, "backingScale": frame.scaleX, "samples": 9,
                        "maxPointError": error, "pixelWidth": rep.pixelsWide, "pixelHeight": rep.pixelsHigh], to: output)
            let start = ContinuousClock.now
            let pressed = pressStop(view)
            let deadline = start + .seconds(2)
            while (lease.active || panel.isVisible), pressed, .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard pressed, !lease.active, !panel.isVisible else {
                throw Failure("stop delivered=\(pressed) active=\(lease.active) visible=\(panel.isVisible)")
            }
            try record(["event": "panel-stop", "elapsed": String(describing: ContinuousClock.now - start),
                        "active": lease.active], to: output)
        }
        guard let key = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true) else { throw Failure("Escape event") }
        var listener = ComputerInterruption.Takeover()
        key.setIntegerValueField(.eventSourceUserData, value: ComputerInterruption.eventTag)
        listener.receive(.keyDown, key, run: run)
        try run.check()
        guard let unmarked = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true),
              unmarked.getIntegerValueField(.eventSourceUserData) != ComputerInterruption.eventTag else {
            throw Failure("unexpected event-source tag")
        }
        listener.receive(.keyDown, unmarked, run: run)
        guard !run.active else { throw Failure("unmarked Escape") }
        try record(["event": "local-escape-handler", "active": run.active], to: output)
        if !AXIsProcessTrusted() {
            do {
                _ = try await ComputerAccessibility().observe(.init(bundle: fixtureID, window: nil))
                throw Failure("unauthorized observation")
            } catch InteractionError.missingAccessibility {
                try record(["event": "denied-preflight", "reason": "missingAccessibility"], to: output)
            }
        }
    }

    private func pressStop(_ view: NSView) -> Bool {
        var seen = Set<ObjectIdentifier>()
        func visit(_ object: AnyObject) -> Bool {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return false }
            if let button = object as? NSButton, button.accessibilityIdentifier() == "computer.stop",
               !button.bounds.isEmpty, button.acceptsFirstMouse(for: nil), button.isEnabled {
                button.performClick(nil)
                return true
            }
            if let button = object as? any NSAccessibilityButton,
               button.accessibilityLabel() == L.string("chat.stop"),
               !button.accessibilityFrame().isEmpty, button.accessibilityPerformPress() { return true }
            if let node = object as? any NSAccessibilityProtocol {
                let isStop = node.accessibilityIdentifier() == "computer.stop" ||
                    (node.accessibilityRole() == .button && node.accessibilityLabel() == L.string("chat.stop"))
                if isStop, node.isAccessibilityEnabled(),
                   !node.accessibilityFrame().isEmpty, node.accessibilityPerformPress() { return true }
                for child in node.accessibilityChildren() ?? [] where visit(child as AnyObject) { return true }
            }
            if let child = object as? NSView {
                for nested in child.subviews where visit(nested) { return true }
            }
            return false
        }
        return visit(view)
    }

    /// Only the separate, inert fixture may receive this test. No system mouse,
    /// keyboard or pasteboard data is saved. Run with the fixture behind another app.
    private func background(_ output: String) async throws {
        try ComputerPermissions.current().require(.act)
        let adapter = ComputerAccessibility()
        let target = ComputerTarget(bundle: fixtureID, window: nil)
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let point = NSEvent.mouseLocation
        let pasteboardVersion = NSPasteboard.general.changeCount
        for name in ["count", "background-field"] {
            let before = try await adapter.observe(target)
            guard let front, front != before.target.pid, let item = before.tree.nodes.first(where: { $0.identifier == name })
            else { throw Failure("fixture must be in background and expose the control") }
            let action = name == "count" ? #"{"kind":"click","element_id":\#(item.id)}"#
                : #"{"kind":"setValue","element_id":\#(item.id),"text":"background test"}"#
            let plan = try ComputerPlan.parse(#"{"observation_id":"\#(before.observation_id)","actions":[\#(action)]}"#,
                                              for: .act, observation: before)
            let control = try ComputerControl.start(run: run, plan: plan, approved: before)
            let result = await perform(plan, before, adapter, control: control)
            let after = try await adapter.observe(target)
            guard try [.dispatched, .verified].contains(result.get().status), before.fingerprint != after.fingerprint,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == front,
                  point == NSEvent.mouseLocation, pasteboardVersion == NSPasteboard.general.changeCount,
                  name != "count" || after.tree.nodes.contains(where: { $0.title == "Count 1" }) else {
                throw Failure("unexpected foreground, pointer, clipboard or control state")
            }
            try record(["event": "background-action", "control": name, "focusPreserved": true], to: output)
        }
    }

    private func native(_ output: String) async throws {
        try ComputerPermissions.current().require(.screenshot)
        try ComputerPermissions.current().require(.act)
        let ax = ComputerAccessibility()
        let camera = ComputerCapture()
        let storage = InteractionImages(run: run, files: .init(root: directory))
        let target = ComputerTarget(bundle: fixtureID, window: nil)
        for index in 1...stepCount {
            let before = try await InteractionDeadline.run(InteractionLimits.step, lease: run) { try await ax.observe(target) }
            guard let button = before.tree.nodes.first(where: { $0.identifier == "count" && $0.role == "AXButton" }),
                  let screen = before.displays.first, let display = NSScreen.screens.first(where: {
                      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screen
                  }) else { throw Failure("fixture button or display") }
            let source = before.observation_id.uuidString
            let point = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
            let shot = try ComputerPlan.parse(#"{"observation_id":"\#(source)","display_id":\#(screen)}"#,
                                              for: .screenshot, observation: before)
            let pic = try await InteractionDeadline.run(InteractionLimits.step, lease: run) {
                try await camera.frame(before, plan: shot)
            }
            let saved = try await storage.process(pic, tool: "computer_screenshot", target: "fixture", observation: before.observation_id)
            let pixels = try saved.receipt.frame.pixels(for: button.bounds)
            let mapped = try saved.receipt.frame.point(x: pixels.midX, y: pixels.midY)
            guard hypot(mapped.x - point.x, mapped.y - point.y) <= 2, pic.sourceScale == display.backingScaleFactor else {
                throw Failure("click pixel mapping")
            }
            let plan = try ComputerPlan.parse(#"{"observation_id":"\#(source)","actions":[{"kind":"click","mode":"foreground","element_id":\#(button.id)}]}"#,
                                              for: .act, observation: before)
            let control = try ComputerControl.start(run: run, plan: plan, approved: before)
            let receipt = await perform(plan, before, ax, control: control)
            let after = try await ax.observe(target)
            guard try receipt.get().completed == 1, after.tree.nodes.contains(where: { $0.title == "Count \(index)" }) else {
                throw Failure("fixture did not receive click \(index)")
            }
            let usage = await storage.usage
            try record(["event": "native-step", "step": index, "screen": screen, "scale": pic.sourceScale,
                        "x": point.x, "y": point.y, "cacheEntries": usage.entries, "footprint": try footprint()], to: output)
        }
        await storage.clear()
        try await Task.sleep(for: .seconds(25))
    }

    private func perform(_ plan: ComputerPlan, _ before: ComputerObservation, _ adapter: ComputerAccessibility,
                         control: ComputerControl) async -> Result<ComputerExecution.Receipt, Error> {
        defer { control.stop() }
        do { return .success(try await ComputerExecution.execute(plan, approved: before, run: run, adapter: adapter)) }
        catch { return .failure(error) }
    }

    private func interruption(_ mode: String, _ output: String) async throws {
        let initial = ComputerPermissions.current()
        try initial.require(.act)
        let monitor = ComputerInterruption()
        try monitor.start(run)
        defer { monitor.stop() }
        try record(["event": "armed", "accessibility": initial.accessibility, "monitoring": initial.monitoring], to: output)
        let end = ContinuousClock.now + .seconds(120)
        if mode == "interrupt" {
            while run.active, .now < end { try await Task.sleep(for: .milliseconds(20)) }
            guard !run.active else { throw Failure("no input interruption") }
        } else {
            // Recheck with the production adapter without dispatching input during revocation.
            let adapter = ComputerAccessibility()
            let target = ComputerTarget(bundle: fixtureID, window: nil)
            _ = try await adapter.observe(target)
            try record(["event": "authorized-observation"], to: output)
            while .now < end {
                do { _ = try await adapter.observe(target) }
                catch InteractionError.missingAccessibility {
                    try record(["event": "denied-after-revocation", "accessibility": AXIsProcessTrusted()], to: output)
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw Failure("accessibility remained granted")
        }
        try record(["event": "interrupted", "active": run.active], to: output)
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}

@MainActor
private final class Canvas: NSView {
    var step = 0
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.systemBlue.setFill()
        CGRect(x: 100 + (step * 13) % 600, y: 80, width: 78, height: 180).fill()
    }
}
