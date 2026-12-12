import AgRoomCore
import ApplicationServices
import AppKit
import Foundation

/// The tap and its unretained callback context share the main run loop. Nothing is recorded.
@MainActor
final class ComputerInterruption {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var run: InteractionRun?
    private var takeover = Takeover()
    private var cancellationID: UUID?
    private var activationObserver: NSObjectProtocol?
    private var pendingHitTest: Task<Void, Never>?
    nonisolated static let eventTag = Int64.random(in: 1...Int64.max)

    func start(_ run: InteractionRun, background: ComputerWindow? = nil) throws {
        guard tap == nil else { throw InteractionError.busy }
        try run.check()
        if let background {
            guard let app = NSRunningApplication(processIdentifier: background.pid), !app.isActive else {
                throw ComputerDiagnostic(.targetInUse, stage: .beforeAction)
            }
        }
        let types: [CGEventType] = [.keyDown,.flagsChanged,.leftMouseDown,.rightMouseDown,.otherMouseDown,
                                    .mouseMoved,.leftMouseDragged,.rightMouseDragged,.scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        let handler: CGEventTapCallBack = { _, type, event, ptr in
            if let ptr {
                let monitor = Unmanaged<ComputerInterruption>.fromOpaque(ptr).takeUnretainedValue()
                MainActor.assumeIsolated { monitor.receive(type, event) }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: handler, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            throw InteractionError.missingInputMonitoring
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            CFMachPortInvalidate(port); throw InteractionError.unavailable
        }
        self.run = run; tap = port; self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard CGEvent.tapIsEnabled(tap: port) else { stop(); throw InteractionError.missingInputMonitoring }
        if let background {
            takeover.background = background
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak run] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.processIdentifier == background.pid { run?.revoke(.inputDetected) }
            }
        }
        let id = UUID()
        cancellationID = id
        run.register(id) { [weak self] in Task { @MainActor in self?.stop() } }
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        guard let run else { return }
        // A session tap may see an unresolved PID. In that case check the actual
        // topmost window asynchronously, never query WindowServer in the tap.
        if let target = takeover.background, [.leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .scrollWheel].contains(type),
           event.getIntegerValueField(.eventSourceUserData) != Self.eventTag,
           event.getIntegerValueField(.eventTargetUnixProcessID) <= 0 {
            let point = event.location
            guard target.bounds.contains(point), pendingHitTest == nil else { return }
            pendingHitTest = Task { [weak self] in
                defer { self?.pendingHitTest = nil }
                guard !Task.isCancelled, self?.run === run else { return }
                let owner = try? ComputerAccessibility.visibleWindows().first {
                    $0.layer >= 0 && $0.rect.contains(point)
                }?.pid
                if owner == nil || owner == target.pid { run.revoke(.inputDetected) }
            }
            return
        }
        takeover.receive(type, event, run: run)
    }

    struct Takeover {
        private var dx = 0.0, dy = 0.0
        var background: ComputerWindow?

        mutating func receive(_ type: CGEventType, _ event: CGEvent, run: InteractionRun) {
            // Losing the monitor always cancels, regardless of the payload of the last event.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                run.revoke(.monitorLost)
                return
            }
            guard event.getIntegerValueField(.eventSourceUserData) != ComputerInterruption.eventTag else { return }
            if let background {
                // Do not read or store typed text. Only Escape, input to the owned
                // app, or a pointer action with an unresolved recipient can conflict.
                if type == .mouseMoved || type == .flagsChanged { return }
                let pid = event.getIntegerValueField(.eventTargetUnixProcessID)
                if type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 53 {
                    run.revoke(.stopRequested)
                } else if pid == Int64(background.pid) ||
                            (pid <= 0 && type != .keyDown && background.bounds.contains(event.location)) {
                    run.revoke(.inputDetected)
                }
                return
            }
            if type == .mouseMoved {
                // Back-and-forth jitter after approval is not a large pointer displacement.
                let x = Double(event.getIntegerValueField(.mouseEventDeltaX))
                let y = Double(event.getIntegerValueField(.mouseEventDeltaY))
                dx += x
                dy += y
                guard max(hypot(x, y), hypot(dx, dy)) >= InteractionLimits.movement else { return }
                run.revoke(.pointerMoved)
            } else {
                run.revoke(.inputDetected)
            }
        }
    }

    func stop() {
        pendingHitTest?.cancel()
        pendingHitTest = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        if let id = cancellationID { run?.unregister(id) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes); CFRunLoopSourceInvalidate(source) }
        source = nil; tap = nil; run = nil; cancellationID = nil; takeover = Takeover()
    }
}
