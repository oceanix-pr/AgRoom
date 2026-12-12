import AgRoomCore
import Foundation

/// A single immutable observation per run. Only the dispatcher can consume its approval.
final class ComputerSession: @unchecked Sendable {
    let adapter: any ComputerAdapter
    let camera: any ComputerCaptureAdapter
    private let lock = NSLock()
    private var invalidated = false
    private var current: ComputerObservation?
    private var revision: UInt64 = 0
    init(adapter: any ComputerAdapter = ComputerAccessibility(), camera: any ComputerCaptureAdapter = ComputerCapture()) {
        self.adapter = adapter; self.camera = camera
    }
    var snapshot: ComputerObservation? { lock.withLock { current } }
    var authorizationSnapshot: (observation: ComputerObservation?, revision: UInt64) { lock.withLock { (current, revision) } }
    func replace(_ value: ComputerObservation?) { lock.withLock { if !invalidated { current = value; revision &+= 1 } } }
    func invalidate() { lock.withLock { invalidated = true; current = nil; revision &+= 1 } }
    func take(_ id: UUID) throws -> ComputerObservation {
        try lock.withLock {
            guard let current, current.observation_id == id else { throw InteractionError.staleObservation }
            self.current = nil
            revision &+= 1
            return current
        }
    }
}

struct ComputerTool: DispatcherTool {
    let kind: ComputerPlan.Tool
    let context: ForegroundInteractions
    let application: any ComputerApplicationAdapter
    let permissions: @Sendable () -> ComputerPermissions
    init(kind: ComputerPlan.Tool, context: ForegroundInteractions,
         application: any ComputerApplicationAdapter = SystemComputerApplication(),
         permissions: @escaping @Sendable () -> ComputerPermissions = { ComputerPermissions.current() }) {
        self.kind = kind; self.context = context; self.application = application; self.permissions = permissions
    }
    private var isReadTool: Bool { [.listApps, .listWindows, .observe, .wait, .screenshot].contains(kind) }
    var requiresConfirmation: Bool { !isReadTool }
    var permissionClass: PermissionClass { [.act, .launch].contains(kind) ? .externalEffect : .readOnly }
    var sideEffectClass: ToolSideEffectClass { [.act, .launch].contains(kind) ? .nonIdempotentWrite : .readOnly }
    func requiresReadConfirmation(argumentsJSON: String) -> Bool { false }
    func requiresHardConfirmation(argumentsJSON: String) -> Bool {
        guard !isReadTool else { return false }
        let snapshot = context.desktop.snapshot
        guard let parsed = try? plan(argumentsJSON, snapshot) else { return true }
        return parsed.isHighRisk(for: kind, observation: snapshot)
    }
    func approvalRoute(argumentsJSON: String) -> ApprovalRoute {
        guard !isReadTool else { return .deterministic }
        return requiresHardConfirmation(argumentsJSON: argumentsJSON) ? .manualOnly : .deterministic
    }
    func autoReviewEvidence(argumentsJSON: String) -> [String: String] {
        guard !isReadTool else { return [:] }
        let snapshot = context.desktop.snapshot
        guard let parsed = try? plan(argumentsJSON, snapshot),
              let bundle = targetBundle(for: parsed, observation: snapshot) else { return [:] }
        return [
            "execution_profile": "desktop_control",
            "space": context.run.owner.space.rawValue,
            "bundle_id": bundle,
            "high_risk": parsed.isHighRisk(for: kind, observation: snapshot) ? "true" : "false"
        ]
    }
    private func targetBundle(for parsed: ComputerPlan, observation: ComputerObservation?) -> String? {
        guard let bundle = parsed.bundle_id ?? observation?.target.bundle,
              ComputerFence.allows(bundle: bundle) else { return nil }
        return bundle
    }
    func roundAuthorizationKey(argumentsJSON: String) -> String? {
        guard !isReadTool else { return nil }
        let snapshot = context.desktop.snapshot
        guard let parsed = try? plan(argumentsJSON, snapshot),
              !parsed.isHighRisk(for: kind, observation: snapshot),
              let bundle = targetBundle(for: parsed, observation: snapshot) else { return nil }
        return InteractionEvidence.hash([context.run.generation.uuidString, "desktop-control", bundle])
    }
    func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason { .desktopInteraction }
    func modelResultCharacterLimit(argumentsJSON: String) -> Int { 60_000 }

