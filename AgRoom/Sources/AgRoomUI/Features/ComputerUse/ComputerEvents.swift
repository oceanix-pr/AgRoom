import AgRoomCore
import AppKit
import ApplicationServices

/// Background uses AX only. Foreground input is PID-directed, with no global fallback.
extension ComputerAccessibility {
    func performValidated(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) async throws {
        try await ComputerCoordination.perform(pid: approved.target.pid, foreground: action.executionMode == .foreground,
                                              owner: run.generation) { [self] in
        if action.executionMode == .foreground {
            let live = try await observe(.init(approved.target))
            try approved.validateForegroundAction(action, against: live)
        }
        try await perform(action, approved: approved, run: run)
        }
    }
    func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) async throws {
        try action.validateRoute()
        if action.executionMode == .background {
            try await performBackground(action, approved: approved, run: run)
            return
        }
        let window = approved.target, pid = window.pid
        let target = ComputerTarget(window)
        func live() async throws -> Handles {
            try run.check()
            guard AXIsProcessTrusted() else { throw InteractionError.missingAccessibility }
            guard CGPreflightListenEventAccess() else { throw InteractionError.missingInputMonitoring }
            let handles = try await resolve(target)
            guard handles.target.topology == window.topology else {
                throw ComputerDiagnostic(.displayTopologyChanged, stage: .beforeAction)
            }
            guard handles.target.pid == window.pid, handles.target.launch == window.launch else {
                throw ComputerDiagnostic(.applicationIdentityChanged, stage: .beforeAction)
            }
            guard handles.target == window else { throw ComputerDiagnostic(.observationChanged, stage: .beforeAction) }
            return handles
        }
        let handles = try await live()
        var app = try await ComputerDiscovery.application(target)
        func hitSignature(_ item: AXUIElement, in ownerWindow: AXUIElement) throws -> String {
            guard !secure(item), let owner = element(item, "AXWindow"), CFEqual(owner, ownerWindow),
                  let rect = bounds(item) else { throw ComputerDiagnostic(.elementChanged, stage: .hitTest) }
            return InteractionEvidence.hash([string(item, "AXRole"), string(item, "AXIdentifier"), label(item),
                                             try InteractionEvidence.json(rect)])
        }
        var initialHits: [CGPointKey: String] = [:]
        for point in [action.coordinates, action.destination].compactMap({ $0 }) {
            var hit: AXUIElement?
            let status = AXUIElementCopyElementAtPosition(handles.app, Float(point.x), Float(point.y), &hit)
            guard status == .success, let hit else {
                throw Self.axFailure(status, operation: "AXElementAtPosition", stage: .hitTest)
            }
            initialHits[CGPointKey(point)] = try hitSignature(hit, in: handles.window)
        }
        let hits = initialHits
        if !app.active || action.kind == .activate {
            // An approval can have brought AgRoom to the front. Only return to this
            // explicitly reviewed target. Never steal focus back from a third app.
            guard action.kind == .activate || app.frontmostPID == getpid() else {
                throw ComputerDiagnostic(.focusChanged, stage: .beforeAction)
            }
            try run.check()
            guard try await ComputerDiscovery.activate(target, run: run, explicit: action.kind == .activate) else { throw ComputerDiagnostic(.activationFailed, stage: .beforeAction) }
            while true {
                try run.check()
                app = try await ComputerDiscovery.application(target)
                if app.active { break }
                try await Task.sleep(for: InteractionLimits.probe)
            }
            _ = try await live()
        }
        if action.kind == .activate {
            let handles = try await live()
            try run.check()
            ComputerExecution.markDispatched()
            let status = AXUIElementPerformAction(handles.window, "AXRaise" as CFString)
            guard status == .success else { throw Self.axFailure(status, operation: "AXRaise", stage: .focus) }
            guard try await live().target == window, try await ComputerDiscovery.application(target).active else { throw ComputerDiagnostic(.activationFailed, stage: .focus) }
            return
        }
        func verify(_ p: CGPoint? = nil, text: Bool = false) async throws {
            let current = try await live()
            guard current.targetInFront, let focused = element(current.app, "AXFocusedWindow"),
                  CFEqual(current.window, focused) else { throw ComputerDiagnostic(.focusChanged, stage: .focus) }
            if let focus = element(current.app, "AXFocusedUIElement") {
                guard !secure(focus) else { throw InteractionError.deniedTarget }
                if text { try match(focus, approved.element(action.element_id)) }
            } else if text || action.kind == .shortcut { throw InteractionError.deniedTarget }
            if let p {
                guard window.bounds.contains(p), !approved.masks.contains(where: { $0.contains(p) }),
                      let first = try Self.visibleWindows().first(where: { $0.layer >= 0 && $0.rect.contains(p) }),
                      first.id == window.window else { throw ComputerDiagnostic(.windowOccluded, stage: .hitTest) }
                var hit: AXUIElement?
                let system = AXUIElementCreateSystemWide()
                let hitStatus = AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit)
                guard hitStatus == .success else { throw Self.axFailure(hitStatus, operation: "AXElementAtPosition", stage: .hitTest) }
                guard let hit,
                      !secure(hit), let owner = element(hit, "AXWindow"), CFEqual(owner, current.window) else {
                    throw ComputerDiagnostic(.elementChanged, stage: .hitTest)
                }
                if let expected = hits[CGPointKey(p)], try hitSignature(hit, in: current.window) != expected {
                    throw ComputerDiagnostic(.elementChanged, stage: .hitTest)
                }
                if let id = action.element_id, action.kind != .drag || p == (try? action.point(in: approved)) {
                    let node = try approved.element(id)
                    var candidate: AXUIElement? = hit
                    for _ in 0..<InteractionLimits.depth {
                        guard let item = candidate else { break }
                        if (try? match(item, node)) != nil { try run.check(); return }
                        candidate = element(item, "AXParent")
                    }
                    throw ComputerDiagnostic(.elementChanged, stage: .hitTest)
                }
            }
            try run.check()
        }

        func send(_ event: CGEvent) {
            event.setIntegerValueField(.eventSourceUserData, value: ComputerInterruption.eventTag)
            ComputerExecution.markDispatched()
            event.postToPid(pid)
        }
        func keyPair(_ key: CGKeyCode, flags: CGEventFlags, text: [UniChar]? = nil) async throws {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { throw InteractionError.unavailable }
            for event in [down, up] {
                event.flags = flags
                if let text { event.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text) }
            }
            try await verify(text: text != nil)
            send(down); send(up)
        }
        switch action.kind {
        case .setValue, .setChecked, .setSelected, .setExpanded, .setNumber, .replaceSelection, .increment, .decrement, .showMenu: throw InteractionError.invalidPlan
        case .activate: break
        case .shortcut:
            guard let key = action.key.flatMap({ Self.keys[$0] }) else { throw InteractionError.invalidPlan }
            let flags = (action.modifiers ?? []).reduce(CGEventFlags()) { $0.union(Self.flags[$1] ?? []) }
            try await keyPair(key, flags: flags)
        case .text:
            var chunk: [UniChar] = []
            for scalar in (action.text ?? "").unicodeScalars {
                if chunk.count + scalar.utf16.count > InteractionLimits.textChunk {
                    try await keyPair(0, flags: [], text: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
                chunk.append(contentsOf: scalar.utf16)
            }
            if !chunk.isEmpty { try await keyPair(0, flags: [], text: chunk) }
        case .scroll:
            let p = try action.point(in: approved)
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                wheelCount: action.delta_x == nil ? 1 : 2, wheel1: action.delta ?? 0,
                wheel2: action.delta_x ?? 0, wheel3: 0) else { throw InteractionError.invalidPlan }
            event.flags = []
            event.location = p
            try await verify(p)
            send(event)
        case .click, .rightClick, .doubleClick, .drag, .focus:
            let p = try action.point(in: approved), right = action.kind == .rightClick
            let button: CGMouseButton = right ? .right : .left
            for click in 1...(action.kind == .doubleClick ? 2 : 1) {
                guard let down = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseDown : .leftMouseDown,
                    mouseCursorPosition: p, mouseButton: button),
                      let up = CGEvent(mouseEventSource: nil, mouseType: right ? .rightMouseUp : .leftMouseUp,
                    mouseCursorPosition: p, mouseButton: button) else { throw InteractionError.unavailable }
                down.flags = []; up.flags = []
                down.setIntegerValueField(.mouseEventClickState, value: Int64(click))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(click))
                try await verify(p)
                send(down)
                defer { send(up) } // Pair even on cancellation, at the last validated location.
                if let end = action.destination {
                    for i in 1...InteractionLimits.dragSteps {
                        try await Task.sleep(for: InteractionLimits.dragInterval)
                        let f = Double(i) / Double(InteractionLimits.dragSteps)
                        let next = CGPoint(x: p.x + (end.x-p.x)*f, y: p.y + (end.y-p.y)*f)
                        guard let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                            mouseCursorPosition: next, mouseButton: .left) else { throw InteractionError.unavailable }
                        event.flags = []
                        try await verify(next)
                        up.location = next
                        send(event)
                    }
                }
            }
        }
    }

    private func performBackground(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) async throws {
        let window = approved.target
        let node = try approved.element(action.element_id)
        let target = ComputerTarget(window)
        try run.checkDesktop()
        try ComputerPermissions.current().require(.act)
        let sample = try await sample(target, selecting: node.id)
        try approved.validateBackgroundAction(action, against: sample.observation)
        guard let item = sample.selected else {
            throw ComputerDiagnostic(.elementChanged, stage: .beforeAction)
        }
        let current = try await resolve(target)
        guard current.target == window, CFEqual(current.window, sample.handles.window) else {
            throw ComputerDiagnostic(.observationChanged, stage: .beforeAction)
        }
        let currentApp = try await ComputerDiscovery.application(target)
        guard !currentApp.active, currentApp.frontmostPID != window.pid else {
            throw ComputerDiagnostic(.targetInUse, stage: .beforeAction)
        }
        // Check ownership and modal state after the last suspension, just before AX dispatch.
        try ComputerPermissions.current().require(.act)
        guard let owner = element(item, "AXWindow"), CFEqual(owner, current.window),
              bool(current.window, "AXModal") != true,
              (value(current.window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else {
            throw ComputerDiagnostic(.elementChanged, stage: .beforeAction)
        }
        try match(item, node)
        try run.checkDesktop()
        try applySemantic(action, item: item, node: node, run: run)
        // Allow paused here: if the completed semantic action itself caused the target app to
        // activate, ComputerTargetWatch will pause subsequent background actions rather than
        // marking this already-dispatched action as uncertain.
        try run.checkDesktop(allowPaused: true)
        if action.kind == .setValue, let text = action.text, value(item, "AXValue") as? String != text {
            throw ComputerDiagnostic(.elementChanged, stage: .afterAction)
        }
    }

    private func match(_ item: AXUIElement, _ node: InteractionNode) throws {
        guard !secure(item), bool(item, "AXEnabled") != false, bounds(item) == node.bounds,
              string(item, "AXRole") == node.role, string(item, "AXIdentifier") == node.identifier,
              label(item) == node.title else { throw ComputerDiagnostic(.elementChanged, stage: .beforeAction) }
    }
    private struct CGPointKey: Hashable {
        let x: Double; let y: Double
        init(_ point: CGPoint) { x = point.x; y = point.y }
    }
    private static let keys = ComputerAction.keyCodes
    private static let flags: [String: CGEventFlags] = [
        "command":.maskCommand, "shift":.maskShift, "option":.maskAlternate, "control":.maskControl
    ]
}
