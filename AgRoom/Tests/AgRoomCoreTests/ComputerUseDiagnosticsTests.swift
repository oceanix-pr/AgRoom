import AppKit
import ApplicationServices
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Computer launch and window diagnostics", .appKitHost)
@MainActor struct ComputerUseDiagnosticsTests {
    @MainActor private final class ApplicationFixture: ComputerApplicationAdapter {
        var launches = 0
        var beforeOpen: (() -> Void)?
        func open(bundle: String, check: @escaping @MainActor @Sendable () throws -> Void) async throws -> ComputerLaunchReceipt {
            try check()
            beforeOpen?()
            try check()
            launches += 1
            return .init(bundle_id: bundle, pid: 42, launch_status: "launched", visible_window: false)
        }
    }

    private func context() -> ForegroundInteractions {
        ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
                               desktopEnabled: true, isCurrent: { true })
    }

    private func capture(_ context: ForegroundInteractions, tool: String, space: AppSpace = .work) -> ToolArtifactCapture {
        let owner = context.run.owner
        return ToolArtifactCapture(store: nil, origin: .init(space: space, sessionID: owner.sessionID,
            runID: owner.runID, workspaceID: nil, operationID: UUID().uuidString, tool: tool))
    }

    @Test("Launching uses an app-scoped approval and does not require unrelated macOS permissions")
    func launchApprovalAndReplay() async throws {
        let context = context(), application = ApplicationFixture()
        defer { context.revoke() }
        let tool = ComputerTool(kind: .launch, context: context, application: application,
                                permissions: { .init(accessibility: false, recording: false, monitoring: false) })
        let args = #"{"bundle_id":"com.example.desktop-fixture"}"#
        let name = tool.definition.name
        let call = ToolCallRaw(id: "launch", name: name, argumentsJSON: args)
        #expect(tool.sideEffectClass == .nonIdempotentWrite && tool.permissionClass == .externalEffect)
        let requirement = DispatcherEngine.confirmationRequirement(call, toolsByName: [name: tool],
            authorizedKeys: [name], permissionPolicy: .init(mode: .dangerFullAccess, fileAreaPolicy: nil))
        #expect(requirement?.kind == .normal && requirement?.roundKey != nil)
        #expect(tool.approvalRoute(argumentsJSON: args) == .deterministic)
        for mode in [PermissionMode.readOnly, .workspaceWrite] {
            let verdict = PermissionPolicy(mode: mode, fileAreaPolicy: nil).assess(toolName: name,
                permissionClass: tool.permissionClass, argumentsJSON: args, skillWorkspace: nil)
            guard case .deny = verdict else { Issue.record("Launch escaped the desktop mode ceiling"); continue }
        }
        for role in [RuntimeProfile.Role.daemon, .scheduled, .team, .delegate] {
            #expect(!RuntimeProfile(role, host: .foregroundApp).permits(name, resource: nil))
        }
        let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        try await ToolArtifactCapture.$current.withValue(capture(context, tool: name)) {
            await #expect(throws: ComputerDiagnostic(.authorizationChanged, stage: .authorization)) {
                try await tool.execute(argumentsJSON: #"{"bundle_id":"com.example.other"}"#, authorizationKey: key)
            }
            #expect(application.launches == 0)
            let fresh = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
            let receipt = try await tool.execute(argumentsJSON: args, authorizationKey: fresh)
            #expect(receipt.contains(#""launch_status":"launched""#))
            #expect(receipt.contains(#""visible_window":false"#))
            #expect(receipt.contains("computer_observe"))
            await #expect(throws: ComputerDiagnostic(.authorizationChanged, stage: .authorization)) {
                try await tool.execute(argumentsJSON: args, authorizationKey: fresh)
            }
        }
        #expect(application.launches == 1)
    }

    @Test("Space mismatch, revocation and protected targets prevent launch")
    func launchIsolationAndRevocation() async throws {
        let context = context(), application = ApplicationFixture()
        defer { context.revoke() }
        let tool = ComputerTool(kind: .launch, context: context, application: application)
        let args = #"{"bundle_id":"com.example.desktop-fixture"}"#
        for bundle in ["com.apple.Terminal", "com.agroom.app", "com.apple.systempreferences", "com.1password.app", "/Applications/App.app"] {
            #expect(throws: InteractionError.deniedTarget) {
                try tool.validateArguments(argumentsJSON: InteractionEvidence.json(["bundle_id": bundle]))
            }
        }
        #expect(throws: InteractionError.deniedTarget) {
            try tool.validateArguments(argumentsJSON: #"{"bundle_id":"com.example.desktop-fixture","arguments":["--unsafe"]}"#)
        }
        let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        await ToolArtifactCapture.$current.withValue(capture(context, tool: tool.definition.name, space: .personal)) {
            await #expect(throws: InteractionError.expired) { try await tool.execute(argumentsJSON: args, authorizationKey: key) }
        }
        #expect(application.launches == 0)
        application.beforeOpen = { context.revoke() }
        let fresh = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        await ToolArtifactCapture.$current.withValue(capture(context, tool: tool.definition.name)) {
            await #expect(throws: InteractionError.expired) { try await tool.execute(argumentsJSON: args, authorizationKey: fresh) }
        }
        #expect(application.launches == 0)
    }

    @Test("Invisible, moving, ambiguous and replaced windows produce distinct diagnostics")
    func windowMatchReasons() throws {
        let rect = CGRect(x: -900, y: 40, width: 700, height: 500)
        let row = ComputerAccessibility.WindowRow(pid: 42, id: 7, rect: rect, layer: 0)
        #expect(try ComputerAccessibility.matchWindow(pid: 42, bounds: rect, pinned: 7, rows: [row]).id == 7)
        #expect(throws: ComputerDiagnostic(.windowNotVisible, stage: .windowMatch, candidates: 0)) {
            try ComputerAccessibility.matchWindow(pid: 43, bounds: rect, pinned: nil, rows: [row])
        }
        #expect(throws: ComputerDiagnostic(.windowGeometryMismatch, stage: .windowMatch, candidates: 1)) {
            try ComputerAccessibility.matchWindow(pid: 42, bounds: rect.offsetBy(dx: 3, dy: 0), pinned: nil, rows: [row])
        }
        #expect(throws: ComputerDiagnostic(.ambiguousWindow, stage: .windowMatch, candidates: 2)) {
            try ComputerAccessibility.matchWindow(pid: 42, bounds: rect, pinned: 7,
                rows: [row, .init(pid: 42, id: 8, rect: rect, layer: 0)])
        }
        #expect(throws: ComputerDiagnostic(.pinnedWindowChanged, stage: .windowMatch)) {
            try ComputerAccessibility.matchWindow(pid: 42, bounds: rect, pinned: 8, rows: [row])
        }
    }

    private actor FailingAction: ComputerAdapter {
        let observation: ComputerObservation
        let failure: ComputerDiagnostic
        init(_ observation: ComputerObservation, failure: ComputerDiagnostic) { self.observation = observation; self.failure = failure }
        func observe(_ target: ComputerTarget) -> ComputerObservation { observation }
        func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) throws { throw failure }
    }

    private actor FailingObservation: ComputerAdapter {
        let failure: ComputerDiagnostic
        private(set) var target: ComputerTarget?
        init(_ failure: ComputerDiagnostic) { self.failure = failure }
        func observe(_ target: ComputerTarget) throws -> ComputerObservation { self.target = target; throw failure }
        func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) { }
    }

    private actor DispatchFailure: ComputerAdapter {
        let observation: ComputerObservation
        let failure: ComputerDiagnostic
        let dispatch: Bool
        init(_ observation: ComputerObservation, failure: ComputerDiagnostic, dispatch: Bool) {
            self.observation = observation; self.failure = failure; self.dispatch = dispatch
        }
        func observe(_ target: ComputerTarget) -> ComputerObservation { observation }
        func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) { }
        func performValidated(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) throws {
            if dispatch { ComputerExecution.markDispatched() }
            throw failure
        }
    }

    @Test("Pre-dispatch failures throw; the same failure after dispatch stays uncertain")
    func dispatchBoundary() async throws {
        let observation = try ComputerObservation(target: .init(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), title: "Fixture", topology: "fixture"),
            tree: InteractionTree())
        let plan = try ComputerPlan.parse(
            #"{"observation_id":"\#(observation.observation_id)","actions":[{"kind":"activate","mode":"foreground"}]}"#,
            for: .act, observation: observation)
        for stage: ComputerDiagnostic.Stage in [.applicationLookup, .windowLookup, .windowBounds, .windowMatch,
                                               .accessibilityTree, .displayLookup, .hitTest, .beforeAction] {
            let failure = ComputerDiagnostic(.applicationNotRunning, stage: stage)
            for dispatched in [false, true] {
                let context = context()
                defer { context.revoke() }
                let adapter = DispatchFailure(observation, failure: failure, dispatch: dispatched)
                if dispatched {
                    let result = try await ComputerExecution.execute(plan, approved: observation, run: context.run, adapter: adapter)
                    #expect(result.status == .uncertain && result.completed == 0)
                    #expect(result.diagnostic == failure && !result.retry_automatically)
                } else {
                    await #expect(throws: failure) {
                        try await ComputerExecution.execute(plan, approved: observation, run: context.run, adapter: adapter)
                    }
                }
            }
        }
        let context = context()
        defer { context.revoke() }
        let failure = ComputerDiagnostic(.applicationNotRunning, stage: .applicationLookup, candidates: 0)
        let adapter = FailingObservation(failure)
        await #expect(throws: failure) {
            try await ComputerExecution.execute(plan, approved: observation, run: context.run, adapter: adapter)
        }
        let recheck = try #require(await adapter.target)
        #expect(recheck.pid == observation.target.pid && recheck.launch == observation.target.launch)
        #expect(recheck.bundle == observation.target.bundle && recheck.window == observation.target.window)
    }

    @Test("A pinned process must match its bundle, PID and launch time")
    func pinnedApplicationIdentity() throws {
        let window = ComputerWindow(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), title: "Fixture", topology: "fixture")
        let target = ComputerTarget(window)
        #expect(target.pid == window.pid && target.launch == window.launch && target.window == window.window)
        try ComputerDiscovery.validate(.init(bundle: window.bundle, pid: 42, launch: 1, active: false, frontmostPID: nil), for: target)
        for process in [ComputerDiscovery.Process(bundle: "com.example.other", pid: 42, launch: 1, active: false, frontmostPID: nil),
                        .init(bundle: window.bundle, pid: 43, launch: 1, active: false, frontmostPID: nil),
                        .init(bundle: window.bundle, pid: 42, launch: 2, active: false, frontmostPID: nil)] {
            #expect(throws: ComputerDiagnostic(.applicationIdentityChanged, stage: .applicationLookup)) {
                try ComputerDiscovery.validate(process, for: target)
            }
        }
    }

    @Test("Observation preserves the actual application or AX failure through the desktop tool")
    func observationFailureIsPreserved() async throws {
        for failure in [ComputerDiagnostic(.applicationNotRunning, stage: .applicationLookup, candidates: 0),
                        ComputerAccessibility.axFailure(.cannotComplete, operation: "AXFocusedWindow", stage: .windowLookup)] {
            let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
                desktopEnabled: true, desktop: ComputerSession(adapter: FailingObservation(failure)), isCurrent: { true })
            defer { context.revoke() }
            let tool = ComputerTool(kind: .observe, context: context,
                                    permissions: { .init(accessibility: true, recording: false, monitoring: false) })
            let args = #"{"bundle_id":"com.example.fixture"}"#
            let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
            await ToolArtifactCapture.$current.withValue(capture(context, tool: tool.definition.name)) {
                await #expect(throws: failure) { try await tool.execute(argumentsJSON: args, authorizationKey: key) }
            }
            #expect(context.desktop.snapshot == nil)
            let json = try InteractionEvidence.json(failure)
            #expect(try JSONDecoder().decode(ComputerDiagnostic.self, from: Data(json.utf8)) == failure)
            #expect(ComputerDiagnosticDisplay.summary(json) != nil)
        }
    }

    @Test("An uncertain action keeps the underlying AX error and never permits automatic replay")
    func uncertainActionDiagnostics() async throws {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let observation = try ComputerObservation(target: .init(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: rect, title: "Fixture", topology: "fixture"), tree: InteractionTree())
        let plan = try ComputerPlan.parse(
            #"{"observation_id":"\#(observation.observation_id)","actions":[{"kind":"activate","mode":"foreground"}]}"#, for: .act, observation: observation)
        let failure = ComputerAccessibility.axFailure(.cannotComplete, operation: "AXRaise", stage: .focus)
        let context = context()
        defer { context.revoke() }
        let receipt = try await ComputerExecution.execute(plan, approved: observation, run: context.run,
                                                         adapter: FailingAction(observation, failure: failure))
        #expect(receipt.status == .uncertain && receipt.completed == 0)
        #expect(receipt.diagnostic == failure && receipt.error == "changedTarget" && !receipt.retry_automatically)
        let json = try InteractionEvidence.json(receipt)
        #expect(json.contains("AXRaise") && json.contains(String(AXError.cannotComplete.rawValue)))
        #expect(ComputerDiagnosticDisplay.summary(json) != nil)
    }

    @Test("AX layout churn cannot change element IDs, but fields, masks and actual controls still invalidate the observation")
    func stableVisibleTree() throws {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 160)
        let window = ComputerWindow(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: rect, title: "Fixture", topology: "fixture")
        func sample(layout: Bool, field: String = "private", enabled: Bool = true,
                    masks: [CGRect] = []) throws -> ComputerObservation {
            var visible = ComputerAccessibility.VisibleTree()
            for role in (layout ? ["AXGroup", "AXLayoutArea"] : []) + ["AXTextField", "AXButton"] {
                visible.append(role: role, title: "", identifier: "", rect: rect, depth: 1,
                               viewport: rect, enabled: enabled, focused: false, fieldValue: field)
            }
            return try ComputerObservation(target: window, tree: visible.tree, masks: masks, fieldDigest: visible.fieldDigest)
        }
        let a = try sample(layout: false), b = try sample(layout: true)
        #expect(a.observation_id != b.observation_id)
        #expect(a.fingerprint == b.fingerprint)
        #expect(try a.element(2) == b.element(2))
        #expect(try sample(layout: true, field: "other").fingerprint != a.fingerprint)
        #expect(try sample(layout: true, enabled: false).fingerprint != a.fingerprint)
        #expect(try sample(layout: true, masks: [rect]).fingerprint != a.fingerprint)
        #expect(try !InteractionEvidence.json(a).contains("private"))
    }

    @Test func batchedAXWalkPrunesOnlyDisjointBoundsAndMasksBeforeReadingValues() throws {
        let viewport = CGRect(x: -100, y: 0, width: 100, height: 100)
        var batches = [[String]]()
        var unsupported = AXError.attributeUnsupported
        let missing = try #require(AXValueCreate(.axError, &unsupported))
        func inspect(_ rect: CGRect?, role: String = "AXGroup", extra: [String: AnyObject] = [:],
                     publish: Bool = true) throws -> ComputerAccessibility.Visit {
            batches.removeAll()
            var values = extra
            values["AXRole"] = role as NSString
            if let rect {
                var origin = rect.origin, size = rect.size
                values["AXPosition"] = AXValueCreate(.cgPoint, &origin)
                values["AXSize"] = AXValueCreate(.cgSize, &size)
            }
            return try ComputerAccessibility.inspect(viewport: viewport, publish: publish, settings: false) { names, output in
                guard let keys = names as? [String] else { return .illegalArgument }
                batches.append(keys)
                output = keys.map { values[$0] ?? missing } as CFArray
                return .success
            }
        }

        let partial = CGRect(x: -20, y: 40, width: 60, height: 30)
        let fields: [String: AnyObject] = ["AXValue": "Clock" as NSString, "AXFocused": NSNumber(value: true),
                                           "AXEnabled": NSNumber(value: false), "AXTitle": NSNull()]
        guard case .publish(let rect, let attributes) = try inspect(partial, role: "AXStaticText", extra: fields)
        else { Issue.record("An intersecting label must survive traversal"); return }
        #expect(rect == partial && attributes.label == "Clock" && attributes.passive)
        #expect(attributes["AXFocused"] as? Bool == true && attributes["AXEnabled"] as? Bool == false)
        #expect(batches.count == 2)
        let keys = batches.flatMap { $0 }
        #expect(Set(keys).count == keys.count)
        #expect(Set(["AXRole", "AXSubrole", "AXHidden", "AXProtectedContent", "AXPosition", "AXSize",
                     "AXTitle", "AXDescription", "AXHelp", "AXIdentifier", "AXEnabled", "AXFocused", "AXValue"]).isSubset(of: keys))
        guard case .publish(_, let image) = try inspect(partial, role: "AXImage"), image.passive
        else { Issue.record("Image must skip interactive state probes"); return }
        guard case .skip = try inspect(viewport.offsetBy(dx: 150, dy: 0)) else {
            Issue.record("Disjoint containers must skip both details and descendants"); return
        }
        #expect(batches.count == 1 && !batches[0].contains("AXValue"))
        for unknown in [nil, CGRect.zero] {
            guard case .children = try inspect(unknown) else { Issue.record("Unknown geometry must descend"); return }
        }
        guard case .children = try inspect(partial, publish: false) else {
            Issue.record("Security traversal must continue beyond the public tree budget"); return
        }
        #expect(batches == [ComputerAccessibility.Attributes.safety])
        guard case .children = try inspect(partial, role: "AXButton", extra: fields, publish: false) else {
            Issue.record("Capture validation must scan descendants even for an interactive node"); return
        }
        #expect(batches.count == 1 && !batches[0].contains("AXValue") && !batches[0].contains("AXFocused"))
        for hint in [["AXSubrole": "AXSecureTextField" as NSString], ["AXProtectedContent": NSNumber(value: true)],
                     ["AXPlaceholderValue": "Password" as NSString], ["AXIdentifier": "otp" as NSString]] as [[String: AnyObject]] {
            guard case .mask(let mask) = try inspect(partial, role: "AXTextField", extra: hint, publish: false)
            else { Issue.record("Secure field was not masked"); return }
            #expect(mask == partial && batches.count == 1 && !batches[0].contains("AXValue"))
        }
        #expect(throws: InteractionError.unsafeCapture) {
            try inspect(nil, role: "AXTextField", extra: ["AXProtectedContent": NSNumber(value: true)])
        }
        var failure = AXError.cannotComplete
        let failed = try #require(AXValueCreate(.axError, &failure))
        #expect(throws: ComputerAccessibility.axFailure(.cannotComplete, operation: "AXProtectedContent", stage: .accessibilityTree)) {
            try inspect(partial, extra: ["AXProtectedContent": failed])
        }
    }

    @Test func waitAndActionUseUniqueRoleTitleOrIdentifierBeforeState() throws {
        let rect = CGRect(x: 0, y: 0, width: 140, height: 100)
        let target = ComputerWindow(bundle: "com.example.fixture", pid: 42, window: 7,
                                    launch: 1, bounds: rect, title: "Fixture", topology: "one")
        var tree = InteractionTree()
        func append(_ id: Int, identifier: String = "", title: String = "Done", checked: Bool) {
            tree.append(.init(id: id, role: "AXCheckBox", title: title, identifier: identifier, enabled: true,
                bounds: rect, depth: 1, state: .init(checked: checked, backgroundActions: [.click])), in: rect)
        }
        append(1, checked: true)
        let observation = try ComputerObservation(target: target, tree: tree)
        func condition(_ json: String) throws -> ComputerExpectation {
            let args = #"{"bundle_id":"com.example.fixture","expect":\#(json)}"#
            let plan = try ComputerPlan.parse(args, for: .wait, observation: nil)
            return try #require(plan.expect)
        }
        let selector = #"{"role":"AXCheckBox","title":"Done","checked":true}"#
        let expectation = try condition(selector)
        #expect(expectation.matches(observation))
        #expect(try !condition(#"{"role":"AXButton","title":"Done"}"#).matches(observation))
        #expect(try !condition(#"{"role":"AXCheckBox","title":"Done","checked":false}"#).matches(observation))
        let args = #"{"observation_id":"\#(observation.observation_id)","actions":[{"kind":"click","element_id":1,"expect":\#(selector)}]}"#
        let action = try ComputerPlan.parse(args, for: .act, observation: observation)
        #expect(action.actions?.first?.expect == expectation)
        append(2, identifier: "toggle", checked: false)
        #expect(try !expectation.matches(ComputerObservation(target: target, tree: tree)))
        let byID = try condition(#"{"identifier":"toggle","title":"Done","checked":false}"#)
        #expect(try byID.matches(ComputerObservation(target: target, tree: tree)))
        append(3, identifier: "toggle", title: "Other", checked: true)
        #expect(try !byID.matches(ComputerObservation(target: target, tree: tree)))
        for invalid in ["{}", #"{"checked":true}"#, #"{"title":"Done"}"#, #"{"role":"AXCheckBox"}"#,
                        #"{"identifier":" "}"#, #"{"role":"AXButton","title":""}"#, #"{"identifier":"toggle","extra":1}"#] {
            #expect(throws: InteractionError.invalidPlan) { try condition(invalid) }
        }
    }

    @Test func scrollAxesShortcutKeysAndToolSchemasAgree() throws {
        let rect = CGRect(x: 0, y: 0, width: 140, height: 100)
        let observation = try ComputerObservation(target: .init(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: rect, title: "Fixture", topology: "one"), tree: InteractionTree())
        func plan(_ action: String) throws -> ComputerPlan {
            try ComputerPlan.parse(#"{"observation_id":"\#(observation.observation_id)","actions":[\#(action)]}"#,
                                   for: .act, observation: observation)
        }
        let horizontal = try plan(#"{"kind":"scroll","mode":"foreground","x":20,"y":30,"delta_x":-100}"#)
        #expect(horizontal.actions?.first?.delta_x == -100)
        let both = try plan(#"{"kind":"scroll","mode":"foreground","x":20,"y":30,"delta":10,"delta_x":3}"#)
        #expect(both.actions?.first?.delta == 10 && both.actions?.first?.delta_x == 3)
        for invalid in [#"{"kind":"scroll","mode":"foreground","x":20,"y":30,"delta_x":101}"#,
                        #"{"kind":"scroll","mode":"foreground","x":20,"y":30,"delta":1,"delta_x":-101}"#,
                        #"{"kind":"scroll","mode":"foreground","x":20,"y":30,"delta":0,"delta_x":0}"#,
                        #"{"kind":"scroll","element_id":1,"delta":10,"delta_x":4}"#,
                        #"{"kind":"click","mode":"foreground","x":20,"y":30,"delta_x":1}"#,
                        #"{"kind":"shortcut","mode":"foreground","key":"1"}"#,
                        #"{"kind":"shortcut","mode":"foreground","key":"b","modifiers":["shift"]}"#,
                        #"{"kind":"shortcut","mode":"foreground","key":"f21"}"#] {
            #expect(throws: InteractionError.invalidPlan) { try plan(invalid) }
        }
        for key in "abcdefghijklmnopqrstuvwxyz0123456789" {
            for modifier in ["control", "option", "command"] {
                _ = try plan(#"{"kind":"shortcut","mode":"foreground","key":"\#(key)","modifiers":["\#(modifier)"]}"#)
            }
        }
        for index in 1...20 { _ = try plan(#"{"kind":"shortcut","mode":"foreground","key":"f\#(index)"}"#) }
        let quit = try plan(#"{"kind":"shortcut","mode":"foreground","key":"q","modifiers":["command"]}"#)
        #expect(quit.isHighRisk(for: .act, observation: observation))
        let context = context()
        defer { context.revoke() }
        func properties(_ kind: ComputerPlan.Tool) throws -> [String: Any] {
            let schema = ComputerTool(kind: kind, context: context).definition.parametersSchemaJSON
            let root = try #require(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
            return try #require(root["properties"] as? [String: Any])
        }
        let actions = try #require(try properties(.act)["actions"] as? [String: Any])
        let item = try #require(actions["items"] as? [String: Any])
        let fields = try #require(item["properties"] as? [String: [String: Any]])
        let keys = try #require(fields["key"]?["enum"] as? [String])
        #expect(Set(keys) == Set(ComputerAction.keyCodes.keys))
        #expect(fields["delta_x"]?["maximum"] as? Int == 100)
        let wait = try #require(try properties(.wait)["expect"] as? NSDictionary)
        #expect(wait == fields["expect"] as NSDictionary?)
        #expect((wait["properties"] as? NSDictionary)?["role"] != nil && wait["anyOf"] != nil)
    }

    @Test("Small pointer jitter is not takeover. Real movement ends the run and later calls retain the first reason")
    func interruptionThroughDispatcher() async throws {
        let context = context(), run = context.run
        defer { context.revoke() }
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                         mouseCursorPosition: .zero, mouseButton: .left))
        var monitor = ComputerInterruption.Takeover()
        func move(_ delta: Int64) {
            event.setIntegerValueField(.mouseEventDeltaX, value: delta)
            monitor.receive(.mouseMoved, event, run: run)
        }
        for _ in 0..<20 { move(2); move(-2) }
        #expect(run.active)
        // Quartz can retain the first source tag on a reused event. Keep the two sources distinct.
        let generated = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                             mouseCursorPosition: .zero, mouseButton: .left))
        generated.setIntegerValueField(.mouseEventDeltaX, value: 100)
        generated.setIntegerValueField(.eventSourceUserData, value: ComputerInterruption.eventTag)
        monitor.receive(.mouseMoved, generated, run: run)
        move(16)
        #expect(run.active)
        move(16)
        try #require(run.endReason == .pointerMoved)
        context.revoke()
        #expect(!run.active)
        let diagnostic = try #require(run.desktopTermination(at: .inputMonitoring))
        #expect(diagnostic.reason == .pointerMoved)
        #expect(try InteractionEvidence.json(diagnostic).contains(#""status":"uncertain""#))
        let tools: [any DispatcherTool] = [ComputerTool(kind: .observe, context: context),
            ComputerTool(kind: .launch, context: context), ComputerSettingsTool(context: context)]
        let engine = DispatcherEngine(tools: tools, systemPrompt: "")
        for tool in tools {
            let call = ToolCallRaw(id: UUID().uuidString, name: tool.definition.name,
                                  argumentsJSON: #"{"bundle_id":"com.example.fixture"}"#)
            #expect(tool.executionAuthorizationKey(argumentsJSON: call.argumentsJSON) == nil)
            let result = await engine.perform(call)
            #expect(!result.succeeded)
            let json = try #require(result.entry.resultFull)
            let failure = try JSONDecoder().decode(ComputerDiagnostic.self, from: Data(json.utf8))
            #expect(failure.reason == .pointerMoved && failure.stage == .authorization)
            #expect(failure.error == "interrupted" && !failure.retry_automatically)
            #expect(!json.contains("uncertain"))
            #expect(result.entry.desktopFailureSummary != nil)
        }
    }

    @Test("Revocation while computer_act is running preserves the cause through the deadline race")
    func interruptedActionReceipt() async throws {
        let context = context()
        defer { context.revoke() }
        let observation = try ComputerObservation(target: .init(bundle: "com.example.fixture", pid: 42, window: 7,
            launch: 1, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), title: "Fixture", topology: "fixture"),
            tree: InteractionTree())
        context.desktop.replace(observation)
        let tool = ComputerTool(kind: .act, context: context, permissions: {
            // Interrupt inside the live lease, before any platform input or event tap.
            context.run.revoke(.inputDetected)
            return .init(accessibility: true, recording: true, monitoring: true)
        })
        let args = #"{"observation_id":"\#(observation.observation_id)","actions":[{"kind":"doubleClick","mode":"foreground","x":50,"y":50}]}"#
        let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        await ToolArtifactCapture.$current.withValue(capture(context, tool: tool.definition.name)) {
            await #expect(throws: ComputerDiagnostic(.inputDetected, stage: .inputMonitoring, error: .interrupted)) {
                try await tool.execute(argumentsJSON: args, authorizationKey: key)
            }
        }
        #expect(context.desktop.snapshot == nil && !context.run.active)
        #expect(tool.executionAuthorizationKey(argumentsJSON: args) == nil)
    }

    @Test("Background work ignores unrelated typing, movement and clicks but honors takeover and Escape")
    func backgroundInterruption() throws {
        let context = context()
        var listener = ComputerInterruption.Takeover()
        listener.background = ComputerWindow(bundle: "org.example.fixture", pid: 42, window: 4, launch: 1,
            bounds: CGRect(x: 50, y: 50, width: 200, height: 200), title: "Test", topology: "one")
        let event = try #require(CGEvent(source: nil))
        event.location = CGPoint(x: 90, y: 90)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 99)
        event.setIntegerValueField(.mouseEventDeltaX, value: 180)
        for type: CGEventType in [.mouseMoved, .keyDown, .flagsChanged, .scrollWheel, .leftMouseDown] {
            listener.receive(type, event, run: context.run)
        }
        #expect(context.run.active)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 42)
        listener.receive(.leftMouseDown, event, run: context.run)
        #expect(context.run.endReason == .inputDetected)
        let escape = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        let other = self.context()
        listener.receive(.keyDown, escape, run: other.run)
        #expect(other.run.endReason == .stopRequested)
    }

    @Test("Input, stop, monitor loss and context revocation remain terminal and distinct")
    func immediateInterruptions() throws {
        for type: CGEventType in [.keyDown, .leftMouseDown, .scrollWheel, .flagsChanged, .leftMouseDragged,
                                  .tapDisabledByTimeout, .tapDisabledByUserInput] {
            let context = context(), event = try #require(CGEvent(source: nil))
            let lost = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
            if lost { event.setIntegerValueField(.eventSourceUserData, value: ComputerInterruption.eventTag) }
            var monitor = ComputerInterruption.Takeover()
            monitor.receive(type, event, run: context.run)
            #expect(!context.run.active)
            #expect(context.run.endReason == (lost ? .monitorLost : .inputDetected))
        }
        let stopped = context(), ended = context()
        stopped.run.revoke(.stopRequested)
        ended.revoke()
        #expect(stopped.run.desktopTermination(at: .inputMonitoring)?.reason == .stopRequested)
        #expect(ended.run.desktopTermination(at: .authorization)?.reason == .interactionEnded)
    }

    @Test("Diagnostic text is localized and old changedTarget receipts do not invent a cause")
    func diagnosticPresentation() throws {
        let original = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = original }
        for language in AppLanguage.allCases where language != .system {
            LanguageManager.shared.currentLanguage = language
            for reason in ComputerDiagnostic.Reason.allCases {
                let key = "computer.failure." + reason.rawValue
                #expect(L.string(key) != key)
            }
            let failure = ComputerAccessibility.axFailure(.cannotComplete, operation: "AXFocusedWindow", stage: .windowLookup)
            let json = try InteractionEvidence.json(failure)
            let summary = try #require(ComputerDiagnosticDisplay.summary(json))
            #expect(summary.contains("AXFocusedWindow") && summary.contains(String(AXError.cannotComplete.rawValue)))
            #expect(!summary.contains("computer.failure."))
            let legacy = try #require(ComputerDiagnosticDisplay.summary(#"{"error":"changedTarget","retry_automatically":false}"#))
            #expect(legacy == L.string("computer.failure.changedTarget"))
            let expired = ComputerDiagnosticDisplay.summary(#"Invalid tool arguments: {"error":"expired","retry_automatically":false}"#)
            #expect(expired == L.string("computer.failure.expired"))
        }
        #expect(ComputerDiagnosticDisplay.summary(#"{"error":"some unrelated failure"}"#) == nil)
    }
}