    private static let expectationSchema = #"{"type":"object","additionalProperties":false,"properties":{"identifier":{"type":"string","minLength":1,"maxLength":120},"role":{"type":"string","minLength":1,"maxLength":120},"title":{"type":"string","maxLength":120},"checked":{"type":"boolean"},"selected":{"type":"boolean"},"expanded":{"type":"boolean"}},"anyOf":[{"required":["identifier"]},{"required":["role","title"],"properties":{"title":{"minLength":1}}}]}"#
    private static let shortcutKeys = ComputerAction.keyCodes.keys.sorted().map { #""\#($0)""# }.joined(separator: ",")

    var definition: ToolDefinition {
        let description: String, schema: String
        switch kind {
        case .listApps:
            description = "Find running allowed macOS apps by a narrow name or exact bundle query (2-80 bytes). Read-only, no confirmation. Bounded results without global window titles."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"query":{"type":"string","minLength":2,"maxLength":80}},"required":["query"]}"#
        case .listWindows:
            description = "List the named app's visible allowed windows, then observe one exact window_id. Read-only, no confirmation. Minimized and protected windows are excluded."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"bundle_id":{"type":"string"}},"required":["bundle_id"]}"#
        case .wait:
            description = "Wait up to five seconds for one unique AX identifier or exact role and title pair. Optional checked, selected and expanded states must match that control. Returns a fresh untrusted observation. Read-only, no confirmation or input."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"bundle_id":{"type":"string"},"window_id":{"type":"integer"},"expect":\#(Self.expectationSchema)},"required":["bundle_id","expect"]}"#
        case .launch:
            description = "Launch one installed macOS app in the background by exact bundle_id under the same per-app control lease as ordinary actions for this round. Running apps are left alone. No paths, URLs, documents, scripts or launch arguments. The receipt only proves the app is running. Call computer_observe for its window. Ask the user to restore a minimized window. Never automatically replay an unconfirmed launch."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"bundle_id":{"type":"string"}},"required":["bundle_id"]}"#
        case .observe:
            description = "Read the bounded untrusted AX tree of the named running app's focused window without confirmation or activation. Use computer_launch first if needed. Optional window_id pins the window. Coordinates are global top-left logical points. Report actual failure reasons and AX codes. An empty AX subtree may omit items. Try an enabled search field or computer_screenshot. When target_in_front is true, background actions pause. A screenshot remains available before requesting mode=foreground or waiting for the user to switch away. For has_protected_fields, ask the user to enter credentials manually and reply when finished, then observe again. Never request secrets."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"bundle_id":{"type":"string"},"window_id":{"type":"integer"}},"required":["bundle_id"]}"#
        case .screenshot:
            description = "Inspect the previously observed window visually, even while background actions are paused. Read-only, no confirmation. Optional display_id restricts capture to that display and this window only. crop is global logical points inside the approved window. Convert image pixels using frame origin and scale. Unchanged frames are omitted. Optional ocr returns bounded text and ocr_blocks with global logical bounds from redacted pixels only. Text-only models receive OCR automatically with visual_omitted_reason=model_text_only. annotate labels observed controls. Crop tightly for more detail."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"observation_id":{"type":"string"},"display_id":{"type":"integer"},"ocr":{"type":"boolean"},"annotate":{"type":"boolean"},"crop":{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"},"width":{"type":"number"},"height":{"type":"number"}},"required":["x","y","width","height"],"additionalProperties":false}},"required":["observation_id"]}"#
        case .act:
            description = "Use the latest observation_id. Ordinary actions use a per-app control lease for this round. Destructive, commit and system-level actions require hard manual confirmation each time. Background actions must appear in state.backgroundActions. Use flag for setChecked/setSelected/setExpanded, number for setNumber, and delta (percent) for AXScrollBar scroll. setValue replaces the entire ordinary field. replaceSelection changes only the observed selection. For target_in_front or foreground-only input, specify mode=foreground on each action. Only foreground focus then text on one element may be batched. Foreground scroll takes vertical delta and/or horizontal delta_x in lines. Single-character shortcuts require command, control or option. Optional expect waits for one identifier or role and title pair with the required state. No credentials, control characters or automatic retries. Each non-uncertain receipt includes the updated observation.observation_id and AX tree in observation.tree. Reuse them. Dispatch alone does not prove success. Use computer_observe only for a refresh, computer_wait for a pending condition or computer_screenshot for visual evidence."
            schema = #"{"type":"object","additionalProperties":false,"properties":{"observation_id":{"type":"string"},"actions":{"type":"array","minItems":1,"maxItems":2,"items":{"type":"object","additionalProperties":false,"properties":{"kind":{"type":"string","enum":["activate","focus","click","rightClick","doubleClick","drag","scroll","text","shortcut","setValue","setChecked","setSelected","setExpanded","setNumber","replaceSelection","increment","decrement","showMenu"]},"mode":{"type":"string","enum":["background","foreground"]},"flag":{"type":"boolean"},"number":{"type":"number"},"expect":\#(Self.expectationSchema),"element_id":{"type":"integer"},"x":{"type":"number"},"y":{"type":"number"},"to_x":{"type":"number"},"to_y":{"type":"number"},"delta":{"type":"integer","minimum":-100,"maximum":100},"delta_x":{"type":"integer","minimum":-100,"maximum":100},"text":{"type":"string"},"key":{"type":"string","enum":[\#(Self.shortcutKeys)]},"modifiers":{"type":"array","items":{"type":"string","enum":["command","option","shift","control"]}}},"required":["kind"]}}},"required":["observation_id","actions"]}"#
        }
        return ToolDefinition(name: kind.rawValue, description: description, parametersSchemaJSON: schema)
    }
    private var allowsPausedObservation: Bool { isReadTool }
    private func allowsPaused(for parsed: ComputerPlan) -> Bool {
        allowsPausedObservation || (kind == .act && parsed.actions?.allSatisfy { $0.executionMode == .foreground } == true)
    }
    private func plan(_ json: String, _ observed: ComputerObservation?) throws -> ComputerPlan {
        try context.run.checkDesktop(allowPaused: true)
        guard context.desktopEnabled else { throw InteractionError.deniedTarget }
        // A paused run may have invalidated its observation. Report the pause
        // before parsing that stale background plan; foreground still needs a snapshot.
        if kind == .act, observed == nil { try context.run.checkDesktop() }
        let parsed = try ComputerPlan.parse(json, for: kind, observation: observed)
        try context.run.checkDesktop(allowPaused: allowsPaused(for: parsed))
        return parsed
    }
    func validateArguments(argumentsJSON: String) throws { _ = try plan(argumentsJSON, context.desktop.snapshot) }
    func executionAuthorizationKey(argumentsJSON: String) -> String? {
        let authorization = context.desktop.authorizationSnapshot
        let snapshot = authorization.observation
        guard (try? plan(argumentsJSON, snapshot)) != nil else { return nil }
        return InteractionEvidence.hash([context.run.generation.uuidString, String(context.run.controlRevision), kind.rawValue, argumentsJSON, String(authorization.revision),
                                         snapshot?.fingerprint ?? "", snapshot?.observation_id.uuidString ?? ""])
    }
    func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? {
        let observation = context.desktop.snapshot
        return (try? plan(argumentsJSON, observation))?.approval(kind, observation: observation).presentation(reason: kind.rawValue)
    }
    func execute(argumentsJSON: String) async throws -> String { throw InteractionError.expired }
    func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        let run = context.run, session = context.desktop
        let allowPaused = allowsPausedObservation
            || (kind == .act && (try? ComputerPlan.parse(argumentsJSON, for: kind, observation: session.snapshot))?.actions?.allSatisfy { $0.executionMode == .foreground } == true)
        do {
            try run.checkDesktop(allowPaused: allowPaused)
            return try await run.perform(tool: kind.rawValue, timeout: [.act, .launch].contains(kind) ? InteractionLimits.plan : InteractionLimits.step,
                                             allowPaused: allowPaused) {
                guard await context.isCurrent() else {
                    throw ComputerDiagnostic(.foregroundContextChanged, stage: .authorization)
                }
                guard let authorizationKey, executionAuthorizationKey(argumentsJSON: argumentsJSON) == authorizationKey else {
                    throw ComputerDiagnostic(.authorizationChanged, stage: .authorization)
                }
                let observed = session.snapshot
                let parsed = try plan(argumentsJSON, observed)
                try run.check(allowPaused: allowPaused)
                if kind == .listApps, let query = parsed.query {
                    try run.consume()
                    return InteractionEvidence.boundary + (try await InteractionEvidence.json(ComputerDiscovery.applications(query: query)))
                }
                if kind == .listWindows, let bundle = parsed.bundle_id {
                    try run.consume()
                    try permissions().require(.observe)
                    return InteractionEvidence.boundary + (try await InteractionEvidence.json(ComputerAccessibility().listWindows(bundle: bundle)))
                }
                if kind == .wait, let bundle = parsed.bundle_id, let expect = parsed.expect {
                    try run.consume()
                    try permissions().require(.observe)
                    let deadline = ContinuousClock.now + .seconds(5)
                    repeat {
                        try run.checkDesktop(allowPaused: allowsPausedObservation)
                        let fresh = try await session.adapter.observe(.init(bundle: bundle, window: parsed.window_id))
                        if expect.matches(fresh) {
                            try await context.acceptObservation(fresh)
                            return InteractionEvidence.boundary + (try InteractionEvidence.json(fresh))
                        }
                        try await Task.sleep(for: .milliseconds(250))
                    } while ContinuousClock.now < deadline
                    throw InteractionError.timedOut
                }
                if kind == .launch, let bundle = parsed.bundle_id {
                    try run.consume()
                    session.replace(nil)
                    let receipt = try await application.open(bundle: bundle) {
                        try run.check(allowPaused: allowsPausedObservation)
                        guard context.isCurrent() else {
                            throw ComputerDiagnostic(.foregroundContextChanged, stage: .applicationLaunch)
                        }
                    }
                    try run.check(allowPaused: allowsPausedObservation)
                    return try InteractionEvidence.json(receipt)
                }
                try permissions().require(kind)
                if kind == .observe, let bundle = parsed.bundle_id {
                    try run.consume()
                    session.replace(nil)
                    let fresh = try await session.adapter.observe(.init(bundle: bundle, window: parsed.window_id))
                    let json = try InteractionEvidence.json(fresh)
                    try run.check(allowPaused: allowsPausedObservation)
                    try await context.acceptObservation(fresh)
                    return InteractionEvidence.boundary + json
                }
                guard let observed else { throw InteractionError.staleObservation }
                if kind == .screenshot {
                    try run.consume()
                    let target = ComputerTarget(observed.target, independentCapture: parsed.display_id == nil)
                    try await session.adapter.validateCapture(target, approved: observed, stage: .beforeCapture)
                    try run.checkDesktop(allowPaused: true)
                    let frame = try await session.camera.frame(observed, plan: parsed)
                    try await session.adapter.validateCapture(target, approved: observed, stage: .afterCapture)
                    guard executionAuthorizationKey(argumentsJSON: argumentsJSON) == authorizationKey else {
                        throw ComputerDiagnostic(.authorizationChanged, stage: .afterCapture)
                    }
                    let window = observed.target
                    return try await context.images.submit(frame, tool: kind.rawValue,
                        target: "\(window.bundle)#\(window.pid)#\(window.launch)#\(window.window)",
                        observation: observed.observation_id)
                }
                let receipt = try await performAction(parsed, observationID: observed.observation_id)
                let result = try InteractionEvidence.json(receipt)
                if receipt.status == .uncertain { throw ToolExecutionFailure(message: result) }
                return InteractionEvidence.boundary + result
            }
        } catch {
            session.replace(nil)
            if error is CancellationError { throw CancellationError() }
            if error as? InteractionError == .expired, kind == .act,
               let failure = run.desktopTermination(at: .inputMonitoring) { throw failure }
            if let failure = error as? ToolExecutionFailure { throw failure }
            if let failure = error as? ComputerDiagnostic { throw failure }
            if kind == .act, error as? InteractionError == .timedOut {
                throw ToolExecutionFailure(message: try InteractionEvidence.json(
                    ComputerExecution.Receipt(status: .uncertain, completed: 0, error: InteractionError.timedOut.rawValue)))
            }
            if kind == .launch, error as? InteractionError == .timedOut {
                throw ComputerDiagnostic(.applicationLaunchUnconfirmed, stage: .applicationLaunch, error: .timedOut)
            }
            throw error as? InteractionError ?? InteractionError.unavailable
        }
    }

    /// Keep the ticket, activation exception and input monitor in one scope.
    /// The asynchronous adapter does the AX work outside the main actor.
    @MainActor
    private func performAction(_ plan: ComputerPlan, observationID: UUID) async throws -> ComputerExecution.Receipt {
        guard let first = plan.actions?.first, let last = plan.actions?.last else { throw InteractionError.invalidPlan }
        let run = context.run, session = context.desktop
        let foreground = first.executionMode == .foreground
        try run.checkDesktop(allowPaused: foreground)
        guard context.isCurrent() else {
            throw ComputerDiagnostic(.foregroundContextChanged, stage: .authorization)
        }
        let approval = try session.take(observationID)
        let ticket = try ComputerCoordination.acquire(pid: approval.target.pid, foreground: foreground, owner: run.generation)
        var control: ComputerControl?
        var completed = false
        defer {
            control?.stop()
            context.targetWatch.permitForeground(false)
            ComputerCoordination.release(ticket)
            if completed {
                context.desktopCursor.scheduleFadeOut()
            } else {
                context.desktopCursor.hideImmediately()
                if run.active && !run.isPaused { context.preview.setPhase("uncertain") }
            }
        }
        if foreground && run.isPaused { run.resumeControl() }
        context.targetWatch.permitForeground(foreground)

        func mark(_ action: ComputerAction, at point: CGPoint?, id: UUID) {
            context.preview.mark(id: id, at: point, action: action.kind.rawValue, run: run)
            if let point {
                context.desktopCursor.show(at: point, action: action.kind.rawValue,
                                           foreground: foreground, space: run.owner.space)
            }
        }
        mark(first, at: try? first.point(in: approval), id: approval.observation_id)
        context.preview.setPhase("executing")
        control = try ComputerControl.start(run: run, plan: plan, approved: approval, desktopCursor: context.desktopCursor)
        let receipt = try await ComputerExecution.execute(plan, approved: approval, run: run, adapter: session.adapter)
        guard receipt.status != .uncertain else { return receipt }
        try run.checkDesktop()
        guard context.isCurrent() else {
            throw ComputerDiagnostic(.foregroundContextChanged, stage: .afterAction)
        }
        if let fresh = receipt.observation {
            session.replace(fresh)
            context.preview.observe(id: fresh.observation_id, target: fresh.target.bundle,
                                    bounds: fresh.target.bounds, controls: fresh.tree.nodes.map(\.bounds), run: run)
            mark(last, at: last.destination ?? (try? last.point(in: approval)), id: fresh.observation_id)
        }
        completed = true
        context.preview.setPhase(receipt.status.rawValue)
        return receipt
    }
}
