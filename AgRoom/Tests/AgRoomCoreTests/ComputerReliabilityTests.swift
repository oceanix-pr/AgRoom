import AppKit
import os
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Computer reliability", .appKitHost)
@MainActor
struct ComputerReliabilityTests {
    private func observation(_ checked: Bool, complete: Bool = true) throws -> ComputerObservation {
        let area = CGRect(x: 0, y: 0, width: 300, height: 200)
        var tree = InteractionTree()
        tree.append(InteractionNode(id: 1, role: "AXCheckBox", title: "Option", identifier: "option", enabled: true,
            bounds: CGRect(x: 20, y: 30, width: 100, height: 30), depth: 1,
            state: ComputerControlState(checked: checked, backgroundActions: [.click, .setChecked])), in: area)
        return try ComputerObservation(target: ComputerWindow(bundle: "org.example.fixture", pid: 52, window: 7,
            launch: 1, bounds: area, title: "Fixture", topology: "one"), tree: tree, captureComplete: complete)
    }

    private func callCapture(_ context: ForegroundInteractions, _ tool: String) -> ToolArtifactCapture {
        let owner = context.run.owner
        return ToolArtifactCapture(store: nil, origin: .init(space: owner.space, sessionID: owner.sessionID,
            runID: owner.runID, workspaceID: nil, operationID: UUID().uuidString, tool: tool))
    }

