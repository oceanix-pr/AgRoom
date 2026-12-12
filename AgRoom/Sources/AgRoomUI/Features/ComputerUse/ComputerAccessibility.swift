import AgRoomCore
import AppKit
import ApplicationServices

/// No AX reference leaves the actor. Window handles are resolved afresh on every sample.
actor ComputerAccessibility: ComputerAdapter {
    struct Handles {
        let app: AXUIElement
        let window: AXUIElement
        let target: ComputerWindow
        let displays: [CGDirectDisplayID]
        let targetInFront: Bool
    }

    /// Traversal also visits hidden and layout-only objects. Only published controls
    /// get an ID, so an extra invisible AX child cannot invalidate the next sample.
    struct VisibleTree {
        var tree = InteractionTree()
        private var fieldDigests: [String] = []
        var fieldDigest: String { InteractionEvidence.hash(fieldDigests) }

        static func includes(role: String, title: String, identifier: String, actionable: Bool = false) -> Bool {
            !role.isEmpty && (role == "AXGroup" && actionable || !["AXGroup","AXLayoutArea","AXSplitter","AXUnknown"].contains(role))
                && (!title.isEmpty || !identifier.isEmpty || !["AXImage","AXStaticText"].contains(role))
        }

        mutating func append(role: String, title: String, identifier: String, rect: CGRect, depth: Int,
                             viewport: CGRect, enabled: Bool, focused: Bool,
                             fieldValue: String?, state: ComputerControlState? = nil, actionable: Bool = false) {
            let id = tree.nodes.count + 1
            if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role),
               let content = fieldValue {
                fieldDigests.append(InteractionEvidence.hash([String(id), state?.valueDigest ?? InteractionEvidence.textHash(content)]))
            }
            guard Self.includes(role: role, title: title, identifier: identifier, actionable: actionable) else { return }
            tree.append(.init(id: id, role: role, title: title, identifier: identifier, enabled: enabled,
                              bounds: rect, depth: depth, focused: focused, state: state), in: viewport)
        }
    }

    /// Read protection and geometry before requesting any value, including on the
    /// security-only walk after the public tree fills. AX errors occupy their own slots.
    struct Attributes {
        static let safety = ["AXRole", "AXSubrole", "AXHidden", "AXProtectedContent", "AXPosition", "AXSize",
                             "AXTitle", "AXIdentifier", "AXPlaceholderValue", "AXModal"]
        static let details = ["AXDescription", "AXHelp", "AXEnabled", "AXFocused", "AXValue",
                              "AXSelected", "AXExpanded", "AXSelectedTextRange", "AXMinValue", "AXMaxValue"]
        typealias Reader = (CFArray, inout CFArray?) -> AXError
        private var values: [String: CFTypeRef] = [:]
        subscript(_ name: String) -> CFTypeRef? { values[name] }
        func string(_ name: String) -> String { String(((values[name] as? String) ?? "").prefix(InteractionLimits.label)) }
        var role: String { string("AXRole") }
        var passive: Bool { role == "AXStaticText" || role == "AXImage" }
        var label: String {
            for name in ["AXTitle", "AXDescription", "AXHelp"] {
                let text = string(name)
                if !text.isEmpty { return text }
            }
            return role == "AXStaticText" ? string("AXValue") : ""
        }

        mutating func load(_ names: [String], using read: Reader) throws {
            var result: CFArray?
            let status = read(names as CFArray, &result)
            guard status == .success, let slots = result as? [AnyObject], slots.count == names.count else {
                throw ComputerAccessibility.axFailure(status == .success ? .failure : status,
                    operation: "AXCopyMultipleAttributeValues", stage: .accessibilityTree)
            }
            for (key, slot) in zip(names, slots) {
                if CFGetTypeID(slot) == CFNullGetTypeID() { continue }
                if CFGetTypeID(slot) == AXValueGetTypeID(), AXValueGetType(slot as! AXValue) == .axError {
                    var error = AXError.failure
                    guard AXValueGetValue(slot as! AXValue, .axError, &error),
                          error == .attributeUnsupported || error == .noValue else {
                        throw ComputerAccessibility.axFailure(error, operation: key, stage: .accessibilityTree)
                    }
                    continue
                }
                values[key] = slot
            }
        }
    }

    enum Visit {
        case skip, children, mask(CGRect), publish(CGRect, Attributes)
    }

    static func inspect(viewport: CGRect, publish: Bool, settings: Bool, read: Attributes.Reader) throws -> Visit {
        var attributes = Attributes()
        try attributes.load(Attributes.safety, using: read)
        if attributes["AXHidden"] as? Bool == true { return .skip }
        if settings, ["AXSheet", "AXDialog"].contains(attributes.role) || attributes["AXModal"] as? Bool == true {
            throw InteractionError.deniedTarget
        }
        let rect = bounds(position: attributes["AXPosition"], size: attributes["AXSize"])
        if secure({ attributes[$0] }) {
            guard let rect else { throw InteractionError.unsafeCapture }
            return .mask(rect)
        }
        // Layout nodes without reliable geometry may still contain visible secure fields.
        guard let rect else { return .children }
        guard rect.intersects(viewport) else { return .skip }
        guard publish else { return .children }
        try attributes.load(Attributes.details, using: read)
        return .publish(rect, attributes)
    }

    func observe(_ target: ComputerTarget) async throws -> ComputerObservation {
        try await sample(target, selecting: nil).observation
    }

    /// A screenshot needs the full security walk, but no public values, labels,
    /// control capabilities, field digests or serialized tree.
    func validateCapture(_ target: ComputerTarget, approved: ComputerObservation, stage: ComputerDiagnostic.Stage) async throws {
        let result = try await scan(target, publishControls: false, selecting: nil)
        try approved.validateWindow(result.handles.target, displays: result.handles.displays,
                                    masks: result.masks, complete: result.complete, stage: stage)
    }

    private struct Scan {
        var handles: Handles
        var visible = VisibleTree()
        var masks: [CGRect] = []
        var complete = true
        var selected: AXUIElement?

        mutating func markIncomplete() {
            complete = false
            visible.tree.truncate()
        }
    }

    // Resolve the AX handle during the same traversal that assigned its published ID.
    func sample(_ target: ComputerTarget, selecting id: Int?) async throws
        -> (observation: ComputerObservation, handles: Handles, selected: AXUIElement?) {
        let result = try await scan(target, publishControls: true, selecting: id)
        let current = result.handles
        let observation = try ComputerObservation(target: current.target, tree: result.visible.tree, masks: result.masks,
            displays: current.displays, fieldDigest: result.visible.fieldDigest, captureComplete: result.complete,
            targetInFront: current.targetInFront)
        return (observation, current, result.selected)
    }

    private func scan(_ target: ComputerTarget, publishControls: Bool, selecting id: Int?) async throws -> Scan {
        let resolved = try await resolve(target)
        var result = Scan(handles: resolved)
        let deadline = ContinuousClock.now + .seconds(3)
        var visited = 0
        func visit(_ element: AXUIElement, depth: Int) throws {
            try Task.checkCancellation()
            visited += 1
            if publishControls, depth > InteractionLimits.depth || visited > InteractionLimits.visited || result.visible.tree.full {
                result.visible.tree.truncate()
            }
            // Drain temporary AX values before recursing, including large AXValue strings.
            let descend = try autoreleasepool {
                try inspectElement(element, depth: depth, publish: publishControls && depth > 0,
                                   selecting: id, scan: &result)
            }
            guard descend else { return }
            guard ContinuousClock.now < deadline else { result.markIncomplete(); return }
            var count: CFIndex = 0
            let status = AXUIElementGetAttributeValueCount(element, "AXChildren" as CFString, &count)
            guard status == .success || status == .attributeUnsupported || status == .noValue else {
                throw Self.axFailure(status, operation: "AXChildren.count", stage: .accessibilityTree)
            }
            guard count > 0 else { return }
            let limit = min(count, InteractionLimits.securityVisited - visited)
            guard limit > 0, depth < InteractionLimits.securityDepth, ContinuousClock.now < deadline else {
                result.markIncomplete()
                return
            }
            if count > limit { result.markIncomplete() }
            var items: CFArray?
            let childStatus = AXUIElementCopyAttributeValues(element, "AXChildren" as CFString, 0, limit, &items)
            guard childStatus == .success, let children = items as? [AXUIElement] else {
                throw Self.axFailure(childStatus, operation: "AXChildren.values", stage: .accessibilityTree)
            }
            if children.count != limit { result.markIncomplete() }
            for child in children {
                guard visited < InteractionLimits.securityVisited, ContinuousClock.now < deadline else {
                    result.markIncomplete()
                    break
                }
                try visit(child, depth: depth + 1)
            }
        }
        try autoreleasepool { try visit(resolved.window, depth: 0) }
        if ContinuousClock.now >= deadline { result.markIncomplete() }
        guard AXIsProcessTrusted() else { throw InteractionError.missingAccessibility }
        let pinned = ComputerTarget(resolved.target, independentCapture: target.independentCapture)
        let current = try await resolve(pinned)
        guard current.target == resolved.target, current.displays == resolved.displays else {
            throw ComputerDiagnostic(.observationChanged, stage: .accessibilityTree)
        }
        result.handles = current
        return result
    }

    /// Returns whether the security walk must inspect this element's children.
    private func inspectElement(_ element: AXUIElement, depth: Int, publish: Bool, selecting id: Int?,
                                scan: inout Scan) throws -> Bool {
        let status = AXUIElementSetMessagingTimeout(element, InteractionLimits.axTimeout)
        guard status == .success else {
            throw Self.axFailure(status, operation: "AXMessagingTimeout", stage: .accessibilityTree)
        }
        let target = scan.handles.target
        let decision = try Self.inspect(viewport: target.bounds, publish: publish && !scan.visible.tree.truncated,
                                        settings: target.bundle == ComputerSettingsPlan.bundle) {
            AXUIElementCopyMultipleAttributeValues(element, $0, [], &$1)
        }
        switch decision {
        case .skip: return false
        case .mask(let rect):
            scan.masks.append(rect)
            return false
        case .children: return true
        case .publish(let rect, let attributes):
            let role = attributes.role, identifier = attributes.string("AXIdentifier")
            let passive = attributes.passive
            let actions = passive ? [] : actionNames(element)
            let actionable = role == "AXGroup" && interactiveGroup(element, actions: actions)
            var title = attributes.label
            if actionable && title.isEmpty { title = groupLabel(element) }
            guard VisibleTree.includes(role: role, title: title, identifier: identifier, actionable: actionable) else {
                return true
            }
            let countBefore = scan.visible.tree.nodes.count
            let state = passive ? ComputerControlState() : controlState(element, attributes: attributes, actions: actions)
            scan.visible.append(role: role, title: title, identifier: identifier, rect: rect, depth: depth,
                                viewport: target.bounds, enabled: attributes["AXEnabled"] as? Bool != false,
                                focused: attributes["AXFocused"] as? Bool == true,
                                fieldValue: attributes["AXValue"] as? String, state: state, actionable: actionable)
            if let id, countBefore < id, scan.visible.tree.nodes.count == id { scan.selected = element }
            return true
        }
    }

    func resolve(_ target: ComputerTarget) async throws -> Handles {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw InteractionError.missingAccessibility }
        guard ComputerFence.mayResolve(bundle: target.bundle, host: Bundle.main.bundleIdentifier) else { throw InteractionError.deniedTarget }
        let app = try await ComputerDiscovery.application(target)
        try Task.checkCancellation()
        let pid = app.pid, ax = AXUIElementCreateApplication(pid)
        let appTimeoutStatus = AXUIElementSetMessagingTimeout(ax, InteractionLimits.axTimeout)
        guard appTimeoutStatus == .success else {
            throw Self.axFailure(appTimeoutStatus, operation: "AXMessagingTimeout", stage: .windowLookup)
        }
        let rows = try Self.visibleWindows(onScreenOnly: !target.independentCapture)
        let window = try selectedWindow(ax, pid: pid, pinned: target.window, rows: rows)
        let minimized = bool(window, "AXMinimized")
        guard minimized != true else {
            throw ComputerDiagnostic(.windowMinimized, stage: .windowLookup)
        }
        if target.independentCapture && minimized == nil {
            throw ComputerDiagnostic(.captureTargetUnavailable, stage: .windowLookup)
        }
        let rect = try windowBounds(window)
        let windowTimeoutStatus = AXUIElementSetMessagingTimeout(window, InteractionLimits.axTimeout)
        guard windowTimeoutStatus == .success else {
            throw Self.axFailure(windowTimeoutStatus, operation: "AXMessagingTimeout", stage: .windowLookup)
        }
        let title = string(window, "AXTitle")
        guard ComputerFence.allows(bundle: target.bundle, title: title),
              !["AXSystemDialog", "AXDialog", "AXSheet"].contains(string(window, "AXSubrole")),
              !secure(window) else { throw InteractionError.deniedTarget }
        if target.bundle == ComputerSettingsPlan.bundle {
            guard string(window, "AXSubrole") == "AXStandardWindow", bool(window, "AXModal") != true,
                  (value(window, "AXSheets") as? [AXUIElement] ?? []).isEmpty else { throw InteractionError.deniedTarget }
        }
        let match = try Self.matchWindow(pid: pid, bounds: rect, pinned: target.window, rows: rows)
        let topology = try Self.topology()
        let identity = ComputerWindow(bundle: target.bundle, pid: pid, window: match.id,
            launch: app.launch, bounds: rect, title: title, topology: topology.digest)
        return Handles(app: ax, window: window, target: identity, displays: topology.ids.filter { CGDisplayBounds($0).intersects(rect) }, targetInFront: app.active)
    }

    static func topology() throws -> (ids: [CGDirectDisplayID], digest: String) {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0, count <= 64 else { throw InteractionError.unavailable }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success, count == ids.count else {
            throw ComputerDiagnostic(.displayTopologyChanged, stage: .displayLookup)
        }
        return (ids, InteractionEvidence.hash(ids.map {
            let mode = CGDisplayCopyDisplayMode($0)
            return "\($0) \(CGDisplayBounds($0)) \(mode?.pixelWidth ?? 0) \(mode?.pixelHeight ?? 0) \(CGDisplayRotation($0))"
        }))
    }

    struct WindowRow: Sendable { let pid: pid_t; let id: CGWindowID; let rect: CGRect; let layer: Int }
    static func windows() -> [WindowRow] {
        (try? visibleWindows()) ?? []
    }

    static func visibleWindows(onScreenOnly: Bool = true) throws -> [WindowRow] {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.excludeDesktopElements]
        guard let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            throw ComputerDiagnostic(.windowListUnavailable, stage: .windowMatch, error: .unavailable)
        }
        return rows.compactMap { row in
            guard let pid = row[kCGWindowOwnerPID as String] as? Int32, let id = row[kCGWindowNumber as String] as? UInt32,
                  let layer = row[kCGWindowLayer as String] as? Int,
                  let raw = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: raw) else { return nil }
            return WindowRow(pid: pid, id: id, rect: rect, layer: layer)
        }
    }

    static func matchWindow(pid: pid_t, bounds: CGRect, pinned: CGWindowID?, rows: [WindowRow]) throws -> WindowRow {
        let visible = rows.filter { $0.pid == pid && $0.layer == 0 }
        guard !visible.isEmpty else {
            throw ComputerDiagnostic(.windowNotVisible, stage: .windowMatch, candidates: 0)
        }
        let matches = visible.filter {
            abs(bounds.minX - $0.rect.minX) < 2 && abs(bounds.minY - $0.rect.minY) < 2
                && abs(bounds.width - $0.rect.width) < 2 && abs(bounds.height - $0.rect.height) < 2
        }
        guard !matches.isEmpty else {
            throw ComputerDiagnostic(.windowGeometryMismatch, stage: .windowMatch, candidates: visible.count)
        }
        guard matches.count == 1, let match = matches.first else {
            throw ComputerDiagnostic(.ambiguousWindow, stage: .windowMatch, candidates: matches.count)
        }
        guard pinned == nil || pinned == match.id else {
            throw ComputerDiagnostic(.pinnedWindowChanged, stage: .windowMatch)
        }
        return match
    }

    static func axFailure(_ status: AXError, operation: String, stage: ComputerDiagnostic.Stage) -> ComputerDiagnostic {
        ComputerDiagnostic(.accessibilityReadFailed, stage: stage,
                           error: status == .apiDisabled ? .missingAccessibility : .changedTarget,
                           axError: status.rawValue, operation: operation)
    }

    private func selectedWindow(_ app: AXUIElement, pid: pid_t, pinned: CGWindowID?, rows: [WindowRow]) throws -> AXUIElement {
        guard let pinned else { return try focusedWindow(app) }
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(app, "AXWindows" as CFString, &count) == .success,
              count > 0, count <= 64 else { throw InteractionError.deniedTarget }
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(app, "AXWindows" as CFString, 0, count, &result) == .success,
              let windows = result as? [AXUIElement] else { throw InteractionError.unavailable }
        let matching = windows.filter { window in
            guard let rect = bounds(window) else { return false }
            return (try? Self.matchWindow(pid: pid, bounds: rect, pinned: pinned, rows: rows)) != nil
        }
        guard matching.count == 1, let window = matching.first else {
            throw ComputerDiagnostic(.ambiguousWindow, stage: .windowLookup, candidates: matching.count)
        }
        return window
    }

    private func focusedWindow(_ app: AXUIElement) throws -> AXUIElement {
        var failures: [(String, AXError)] = []
        for key in ["AXFocusedWindow", "AXMainWindow"] {
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, key as CFString, &result)
            if status == .success, let result, CFGetTypeID(result) == AXUIElementGetTypeID() {
                return (result as! AXUIElement)
            }
            failures.append((key, status))
        }
        if let failure = failures.first(where: { ![.success, .noValue, .attributeUnsupported].contains($0.1) }) {
            throw Self.axFailure(failure.1, operation: failure.0, stage: .windowLookup)
        }
        throw ComputerDiagnostic(.windowUnavailable, stage: .windowLookup,
                                 axError: failures.last?.1.rawValue, operation: failures.last?.0)
    }

    private func windowBounds(_ window: AXUIElement) throws -> CGRect {
        var point = CGPoint.zero, size = CGSize.zero
        for key in ["AXPosition", "AXSize"] {
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(window, key as CFString, &result)
            guard status == .success else { throw Self.axFailure(status, operation: key, stage: .windowBounds) }
            guard let result, CFGetTypeID(result) == AXValueGetTypeID() else {
                throw ComputerDiagnostic(.windowBoundsUnavailable, stage: .windowBounds, operation: key)
            }
            let valid = key == "AXPosition"
                ? AXValueGetValue(result as! AXValue, .cgPoint, &point)
                : AXValueGetValue(result as! AXValue, .cgSize, &size)
            guard valid else { throw ComputerDiagnostic(.windowBoundsUnavailable, stage: .windowBounds, operation: key) }
        }
        let rect = CGRect(origin: point, size: size)
        guard rect.isUsable else {
            throw ComputerDiagnostic(.windowBoundsUnavailable, stage: .windowBounds)
        }
        return rect
    }

    func value(_ item: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(item, key as CFString, &result) == .success ? result : nil
    }
    func element(_ item: AXUIElement, _ key: String) -> AXUIElement? {
        guard let result = value(item, key), CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
        return (result as! AXUIElement)
    }
    func string(_ item: AXUIElement, _ key: String) -> String {
        String(((value(item, key) as? String) ?? "").prefix(InteractionLimits.label))
    }
    func bool(_ item: AXUIElement, _ key: String) -> Bool? { value(item, key) as? Bool }
    func label(_ item: AXUIElement) -> String {
        let title = string(item, "AXTitle")
        if !title.isEmpty { return title }
        let description = string(item, "AXDescription")
        if !description.isEmpty { return description }
        let help = string(item, "AXHelp")
        if !help.isEmpty { return help }
        let role = string(item, "AXRole")
        if role == "AXStaticText" { return string(item, "AXValue") }
        if role == "AXGroup", interactiveGroup(item, actions: actionNames(item)) {
            return groupLabel(item)
        }
        return ""
    }

    private func groupLabel(_ item: AXUIElement) -> String {
        var children: CFArray?
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(item, "AXChildren" as CFString, &count) == .success, count > 0,
              AXUIElementCopyAttributeValues(item, "AXChildren" as CFString, 0, min(count, 20), &children) == .success,
              let children = children as? [AXUIElement] else { return "" }
        let labels = children.compactMap { child -> String? in
            var attributes = Attributes()
            let read: Attributes.Reader = { AXUIElementCopyMultipleAttributeValues(child, $0, [], &$1) }
            guard (try? attributes.load(Attributes.safety, using: read)) != nil,
                  attributes.role == "AXStaticText", attributes["AXHidden"] as? Bool != true,
                  !Self.secure({ attributes[$0] }) else { return nil }
            let title = attributes.string("AXTitle")
            if !title.isEmpty { return title }
            try? attributes.load(["AXValue"], using: read)
            return attributes.string("AXValue")
        }
        return String(labels.joined(separator: " ").prefix(InteractionLimits.label))
    }

    private func interactiveGroup(_ item: AXUIElement, actions: [String]) -> Bool {
        actions.contains("AXPress") || writable(item, "AXFocused")
    }

    func actionNames(_ item: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(item, &names) == .success ? (names as? [String] ?? []) : []
    }

    func secure(_ item: AXUIElement) -> Bool {
        Self.secure { value(item, $0) }
    }

    static func secure(_ attribute: (String) -> CFTypeRef?) -> Bool {
        func text(_ key: String) -> String { String(((attribute(key) as? String) ?? "").prefix(InteractionLimits.label)) }
        if text("AXSubrole") == "AXSecureTextField" || attribute("AXProtectedContent") as? Bool == true { return true }
        guard ["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(text("AXRole")) else { return false }
        let hint = (text("AXIdentifier") + " " + text("AXTitle") + " " + text("AXPlaceholderValue")).lowercased()
        return ["password", "passcode", "otp", "token", "secret", "credit card", "cvv", "密码", "密碼", "验证码"].contains(where: hint.contains)
    }

    func bounds(_ item: AXUIElement) -> CGRect? {
        Self.bounds(position: value(item, "AXPosition"), size: value(item, "AXSize"))
    }

    private static func bounds(position: CFTypeRef?, size: CFTypeRef?) -> CGRect? {
        guard let pos = position, let size,
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        let result = CGRect(origin: p, size: s)
        return result.isUsable ? result : nil
    }
}