    @Test func pausedReadsResumeOnlyAfterFreshBackgroundObservation() async throws {
        let a = try observation(false), adapter = Fixture(a, next: a)
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
            desktopEnabled: true, desktop: ComputerSession(adapter: adapter), isCurrent: { true })
        defer { context.revoke() }
        context.desktop.replace(a)
        let action = ComputerTool(kind: .act, context: context)
        let actionArgs = #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"click","element_id":1}]}"#
        let oldActionKey = try #require(action.executionAuthorizationKey(argumentsJSON: actionArgs))
        context.pauseControl()
        #expect(throws: ComputerDiagnostic(.targetInUse, stage: .authorization)) { try action.validateArguments(argumentsJSON: actionArgs) }
        await ToolArtifactCapture.$current.withValue(callCapture(context, "computer_act")) {
            await #expect(throws: ComputerDiagnostic(.targetInUse, stage: .authorization)) {
                try await action.execute(argumentsJSON: actionArgs, authorizationKey: oldActionKey)
            }
        }
        for (kind, args) in [(ComputerPlan.Tool.observe, #"{"bundle_id":"org.example.fixture"}"#),
                             (.wait, #"{"bundle_id":"org.example.fixture","expect":{"identifier":"option","checked":false}}"#),
                             (.wait, #"{"bundle_id":"org.example.fixture","expect":{"role":"AXCheckBox","title":"Option"}}"#)] {
            context.pauseControl()
            let read = ComputerTool(kind: kind, context: context, permissions: { .init(accessibility: true, recording: false, monitoring: false) })
            let key = try #require(read.executionAuthorizationKey(argumentsJSON: args))
            let result = try await ToolArtifactCapture.$current.withValue(callCapture(context, kind.rawValue)) {
                try await read.execute(argumentsJSON: args, authorizationKey: key)
            }
            #expect(result.contains(#""target_in_front":false"#))
            #expect(!context.run.isPaused && context.desktop.snapshot?.observation_id == a.observation_id)
            #expect(action.executionAuthorizationKey(argumentsJSON: actionArgs) != oldActionKey)
        }
        let front = try ComputerObservation(target: a.target, tree: a.tree, masks: [CGRect(x: 1, y: 1, width: 5, height: 5)],
                                             targetInFront: true)
        try context.acceptObservation(front)
        #expect(context.run.isPaused && context.desktop.snapshot?.observation_id == front.observation_id)
        #expect(try InteractionEvidence.json(front).contains(#""has_protected_fields":true"#))
        context.targetWatch.targetDeactivated(front.target.pid, context: context)
        #expect(context.preview.phase == "resumable" && context.run.isPaused)
        try context.acceptObservation(a)
        #expect(!context.run.isPaused && context.desktop.snapshot?.observation_id != front.observation_id)
        context.revoke()
        #expect(throws: (any Error).self) { try context.acceptObservation(a) }
    }

    @Test func readToolsNeedNoConfirmationAndAppControlUsesScopedLease() throws {
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()), desktopEnabled: true)
        defer { context.revoke() }
        let policy = PermissionPolicy(mode: .dangerFullAccess, fileAreaPolicy: nil)
        let a = try observation(false); context.desktop.replace(a)
        for (kind, args) in [(ComputerPlan.Tool.observe, #"{"bundle_id":"org.example.fixture"}"#),
                             (.listWindows, #"{"bundle_id":"org.example.fixture"}"#),
                             (.wait, #"{"bundle_id":"org.example.fixture","expect":{"identifier":"option"}}"#),
                             (.listApps, #"{"query":"Windows App"}"#),
                             (.screenshot, #"{"observation_id":"\#(a.observation_id)"}"#)] {
            let read = ComputerTool(kind: kind, context: context)
            let call = ToolCallRaw(id: "read", name: kind.rawValue, argumentsJSON: args)
            #expect(DispatcherEngine.confirmationRequirement(call, toolsByName: [kind.rawValue: read],
                authorizedKeys: [], permissionPolicy: policy) == nil)
        }
        let launch = ComputerTool(kind: .launch, context: context)
        let launchArgs = #"{"bundle_id":"org.example.fixture"}"#
        let leaseKey = try #require(launch.roundAuthorizationKey(argumentsJSON: launchArgs))
        let launchReq = DispatcherEngine.confirmationRequirement(.init(id: "launch", name: "computer_launch", argumentsJSON: launchArgs),
            toolsByName: ["computer_launch": launch], authorizedKeys: [], permissionPolicy: policy)
        #expect(launchReq?.kind == .normal && launchReq?.roundKey == leaseKey)
        #expect(launch.roundAuthorizationKey(argumentsJSON: #"{"bundle_id":"org.example.other"}"#) != leaseKey)

        let write = ComputerTool(kind: .act, context: context)
        let args = #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"click","element_id":1}]}"#
        #expect(write.roundAuthorizationKey(argumentsJSON: args) == leaseKey)
        // Once the app lease is granted, ordinary clicks on the same app need no repeated popup.
        #expect(DispatcherEngine.confirmationRequirement(.init(id: "write", name: "computer_act", argumentsJSON: args),
            toolsByName: ["computer_act": write], authorizedKeys: [leaseKey], permissionPolicy: policy) == nil)

        // High-risk destructive/commit actions always remain hard manual confirmations.
        var dangerTree = InteractionTree()
        dangerTree.append(InteractionNode(id: 1, role: "AXButton", title: "Delete All", identifier: "delete", enabled: true,
            bounds: CGRect(x: 20, y: 30, width: 100, height: 30), depth: 1,
            state: ComputerControlState(backgroundActions: [.click])), in: a.target.bounds)
        let dangerObs = try ComputerObservation(target: a.target, tree: dangerTree)
        context.desktop.replace(dangerObs)
        let dangerArgs = #"{"observation_id":"\#(dangerObs.observation_id)","actions":[{"kind":"click","element_id":1}]}"#
        let dangerReq = DispatcherEngine.confirmationRequirement(.init(id: "danger", name: "computer_act", argumentsJSON: dangerArgs),
            toolsByName: ["computer_act": write], authorizedKeys: [leaseKey], permissionPolicy: policy)
        #expect(dangerReq?.kind == .hard && dangerReq?.roundKey == nil)
        #expect(write.approvalRoute(argumentsJSON: dangerArgs) == .manualOnly)
    }

    @Test func publicTreeTruncationDoesNotImplyUnsafeCapture() throws {
        let a = try observation(false)
        var tree = a.tree
        for id in 2...250 {
            tree.append(.init(id: id, role: "AXButton", title: "Button", identifier: String(id), enabled: true,
                              bounds: a.target.bounds, depth: 1), in: a.target.bounds)
        }
        #expect(tree.truncated && tree.nodes.count == InteractionLimits.nodes)
        let safe = try ComputerObservation(target: a.target, tree: tree, captureComplete: true)
        let plan = try ComputerPlan.parse(#"{"observation_id":"\#(safe.observation_id)"}"#, for: .screenshot, observation: safe)
        #expect(plan.observation_id == safe.observation_id && safe.captureComplete)
        let unsafe = try ComputerObservation(target: a.target, tree: tree, captureComplete: false)
        #expect(throws: InteractionError.unsafeCapture) {
            try ComputerPlan.parse(#"{"observation_id":"\#(unsafe.observation_id)"}"#, for: .screenshot, observation: unsafe)
        }
        #expect(ComputerAccessibility.VisibleTree.includes(role: "AXGroup", title: "Connection", identifier: "", actionable: true))
        #expect(!ComputerAccessibility.VisibleTree.includes(role: "AXGroup", title: "Layout", identifier: ""))
    }

    @Test func foregroundTargetValidationIgnoresUnrelatedChurn() throws {
        let a = try observation(false)
        var tree = a.tree
        tree.append(.init(id: 2, role: "AXStaticText", title: "12:01", identifier: "clock", enabled: true,
                          bounds: CGRect(x: 200, y: 140, width: 80, height: 20), depth: 1), in: a.target.bounds)
        let live = try ComputerObservation(target: a.target, tree: tree)
        let plan = try ComputerPlan.parse(#"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"click","mode":"foreground","element_id":1}]}"#,
                                         for: .act, observation: a)
        let action = try #require(plan.actions?.first)
        #expect(a.fingerprint != live.fingerprint)
        try a.validateForegroundAction(action, against: live)
        let coordinatePlan = try ComputerPlan.parse(#"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"click","mode":"foreground","x":30,"y":40}]}"#,
                                                   for: .act, observation: a)
        let coordinate = try #require(coordinatePlan.actions?.first)
        try a.validateForegroundAction(coordinate, against: live)
        #expect(throws: (any Error).self) { try a.validateForegroundAction(coordinate, against: observation(true)) }
        #expect(throws: (any Error).self) { try a.validateForegroundAction(action, against: observation(true)) }
        let masked = try ComputerObservation(target: a.target, tree: a.tree, masks: [a.target.bounds])
        #expect(throws: (any Error).self) { try a.validateForegroundAction(action, against: masked) }
        for key in ComputerAction.keyCodes.keys {
            let json = #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"shortcut","mode":"foreground","key":"\#(key)","modifiers":["command"]}]}"#
            _ = try ComputerPlan.parse(json, for: .act, observation: a)
        }
    }

    @Test func rejectedImagesSwitchTheLiveRunToTextOnly() async throws {
        let fixtureID = UUID().uuidString
        CompatibilityProtocol.register(fixtureID, replies: [.init(body: "data: {\"choices\":[{\"delta\":{\"content\":\"Ready\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")])
        defer { CompatibilityProtocol.remove(fixtureID) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CompatibilityProtocol.self]
        config.httpAdditionalHeaders = ["X-AgRoom-Test-Fixture": fixtureID]
        let provider = CloudProvider(config: .init(name: "fixture", endpoint: "https://api.deepseek.com/v1", model: "deepseek-v4-pro"),
            apiKey: "fixture-key", session: URLSession(configuration: config))
        let engine = DispatcherEngine(provider: provider, tools: [], systemPrompt: "fixture")
        let support = InteractionImageSupport()
        engine.onImagesUnsupported = { support.markTextOnly() }
        engine.messages = [.init(role: .user, text: "Read the frame", images: [.init(data: Data([1]), mimeType: "image/png")])]
        let reply = try await engine.chatStreamWithRetry()
        #expect(reply.text.contains("Ready") && !support.supportsImages)
        #expect(engine.messages.allSatisfy { $0.images.isEmpty })
        #expect(CompatibilityProtocol.requests(fixtureID).count == 1)
    }

    @Test func textOnlyScreenshotsProduceOCRWithLogicalBounds() async throws {
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        defer { run.revoke() }
        let support = InteractionImageSupport(false)
        let images = InteractionImages(run: run, imageSupport: support)
        let area = CGRect(x: -320, y: 100, width: 320, height: 100)
        let pixels = CGSize(width: 640, height: 200)
        let ctx = try #require(CGContext(data: nil, width: 640, height: 200, bitsPerComponent: 8, bytesPerRow: 2560,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: pixels))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Connect 172.16.6.20" as NSString).draw(at: CGPoint(x: 20, y: 70), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let capture = InteractionCapture(image: try #require(ctx.makeImage()), bounds: area, masks: [], sourceScale: 2)
        let result = try await images.process(capture, tool: "computer_screenshot", target: "fixture", observation: UUID())
        #expect(result.data == nil && result.receipt.bytes == 0 && !result.receipt.unchanged)
        #expect(result.receipt.visual_omitted_reason == "model_text_only")
        #expect(result.receipt.text?.localizedCaseInsensitiveContains("Connect") == true)
        let blocks = try #require(result.receipt.ocr_blocks)
        #expect(!blocks.isEmpty && blocks.count <= 80)
        #expect(blocks.allSatisfy { area.contains($0.bounds) })
        let normalized = InteractionImages.OCRBlock(text: "test", normalizedBounds: CGRect(x: 0.25, y: 0.2, width: 0.5, height: 0.3), frame: result.receipt.frame)
        #expect(normalized.bounds == CGRect(x: -240, y: 150, width: 160, height: 30))
        let repeated = try await images.process(capture, tool: "computer_screenshot", target: "fixture", observation: UUID())
        #expect(repeated.receipt.unchanged)
        let dynamic = InteractionImageSupport()
        #expect(dynamic.supportsImages)
        dynamic.markTextOnly()
        #expect(!dynamic.supportsImages)
    }

    @Test func stateChangesInvalidateApproval() throws {
        let a = try observation(false), b = try observation(true)
        #expect(a.fingerprint != b.fingerprint)
        let same = try ComputerObservation(target: a.target, tree: a.tree, targetInFront: true)
        #expect(same.observation_id != a.observation_id && same.fingerprint == a.fingerprint)
        let updated = try ComputerObservation(target: a.target, tree: a.tree, fieldDigest: "updated")
        #expect(updated.fingerprint != a.fingerprint)
        #expect(try !InteractionEvidence.json(updated).contains("updated"))
        let args = #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"setChecked","element_id":1,"flag":true}]}"#
        let plan = try ComputerPlan.parse(args, for: .act, observation: a)
        #expect(try b.element(1).state?.satisfies(plan.actions![0]) == true)
        for action in [#"{"kind":"setChecked","element_id":1}"#, #"{"kind":"setChecked","element_id":1,"flag":true,"number":2}"#,
                       #"{"kind":"showMenu","element_id":1}"#,
                       #"{"kind":"click","element_id":1,"expect":{"identifier":"option","script":"unsafe"}}"#] {
            #expect(throws: (any Error).self) {
                try ComputerPlan.parse(#"{"observation_id":"\#(a.observation_id)","actions":[\#(action)]}"#, for: .act, observation: a)
            }
        }
    }

    @Test func incompleteCaptureFailsBeforePermissionsOrImageAccess() async throws {
        let a = try observation(false, complete: false)
        let json = #"{"observation_id":"\#(a.observation_id)"}"#
        #expect(throws: InteractionError.unsafeCapture) { try ComputerPlan.parse(json, for: .screenshot, observation: a) }
        let safe = try observation(false)
        let plan = try ComputerPlan.parse(#"{"observation_id":"\#(safe.observation_id)"}"#, for: .screenshot, observation: safe)
        await #expect(throws: InteractionError.unsafeCapture) { try await ComputerCapture().frame(a, plan: plan) }
    }

    private actor Fixture: ComputerAdapter {
        var current: ComputerObservation
        let next: ComputerObservation
        var calls = 0
        init(_ current: ComputerObservation, next: ComputerObservation) { self.current = current; self.next = next }
        private(set) var lastTarget: ComputerTarget?
        func observe(_ target: ComputerTarget) -> ComputerObservation {
            lastTarget = target
            return current
        }
        func advance() { current = next }
        func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) {
            calls += 1
            current = next
        }
    }

    private actor Camera: ComputerCaptureAdapter {
        let adapter: Fixture
        private(set) var calls = 0
        init(_ adapter: Fixture) { self.adapter = adapter }

        func frame(_ observation: ComputerObservation, plan: ComputerPlan) async throws -> InteractionCapture {
            calls += 1
            await adapter.advance()
            let ctx = try #require(CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 1200,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(observation.target.bounds)
            return InteractionCapture(image: try #require(ctx.makeImage()), bounds: observation.target.bounds,
                                      masks: observation.masks, sourceScale: 1, annotations: observation.tree.nodes)
        }
    }

    private func withClock(_ base: ComputerObservation, _ time: String) throws -> ComputerObservation {
        var tree = base.tree
        tree.append(.init(id: 2, role: "AXStaticText", title: time, identifier: "clock", enabled: true,
                          bounds: CGRect(x: 200, y: 140, width: 80, height: 20), depth: 1), in: base.target.bounds)
        return try ComputerObservation(target: base.target, tree: tree, masks: base.masks, targetInFront: base.target_in_front)
    }

    @Test func pausedScreenshotToleratesClockChangesAndKeepsControlPaused() async throws {
        let a = try observation(false)
        let front = try ComputerObservation(target: a.target, tree: a.tree,
            masks: [CGRect(x: 150, y: 10, width: 40, height: 20)], targetInFront: true)
        let approved = try withClock(front, "12:00")
        let adapter = try Fixture(withClock(front, "12:01"), next: withClock(front, "12:02"))
        let camera = Camera(adapter)
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
            desktopEnabled: true, desktop: ComputerSession(adapter: adapter, camera: camera), isCurrent: { true })
        defer { context.revoke() }
        try context.acceptObservation(approved)
        let tool = ComputerTool(kind: .screenshot, context: context,
            permissions: { .init(accessibility: true, recording: true, monitoring: false) })
        let args = #"{"observation_id":"\#(approved.observation_id)","annotate":true}"#
        let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        let capture = callCapture(context, tool.definition.name)
        let result = try await ToolArtifactCapture.$current.withValue(capture) {
            try await tool.execute(argumentsJSON: args, authorizationKey: key)
        }
        #expect(result.hasPrefix(InteractionEvidence.boundary))
        #expect(result.contains(#""masked":1"#) && result.contains(approved.observation_id.uuidString))
        #expect(capture.modelImages.count == 1 && capture.modelImages.first?.transientObservation == true)
        #expect(await camera.calls == 1)
        let target = try #require(await adapter.lastTarget)
        #expect(target.independentCapture && target.window == approved.target.window)
        #expect(target.pid == approved.target.pid && target.launch == approved.target.launch)
        #expect(context.run.isPaused && context.desktop.snapshot?.observation_id == approved.observation_id)
        #expect(throws: ComputerDiagnostic(.targetInUse, stage: .authorization)) { try context.run.checkDesktop() }
        await context.images.clear()
    }

    @Test func screenshotRejectsMaskWindowAndCoverageChangesOnEitherSideOfCapture() async throws {
        let a = try observation(false)
        let shifted = ComputerWindow(bundle: a.target.bundle, pid: a.target.pid, window: a.target.window,
            launch: a.target.launch, bounds: a.target.bounds.offsetBy(dx: 1, dy: 0), title: a.target.title, topology: a.target.topology)
        for changed in [try ComputerObservation(target: a.target, tree: a.tree, masks: [a.target.bounds]),
                        try ComputerObservation(target: a.target, tree: a.tree, displays: [1]),
                        try ComputerObservation(target: shifted, tree: a.tree), try observation(false, complete: false)] {
            for stage in [ComputerDiagnostic.Stage.beforeCapture, .afterCapture] {
                let adapter = Fixture(stage == .beforeCapture ? changed : a, next: changed)
                let camera = Camera(adapter)
                let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
                    desktopEnabled: true, desktop: ComputerSession(adapter: adapter, camera: camera), isCurrent: { true })
                defer { context.revoke() }
                context.desktop.replace(a)
                let tool = ComputerTool(kind: .screenshot, context: context,
                    permissions: { .init(accessibility: true, recording: true, monitoring: false) })
                let args = #"{"observation_id":"\#(a.observation_id)"}"#
                let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
                let capture = callCapture(context, tool.definition.name)
                await ToolArtifactCapture.$current.withValue(capture) {
                    await #expect(throws: ComputerDiagnostic(.observationChanged, stage: stage)) {
                        try await tool.execute(argumentsJSON: args, authorizationKey: key)
                    }
                }
                #expect(await camera.calls == (stage == .beforeCapture ? 0 : 1))
                #expect(capture.modelImages.isEmpty && context.desktop.snapshot == nil)
            }
        }
    }

    @Test func backgroundDispatchIgnoresClockButRejectsChangedControlMasksAndTakeover() async throws {
        let a = try observation(false)
        let approved = try withClock(a, "12:00"), live = try withClock(a, "12:01")
        let plan = try ComputerPlan.parse(
            #"{"observation_id":"\#(approved.observation_id)","actions":[{"kind":"click","element_id":1}]}"#,
            for: .act, observation: approved)
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        defer { run.revoke() }
        let adapter = Fixture(live, next: live)
        #expect(approved.fingerprint != live.fingerprint)
        let receipt = try await ComputerExecution.execute(plan, approved: approved, run: run, adapter: adapter)
        #expect(receipt.status == .dispatched && receipt.observation?.observation_id == live.observation_id)
        #expect(await adapter.calls == 1 && !receipt.retry_automatically)

        var moved = InteractionTree()
        let node = try a.element(1)
        moved.append(.init(id: 1, role: node.role, title: node.title, identifier: node.identifier, enabled: true,
                           bounds: node.bounds.offsetBy(dx: 1, dy: 0), depth: node.depth, state: node.state), in: a.target.bounds)
        for changed in [try observation(true), try ComputerObservation(target: a.target, tree: moved),
                        try ComputerObservation(target: a.target, tree: a.tree, masks: [a.target.bounds]),
                        try observation(false, complete: false),
                        try ComputerObservation(target: a.target, tree: a.tree, targetInFront: true)] {
            let rejected = Fixture(changed, next: live)
            await #expect(throws: ComputerDiagnostic.self) {
                try await ComputerExecution.execute(plan, approved: approved, run: run, adapter: rejected)
            }
            #expect(await rejected.calls == 0)
        }
    }

    @Test func annotationBadgesFitAtEdgesAndAvoidEarlierLabels() throws {
        let canvas = CGSize(width: 100, height: 60)
        let edge = CGRect(x: 95, y: 1, width: 5, height: 3)
        let small = try #require(InteractionImages.badgeRect(for: edge, textSize: .init(width: 14, height: 12),
                                                             canvas: canvas, occupied: []))
        let large = try #require(InteractionImages.badgeRect(for: edge, textSize: .init(width: 43, height: 12),
                                                             canvas: canvas, occupied: [small]))
        #expect(large.width > 43 && small.width < large.width && !small.intersects(large))
        #expect([small, large].allSatisfy { CGRect(origin: .zero, size: canvas).contains($0) })
        #expect(InteractionImages.badgeRect(for: edge, textSize: .init(width: 14, height: 12),
                                           canvas: .init(width: 3, height: 3), occupied: []) == nil)
    }

    @Test func desiredStateIsVerifiedAndActualObservationReturned() async throws {
        let a = try observation(false), b = try observation(true)
        let plan = try ComputerPlan.parse(
            #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"setChecked","element_id":1,"flag":true,"expect":{"identifier":"option","checked":true}}]}"#,
            for: .act, observation: a)
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        let adapter = Fixture(a, next: b)
        let result = try await ComputerExecution.execute(plan, approved: a, run: run, adapter: adapter)
        #expect(result.status == .verified && result.observation?.fingerprint == b.fingerprint)
        #expect(await adapter.calls == 1 && !result.retry_automatically)
    }

    @Test func incorrectPostStateIsUncertainAndNotRetried() async throws {
        let a = try observation(false)
        let plan = try ComputerPlan.parse(
            #"{"observation_id":"\#(a.observation_id)","actions":[{"kind":"setChecked","element_id":1,"flag":true}]}"#, for: .act, observation: a)
        let adapter = Fixture(a, next: a)
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        let result = try await ComputerExecution.execute(plan, approved: a, run: run, adapter: adapter)
        #expect(result.status == .uncertain && !result.retry_automatically)
        #expect(await adapter.calls == 1)
    }

    @Test func globalClaimsExcludeSameAppAndForegroundButRelease() throws {
        let a = try ComputerCoordination.acquire(pid: 42, foreground: false)
        let b = try ComputerCoordination.acquire(pid: 43, foreground: false)
        #expect(throws: InteractionError.busy) { try ComputerCoordination.acquire(pid: 42, foreground: false) }
        #expect(throws: InteractionError.busy) { try ComputerCoordination.acquire(pid: 44, foreground: true) }
        ComputerCoordination.release(a); ComputerCoordination.release(b)
        let c = try ComputerCoordination.acquire(pid: 44, foreground: true)
        #expect(throws: InteractionError.busy) { try ComputerCoordination.acquire(pid: 45, foreground: false) }
        ComputerCoordination.release(c)
        #expect(ComputerCoordination.activeCount == 0)
    }

    @Test func pauseInvalidatesAndReleaseDoesNotRetainContext() throws {
        weak var weakContext: ForegroundInteractions?
        do {
            let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
                                                desktopEnabled: true, isCurrent: { true })
            weakContext = context
            context.desktop.replace(try observation(false))
            context.pauseControl()
            #expect(context.run.isPaused && context.desktop.snapshot == nil)
            #expect(throws: (any Error).self) { try context.run.checkDesktop() }
            context.resumeControl()
            try context.run.checkDesktop()
            #expect(context.desktop.snapshot == nil)
        }
        #expect(weakContext == nil)
    }

    @Test func readSnapshotsFromDifferentRunsRemainIndependent() throws {
        let a = BrowserInteractionSnapshotCache(), b = BrowserInteractionSnapshotCache()
        let tab = UUID(), document = UUID(), generation = UUID()
        func snapshot(_ read: UUID) -> BrowserInteractionSnapshot {
            .init(space: .work, tabID: tab, documentVersion: document, readVersion: read,
                taskGeneration: generation, url: URL(string: "https://example.test/"), title: "Test", elements: [:])
        }
        let x = snapshot(UUID()), y = snapshot(UUID())
        a.record(x); b.record(y)
        #expect(a.snapshot(tabID: tab, space: .work)?.readVersion == x.readVersion)
        #expect(b.snapshot(tabID: tab, space: .work)?.readVersion == y.readVersion)
        a.clearSnapshots()
        #expect(b.snapshot(tabID: tab, space: .work)?.readVersion == y.readVersion)
    }
    private func solidImage(width: Int, height: Int, gray: CGFloat = 1) throws -> CGImage {
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(gray: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test func analysisReuseTracksRedactedPixelsSeparatelyFromLabels() async throws {
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { run.revoke(); try? FileManager.default.removeItem(at: root) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let store = InteractionImages(run: run, files: .init(root: root)) { _, frame in
            let number = calls.withLock { $0 += 1; return $0 }
            return [.init(text: String(number), normalizedBounds: CGRect(x: 0, y: 0, width: 1, height: 1), frame: frame)]
        }
        let window = try observation(false)
        let area = window.target.bounds
        let image = try solidImage(width: 300, height: 200)
        var frame = InteractionCapture(image: image, bounds: area, masks: [], sourceScale: 1)
        func read(_ capture: InteractionCapture, target: String = "fixture") async throws -> InteractionImages.Receipt {
            try await store.process(capture, tool: "computer_screenshot", target: target, observation: UUID()).receipt
        }
        let initial = try await read(frame)
        #expect(initial.text == nil && initial.bytes > 0)
        frame.ocr = true
        let recognized = try await read(frame)
        #expect(recognized.unchanged && recognized.bytes == 0 && recognized.text == "1")
        frame.annotations = window.tree.nodes
        let labeled = try await read(frame)
        #expect(!labeled.unchanged && labeled.bytes > 0 && labeled.text == "1" && labeled.changed_regions.isEmpty)
        let repeated = try await read(frame)
        #expect(repeated.unchanged && repeated.text == "1" && repeated.bytes == 0)
        frame.ocr = false
        let noText = try await read(frame)
        #expect(noText.text == nil && noText.ocr_blocks == nil)
        frame.ocr = true
        let other = try await read(frame, target: "other")
        #expect(!other.unchanged && other.text == "2" && other.changed_regions.isEmpty)
        let moved = InteractionCapture(image: image, bounds: area.offsetBy(dx: 10, dy: 0), masks: [], sourceScale: 1, ocr: true)
        let relocated = try await read(moved, target: "other")
        #expect(relocated.text == "3" && relocated.ocr_blocks?.first?.bounds == moved.bounds)
        let dark = InteractionCapture(image: try solidImage(width: 300, height: 200, gray: 0.3),
                                      bounds: moved.bounds, masks: [], sourceScale: 1, ocr: true)
        let changed = try await read(dark, target: "other")
        #expect(changed.text == "4" && !changed.changed_regions.isEmpty)
        await store.clear()
        let reset = try await read(dark, target: "other")
        #expect(!reset.unchanged && reset.text == "5" && reset.changed_regions.isEmpty)
        let covered = InteractionCapture(image: image, bounds: area, masks: [area], sourceScale: 1, ocr: true)
        let redacted = try await read(covered)
        #expect(redacted.text == "" && calls.withLock { $0 } == 5)
        await store.clear()
    }

    @Test func failedTextOnlyRecognitionDoesNotReplaceLastSuccessfulFrame() async throws {
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        defer { run.revoke() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let store = InteractionImages(run: run, imageSupport: .init(false)) { _, frame in
            let number = calls.withLock { $0 += 1; return $0 }
            if number == 2 { throw InteractionError.unavailable }
            return [.init(text: String(number), normalizedBounds: CGRect(x: 0, y: 0, width: 1, height: 1), frame: frame)]
        }
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 50)
        let capture = InteractionCapture(image: try solidImage(width: 80, height: 50), bounds: bounds, masks: [], sourceScale: 1)
        let first = try await store.process(capture, tool: "computer_screenshot", target: "A", observation: UUID())
        #expect(first.data == nil && first.receipt.text == "1" && first.receipt.visual_omitted_reason == "model_text_only")
        await #expect(throws: InteractionError.unavailable) {
            try await store.process(capture, tool: "browser_screenshot", target: "A", observation: UUID())
        }
        let repeatFrame = try await store.process(capture, tool: "computer_screenshot", target: "A", observation: UUID())
        #expect(repeatFrame.receipt.unchanged && repeatFrame.receipt.text == "1")
        let other = try await store.process(capture, tool: "browser_screenshot", target: "A", observation: UUID())
        #expect(!other.receipt.unchanged && other.receipt.text == "3")
        #expect(await store.usage.entries == 0)
    }

    @Test func previewUsesBoundedThumbnailAndClearsStaleTrail() async throws {
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
            desktopEnabled: true, isCurrent: { true })
        defer { context.revoke() }
        let tool = "computer_screenshot", id = UUID()
        let area = CGRect(x: -20, y: 10, width: 800, height: 450)
        let capture = InteractionCapture(image: try solidImage(width: 1600, height: 900), bounds: area, masks: [], sourceScale: 2)
        let output = callCapture(context, tool)
        let preview = context.preview
        preview.observe(id: id, target: "fixture", bounds: area, controls: [area.offsetBy(dx: -100, dy: 0)], run: context.run)
        #expect(preview.snapshot?.controls == [CGRect(x: -20, y: 10, width: 700, height: 450)])
        let result = try await ToolArtifactCapture.$current.withValue(output) {
            try await context.images.submit(capture, tool: tool, target: "fixture", observation: id)
        }
        #expect(result.hasPrefix(InteractionEvidence.boundary))
        let data = try #require(output.modelImages.first?.data)
        let original = try #require(NSBitmapImageRep(data: data))
        #expect(original.pixelsWide == 1600 && original.pixelsHigh == 900)
        let thumbnail = try #require(preview.snapshot?.image)
        #expect(thumbnail.width <= 768 && thumbnail.width * 9 == thumbnail.height * 16)
        #expect(preview.snapshot?.bounds == area)
        for x in [20, 40] {
            preview.mark(id: id, at: CGPoint(x: x, y: 50), action: "click", run: context.run)
        }
        #expect(preview.snapshot?.path?.count == 2)
        preview.mark(id: id, at: nil, action: "shortcut", run: context.run)
        #expect(preview.snapshot?.path == nil && preview.snapshot?.point == nil)
        for n in 0..<12 { preview.setPhase(String(n)) }
        #expect(preview.history.count == 8 && preview.phase == "11")
        await context.images.clear()
        #expect(preview.snapshot == nil && preview.history.isEmpty && preview.phase == "ready")
    }

    @Test func redactedImageAnalysisIsBoundedAndCacheClears() async throws {
        let run = InteractionRun(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("computer-analysis-" + UUID().uuidString)
        let store = InteractionImages(run: run, files: .init(root: root))
        let area = CGRect(x: 0, y: 0, width: 320, height: 200)
        let ctx = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 1280,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(area)
        let image = try #require(ctx.makeImage())
        let frame = InteractionCapture(image: image, bounds: area, masks: [area], sourceScale: 1, ocr: true)
        let output = try await store.process(frame, tool: "computer_screenshot", target: "fixture", observation: UUID())
        #expect(output.receipt.text?.isEmpty == true && output.receipt.bytes <= InteractionLimits.imageBytes)
        let repeated = try await store.process(frame, tool: "computer_screenshot", target: "fixture", observation: UUID())
        #expect(repeated.receipt.unchanged && repeated.receipt.changed_regions.isEmpty)
        await store.clear()
        let usage = await store.usage
        #expect(usage.entries == 0 && usage.bytes == 0)
        run.revoke()
        try? FileManager.default.removeItem(at: root)
    }

    @Test func scopedOperationKeepsClaimUntilUnderlyingWorkExits() async throws {
        let owner = UUID()
        let (ready, start) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await ComputerCoordination.perform(pid: 77, foreground: false, owner: owner) {
                start.yield(); start.finish()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        for await _ in ready { break }
        #expect(throws: InteractionError.busy) { try ComputerCoordination.acquire(pid: 77, foreground: false) }
        try await task.value
        #expect(ComputerCoordination.activeCount == 0)
    }

    @Test func pauseRotatesBrowserOpenAuthorizationEvenWithUnchangedURL() throws {
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
                                            desktopEnabled: false, isCurrent: { true })
        defer { context.revoke() }
        let tool = BrowserRunTool(base: BrowserOpenTool(space: .work), context: context)
        let args = #"{"url":"https://example.test/"}"#
        let first = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        context.pauseControl()
        context.resumeControl()
        let second = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        #expect(first != second)
    }

    @Test func largeUnicodeFieldHashIncludesTailWithoutTruncation() throws {
        let text = String(repeating: "中文🙂", count: 100_000)
        let digest = InteractionEvidence.textHash(text)
        #expect(digest == InteractionEvidence.textHash(text))
        #expect(digest != InteractionEvidence.textHash(text + "tail"))
        #expect(InteractionEvidence.textHash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let action = try JSONDecoder().decode(ComputerAction.self, from: Data(#"{"kind":"setValue","element_id":1,"text":"abc"}"#.utf8))
        let state = ComputerControlState(valueDigest: InteractionEvidence.textHash("abc"))
        #expect(state.satisfies(action))
    }

    @Test func pausedRunAllowsApprovedForegroundActAndCursorVisibilityRules() throws {
        let a = try observation(false)
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: UUID(), runID: UUID()),
            desktopEnabled: true, isCurrent: { true })
        defer { context.revoke() }
        let front = try ComputerObservation(target: a.target, tree: a.tree, targetInFront: true)
        try context.acceptObservation(front)
        #expect(context.run.isPaused && context.desktop.snapshot?.observation_id == front.observation_id)

        let action = ComputerTool(kind: .act, context: context)
        let backgroundArgs = #"{"observation_id":"\#(front.observation_id)","actions":[{"kind":"click","element_id":1}]}"#
        #expect(throws: ComputerDiagnostic(.targetInUse, stage: .authorization)) {
            try action.validateArguments(argumentsJSON: backgroundArgs)
        }
        #expect(action.executionAuthorizationKey(argumentsJSON: backgroundArgs) == nil)

        let foregroundArgs = #"{"observation_id":"\#(front.observation_id)","actions":[{"kind":"doubleClick","mode":"foreground","x":40,"y":40}]}"#
        try action.validateArguments(argumentsJSON: foregroundArgs)
        #expect(action.executionAuthorizationKey(argumentsJSON: foregroundArgs) != nil)
        #expect(!action.requiresHardConfirmation(argumentsJSON: foregroundArgs))
        #expect(action.roundAuthorizationKey(argumentsJSON: foregroundArgs) != nil)

        #expect(!ComputerDesktopCursor.shouldShow(style: .hidden, foreground: true))
        #expect(!ComputerDesktopCursor.shouldShow(style: .hidden, foreground: false))
        #expect(ComputerDesktopCursor.shouldShow(style: .desktop, foreground: true))
        #expect(ComputerDesktopCursor.shouldShow(style: .desktop, foreground: false))
        #expect(ComputerDesktopCursor.shouldShow(style: .preview, foreground: true))
        #expect(!ComputerDesktopCursor.shouldShow(style: .preview, foreground: false))

        let styleKey = ComputerCursorStyle.key(context.run.owner.space)
        let previousStyle = UserDefaults.standard.string(forKey: styleKey)
        defer {
            if let previousStyle { UserDefaults.standard.set(previousStyle, forKey: styleKey) }
            else { UserDefaults.standard.removeObject(forKey: styleKey) }
        }
        var observedCallbacks = 0
        context.preview.onObserved = { observedCallbacks += 1 }
        UserDefaults.standard.set(ComputerCursorStyle.preview.rawValue, forKey: styleKey)
        context.preview.observe(id: a.observation_id, target: a.target.bundle, bounds: a.target.bounds, controls: [], run: context.run)
        #expect(observedCallbacks == 1)
        UserDefaults.standard.set(ComputerCursorStyle.desktop.rawValue, forKey: styleKey)
        context.preview.observe(id: a.observation_id, target: a.target.bundle, bounds: a.target.bounds, controls: [], run: context.run)
        #expect(observedCallbacks == 1)

        #expect(ComputerDiagnostic(.targetInUse, stage: .beforeAction).next_action.contains("mode=foreground"))
        #expect(ComputerDiagnostic(.backgroundUnsupported, stage: .beforeAction).next_action.contains("mode=foreground"))
    }

}
