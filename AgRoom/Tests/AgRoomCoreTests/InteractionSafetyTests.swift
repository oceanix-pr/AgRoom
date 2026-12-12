import AppKit
import os
import SwiftUI
import Testing
import WebKit
import ImageIO
import GRDB
@testable import AgRoomCore
@testable import AgRoomUI

@Suite("Foreground interaction safety", .appKitHost)
struct InteractionSafetyTests {
    @Test("All desktop tools register only in an enabled foreground host with full access")
    func completeDesktopAllowlist() {
        let expected: Set<String> = ["computer_list_apps", "computer_list_windows", "computer_wait", "computer_launch",
                                     "computer_observe", "computer_screenshot", "computer_act", "computer_settings"]
        #expect(EngineHostCapabilities.computerToolNames == expected)
        for name in expected {
            #expect(EngineHostCapabilities.foregroundApp.supportsInjectedTool(named: name))
            #expect(!EngineHostCapabilities.headless.supportsInjectedTool(named: name))
            for mode in [PermissionMode.readOnly, .workspaceWrite] {
                let verdict = PermissionPolicy(mode: mode, fileAreaPolicy: nil).assess(toolName: name,
                    permissionClass: .readOnly, argumentsJSON: "{}", skillWorkspace: nil)
                guard case .deny = verdict else { Issue.record("Desktop mode ceiling failed: \(name)"); continue }
            }
        }
    }

    @MainActor
    @Test("Returning from Settings restores desktop and browser tools for a new foreground turn")
    func foregroundHostDiscovery() async throws {
        let local = try DatabaseQueue()
        let global = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(local)
        try DatabaseBootstrap.prepareGlobal(global)
        let store = SpaceStore(current: .work) { name in
            .success(.init(queue: name == AppSpace.work.databaseFileName ? local : global, cipher: .plaintext))
        }
        _ = await store.prepare(.work)
        let providers = ProviderConfigService(databaseQueue: global)
        let provider = LLMProviderConfig(name: "Desktop fixture", endpoint: "https://desktop.invalid/v1", model: "fixture")
        try await providers.save(provider, apiKey: nil)
        let submitted = try #require(try await providers.chatModelChoices().first)
        let hub = Hub(spaceStore: store, providerService: providers)
        let scope = hub.scope(for: .work)
        let preferences = try #require(scope.makeProductPreferencesService())
        try await preferences.save(true, key: "computer-use")
        let cache = ChatViewModelCache()
        let model = cache.model(scope: scope)
        func page(_ selection: HubNavItem) -> some View {
            NavigationStack { Color.clear }
                .modifier(WorkspacePageModifier(text: .constant(""), selection: selection,
                                                scope: scope, chatModelCache: cache))
        }
        let host = NSHostingView(rootView: page(.chat))
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        func select(_ selection: HubNavItem) async throws {
            host.rootView = page(selection)
            // Let both the new page's appearance and the old page's teardown complete.
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            } while model.foregroundChatVisible != (selection == .chat) && .now < deadline
            try #require(model.foregroundChatVisible == (selection == .chat))
        }
        await model.load()
        model.newSession()
        try await select(.settings)
        try await select(.chat)
        let session = try #require(model.activeSessionId)
        let workspace = try #require(model.workspace(forSession: session))
        let run = ChatRunContext(space: .work, sessionID: session, messageID: UUID(), autoReviewEnabled: true,
                                 permissionMode: .dangerFullAccess, workspacePath: workspace.path)
        model.runState.begin(run)
        let engine = try await model.buildEngine(mode: .chat, submittedModel: submitted, workspacePath: workspace.path,
            permissionMode: run.permissionMode, sessionID: session, runID: run.id.value, autoReviewEnabled: true,
            taskRequest: "使用ComputerUse能力，打开设置换一张壁纸")
        let expected = EngineHostCapabilities.computerToolNames
        #expect(expected.isSubset(of: engine.effectiveRegisteredToolNames()))
        #expect(EngineHostCapabilities.browserToolNames.isSubset(of: engine.effectiveRegisteredToolNames()))
        #expect(expected.isSubset(of: engine.effectiveTools().map(\.name)))
        for direct: Set<String> in [[], expected] {
            let catalog = ToolCatalog(definitions: engine.effectiveTools(), directToolNames: direct)
            for query in ["ComputerUse", "computer use", "GUI 自动化", "桌面操控", "系统操控"] {
                let match = try catalog.search(argumentsJSON: InteractionEvidence.json(["query": query]))
                #expect(match.contains("computer_observe"))
                #expect(match.contains("computer_launch"))
            }
            for query in ["壁纸", "墙纸", "system settings", "wallpaper"] {
                let match = try catalog.search(argumentsJSON: InteractionEvidence.json(["query": query]))
                #expect(match.contains("computer_settings"))
            }
            catalog.setRestricted(["files_read"])
            let restricted = try catalog.search(argumentsJSON: #"{"query":"ComputerUse"}"#)
            #expect(!restricted.contains("computer_observe"))
        }
        let bound = try #require(run.interactions)
        #expect(bound.isCurrent())
        try await select(.settings)
        #expect(!bound.run.active && !bound.isCurrent())
        try await select(.chat)
        #expect(!bound.run.active && !bound.isCurrent())
    }

    @MainActor
    @Test("Turning off desktop control cancels in-flight work only in its owning space")
    func desktopSwitchRevokesActiveRun() async throws {
        let db = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(db)
        let model = ChatViewModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: db)),
                                  observeHostServices: false, draftDefaults: nil)
        let run = ChatRunContext(space: .work, sessionID: UUID(), messageID: UUID(), permissionMode: .dangerFullAccess)
        let context = ForegroundInteractions(owner: .init(space: .work, sessionID: run.sessionID, runID: run.id.value),
                                             desktopEnabled: true)
        run.interactions = context
        model.beginRun(run)
        defer {
            model.runState.finish(run)
            ChatRunRegistry.shared.remove(runID: run.id)
        }
        let (ready, signal) = AsyncStream.makeStream(of: Void.self)
        let pending = Task {
            try await InteractionDeadline.run(.seconds(5), lease: context.run) {
                signal.yield()
                signal.finish()
                try await Task.sleep(for: .seconds(20))
            }
        }
        for await _ in ready { break }
        ChatRunRegistry.shared.revokeDesktop(in: .personal)
        #expect(context.run.active)
        ChatRunRegistry.shared.revokeDesktop(in: .work)
        await #expect(throws: InteractionError.expired) { try await pending.value }
        #expect(!context.run.active && run.interactionAccessRevoked && run.interactions == nil)
    }

    private func lease() -> InteractionRun {
        .init(owner: .init(space: .work, sessionID: UUID(), runID: UUID()))
    }
    private func observation(window: UInt32 = 42, focused: Bool = false) throws -> ComputerObservation {
        let rect = CGRect(x: -1200, y: -100, width: 800, height: 400)
        let target = ComputerWindow(bundle: "org.example.Editor", pid: 32, window: window, launch: 4,
                                    bounds: rect, title: "Draft", topology: "left")
        var tree = InteractionTree()
        tree.append(.init(id: 2, role: "AXTextField", title: "Subject", identifier: "subject", enabled: true,
                          bounds: CGRect(x: -950, y: -40, width: 160, height: 50), depth: 1, focused: focused), in: rect)
        return try .init(target: target, tree: tree, displays: [9])
    }
    private func json(_ o: ComputerObservation, _ actions: String) -> String {
        #"{"observation_id":"\#(o.observation_id)","actions":[\#(actions)]}"#
    }

    @Test func settingsPaneFence() throws {
        let settings = ComputerSettingsPlan.bundle
        #expect(ComputerFence.mayResolve(bundle: settings))
        #expect(!ComputerFence.mayResolve(bundle: settings + ".fake"))
        for title in ["Wallpaper", "墙纸", "桌布", "Appearance", "Sound", "显示器"] {
            #expect(ComputerFence.allows(bundle: settings, title: title))
        }
        for title in ["", "System Settings", "隐私与安全性", "Privacy & Security", "Wallpaper — Passwords", "Apple Account", "Touch ID"] {
            #expect(!ComputerFence.allows(bundle: settings, title: title))
        }
        for invalid in [#"{"pane":"privacy"}"#, #"{"pane":"wallpaper?Privacy"}"#,
                        #"{"pane":"sound","wallpaper":"Sonoma.heic"}"#, #"{"pane":"wallpaper","wallpaper":"../Sonoma.heic"}"#,
                        #"{"pane":"wallpaper","url":"x-apple.systempreferences:security"}"#, #"{"pane":"wallpaper","wallpaper":null}"#] {
            #expect(throws: InteractionError.deniedTarget) { try ComputerSettingsPlan.parse(invalid) }
        }
        #expect(try ComputerSettingsPlan.parse(#"{"pane":"wallpaper"}"#).pane.extensionID == "com.apple.Wallpaper-Settings.extension")
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let window = ComputerWindow(bundle: settings, pid: 3, window: 1, launch: 1, bounds: rect, title: "墙纸", topology: "A")
        var tree = InteractionTree()
        tree.append(.init(id: 1, role: "AXButton", title: "Privacy & Security", identifier: "", enabled: true,
                          bounds: rect, depth: 1), in: rect)
        let o = try ComputerObservation(target: window, tree: tree)
        for action in [#"{"kind":"click","x":40,"y":30}"#, #"{"kind":"click","element_id":1}"#,
                       #"{"kind":"shortcut","key":"f","modifiers":["command"]}"#] {
            #expect(throws: InteractionError.deniedTarget) { try ComputerPlan.parse(json(o, action), for: .act, observation: o) }
        }
    }

    @MainActor private final class SettingsFixture: ComputerSettingsAdapter {
        nonisolated let target = OSAllocatedUnfairLock(initialState: SettingsDisplay(id: 9, topology: "fixture"))
        nonisolated func display() throws -> SettingsDisplay { target.withLock { $0 } }
        var visible = true
        var opens = 0, applies = 0
        var current: String?
        var afterOpen: (() -> Void)?
        func open(_ pane: ComputerSettingsPlan.Pane) async -> pid_t { opens += 1; afterOpen?(); return 42 }
        func settingsVisible(pid: pid_t) -> Bool { visible && pid == 42 }
        func matches(_ image: String, on display: SettingsDisplay) -> Bool { current == image }
        func apply(_ image: String, on display: SettingsDisplay) { applies += 1; current = image }
    }

    @MainActor @Test func settingsApprovalAndReadback() async throws {
        let fixture = SettingsFixture(), owner = lease().owner
        let context = ForegroundInteractions(owner: owner, desktopEnabled: true, isCurrent: { true })
        let tool = ComputerSettingsTool(context: context, adapter: fixture)
        let args = #"{"pane":"wallpaper","wallpaper":"Sonoma.heic"}"#
        let call = ToolArtifactCapture(store: nil, origin: .init(space: .work, sessionID: owner.sessionID,
            runID: owner.runID, workspaceID: nil, operationID: "settings", tool: tool.definition.name))
        let key = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
        #expect(tool.approvalRoute(argumentsJSON: args) == .manualOnly)
        for mode in [PermissionMode.readOnly, .workspaceWrite] {
            let verdict = PermissionPolicy(mode: mode, fileAreaPolicy: nil).assess(toolName: tool.definition.name,
                permissionClass: tool.permissionClass, argumentsJSON: args, skillWorkspace: nil)
            guard case .deny = verdict else { Issue.record("Settings escaped desktop access mode"); continue }
        }
        #expect(tool.requiresHardConfirmation(argumentsJSON: args))
        #expect(tool.hardConfirmationReason(argumentsJSON: args) == .desktopInteraction)
        #expect(tool.approvalPresentation(argumentsJSON: args)?.interaction?.actions == ["Sonoma.heic · #9"])
        _ = try JSONSerialization.jsonObject(with: Data(tool.definition.parametersSchemaJSON.utf8))
        try await ToolArtifactCapture.$current.withValue(call) {
            await #expect(throws: ComputerDiagnostic(.authorizationChanged, stage: .authorization)) {
                try await tool.execute(argumentsJSON: #"{"pane":"sound"}"#, authorizationKey: key)
            }
            fixture.target.withLock { $0 = .init(id: 9, topology: "different") }
            await #expect(throws: ComputerDiagnostic(.authorizationChanged, stage: .authorization)) {
                try await tool.execute(argumentsJSON: args, authorizationKey: key)
            }
            fixture.target.withLock { $0 = .init(id: 9, topology: "fixture") }
            #expect(fixture.opens == 0)
            let result = try await tool.execute(argumentsJSON: args, authorizationKey: key)
            #expect(result.contains(#""wallpaper_status":"verified""#))
            #expect(result.contains(#""pane_status":"dispatched""#))
            await #expect(throws: ComputerDiagnostic(.authorizationChanged, stage: .authorization)) {
                try await tool.execute(argumentsJSON: args, authorizationKey: key)
            }
            #expect(fixture.opens == 1 && fixture.applies == 1)
            let open = #"{"pane":"sound"}"#
            let openKey = try #require(tool.executionAuthorizationKey(argumentsJSON: open))
            let opened = try await tool.execute(argumentsJSON: open, authorizationKey: openKey)
            #expect(!opened.contains("wallpaper_status") && fixture.applies == 1)
            fixture.current = nil
            fixture.afterOpen = { context.revoke() }
            let fresh = try #require(tool.executionAuthorizationKey(argumentsJSON: args))
            await #expect(throws: (any Error).self) { try await tool.execute(argumentsJSON: args, authorizationKey: fresh) }
            #expect(fixture.applies == 1 && fixture.current == nil)
        }
    }

    @Test func retinaAndNegativeDisplayCoordinates() throws {
        let logical = CGRect(x: -1500, y: -600, width: 800, height: 600)
        let frame = try InteractionFrame(bounds: logical, width: 1600, height: 1200)
        #expect(try frame.point(x: 200, y: 100) == CGPoint(x: -1400, y: -550))
        #expect(try frame.pixels(for: .init(x: -1400, y: -550, width: 4.5, height: 5.5)) == CGRect(x: 200, y: 100, width: 9, height: 11))
        #expect(InteractionFrame.appKitRect(logical, primaryHeight: 900).minY == 900)
        #expect(throws: InteractionError.invalidCoordinates) { try frame.point(x: 1600, y: 0) }
        #expect(throws: InteractionError.invalidCoordinates) { try frame.point(x: .nan, y: 0) }
        #expect(throws: InteractionError.invalidCoordinates) { try frame.pixels(for: .init(x: -1501, y: 0, width: 1, height: 1)) }
    }

    @Test func clippingAndPermissionPreflight() throws {
        var tree = InteractionTree()
        let area = CGRect(x: 0, y: 0, width: 60, height: 60)
        for i in 0...InteractionLimits.nodes {
            tree.append(.init(id: i, role: "AXButton", title: "OK", identifier: "", enabled: true, bounds: area, depth: 1), in: area)
        }
        #expect(tree.nodes.count == InteractionLimits.nodes && tree.truncated)
        var deep = InteractionTree()
        let over = InteractionNode(id: 1, role: "AXButton", title: String(repeating: "a", count: 900), identifier: "",
                                   enabled: true, bounds: area, depth: InteractionLimits.depth + 1)
        #expect(over.title.count == InteractionLimits.label)
        let accepted = deep.append(over, in: area)
        #expect(!accepted && deep.truncated)
        let denied = ComputerPermissions(accessibility: false, recording: false, monitoring: false)
        #expect(throws: InteractionError.missingAccessibility) { try denied.require(.observe) }
        let ax = ComputerPermissions(accessibility: true, recording: false, monitoring: false)
        try ax.require(.observe)
        #expect(throws: InteractionError.missingScreenRecording) { try ax.require(.screenshot) }
        #expect(throws: InteractionError.missingInputMonitoring) { try ax.require(.act) }
        for target in ["com.apple.systempreferences","com.apple.keychainaccess","com.agroom.app","com.1password.1password","com.bitwarden.desktop"] {
            #expect(!ComputerFence.allows(bundle: target))
        }
    }

    @Test func plansAreStrictAndCannotBeReplayed() throws {
        let old = try observation(), fresh = try observation()
        let click = json(old, #"{"kind":"click","element_id":2}"#)
        let plan = try ComputerPlan.parse(click, for: .act, observation: old)
        #expect(plan.approval(.act, observation: old).risk == .change)
        #expect(throws: InteractionError.staleObservation) { try ComputerPlan.parse(click, for: .act, observation: fresh) }
        for bad in [#"{"kind":"click","x":0,"y":0}"#, #"{"kind":"click","x":-600,"y":0,"element_id":2}"#,
                    #"{"kind":"text","element_id":2,"text":"X\n"}"#, #"{"kind":"activate"},{"kind":"activate"}"#,
                    #"{"kind":"shortcut","key":"foo"}"#, #"{"kind":"drag","x":-600,"y":0,"to_x":999,"to_y":0}"#,
                    #"{"kind":"click","element_id":2,"script":"bad"}"#] {
            #expect(throws: (any Error).self) { try ComputerPlan.parse(json(old, bad), for: .act, observation: old) }
        }
        let session = ComputerSession()
        session.replace(old)
        #expect(try session.take(old.observation_id).observation_id == old.observation_id)
        #expect(throws: InteractionError.staleObservation) { try session.take(old.observation_id) }
    }

    @Test func backgroundRoutingIsExplicitAndBoundToApproval() throws {
        let context = ForegroundInteractions(owner: lease().owner, desktopEnabled: true)
        defer { context.revoke() }
        let o = try observation()
        context.desktop.replace(o)
        let tool = ComputerTool(kind: .act, context: context)
        let click = json(o, #"{"kind":"click","element_id":2}"#)
        let takeover = json(o, #"{"kind":"click","element_id":2,"mode":"foreground"}"#)
        let set = json(o, #"{"kind":"setValue","element_id":2,"text":"new"}"#)
        try tool.validateArguments(argumentsJSON: set)
        #expect(tool.approvalPresentation(argumentsJSON: set)?.interaction?.irreversible == false)
        #expect(tool.approvalPresentation(argumentsJSON: click)?.interaction?.desktopMode == .background)
        #expect(tool.approvalPresentation(argumentsJSON: takeover)?.interaction?.desktopMode == .foreground)
        let first = try #require(tool.executionAuthorizationKey(argumentsJSON: click))
        let second = try #require(tool.executionAuthorizationKey(argumentsJSON: takeover))
        #expect(first != second)
        for bad in [#"{"kind":"activate"}"#, #"{"kind":"shortcut","key":"return"}"#,
                    #"{"kind":"click","x":-600,"y":0}"#, #"{"kind":"focus","element_id":2}"#,
                    #"{"kind":"setValue","mode":"foreground","element_id":2,"text":"new"}"#,
                    #"{"kind":"focus","mode":"foreground","element_id":2},{"kind":"text","element_id":2,"text":"new"}"#] {
            #expect(tool.executionAuthorizationKey(argumentsJSON: json(o, bad)) == nil)
        }
    }

    @MainActor @Test func previewIsBoundToObservationAndClipsOutsidePoints() throws {
        let obs = try observation(), run = lease(), preview = ComputerPreview()
        let id = obs.observation_id, p = CGPoint(x: -900, y: -20)
        preview.observe(id: id, target: "fixture", bounds: obs.target.bounds, controls: [], run: run)
        preview.mark(id: UUID(), at: p, action: "click", run: run)
        #expect(preview.snapshot?.point == nil)
        preview.mark(id: id, at: p, action: "click", run: run)
        #expect(preview.snapshot?.point == p)
        preview.mark(id: id, at: .zero, action: "click", run: run)
        #expect(preview.snapshot?.point == nil)
        run.revoke()
        preview.clear()
        preview.observe(id: id, target: "fixture", bounds: obs.target.bounds, controls: [], run: run)
        #expect(preview.snapshot == nil)
    }

    @Test func manualApprovalAndCapabilityGates() throws {
        let ctx = ForegroundInteractions(owner: lease().owner, desktopEnabled: true)
        defer { ctx.revoke() }
        let observed = try observation()
        ctx.desktop.replace(observed)
        let tool = ComputerTool(kind: .act, context: ctx)
        let args = json(observed, #"{"kind":"click","element_id":2}"#)
        let name = tool.definition.name
        let call = ToolCallRaw(id: "a", name: name, argumentsJSON: args)
        for mode in [PermissionMode.readOnly, .workspaceWrite] {
            let policy = PermissionPolicy(mode: mode, fileAreaPolicy: nil)
            guard case .deny = policy.assess(toolName: name, permissionClass: .readOnly, argumentsJSON: args, skillWorkspace: nil)
            else { Issue.record("Desktop access escaped the mode ceiling"); continue }
        }
        let approval = DispatcherEngine.confirmationRequirement(call, toolsByName: [name: tool],
            authorizedKeys: [name], permissionPolicy: .init(mode: .dangerFullAccess, fileAreaPolicy: nil))
        #expect(approval?.kind == .normal)
        #expect(approval?.roundKey != nil)
        #expect(approval?.presentation?.interaction?.irreversible == false)
        #expect(tool.approvalRoute(argumentsJSON: args) == .deterministic)
        let dangerCall = ToolCallRaw(id: "danger", name: name,
            argumentsJSON: json(observed, #"{"kind":"shortcut","mode":"foreground","key":"delete","modifiers":["command"]}"#))
        let dangerApproval = DispatcherEngine.confirmationRequirement(dangerCall, toolsByName: [name: tool],
            authorizedKeys: Set([approval?.roundKey].compactMap { $0 }),
            permissionPolicy: .init(mode: .dangerFullAccess, fileAreaPolicy: nil))
        #expect(dangerApproval?.kind == .hard)
        #expect(dangerApproval?.roundKey == nil)
        #expect(dangerApproval?.presentation?.interaction?.irreversible == true)
        #expect(tool.approvalRoute(argumentsJSON: dangerCall.argumentsJSON) == .manualOnly)
        for role in [RuntimeProfile.Role.daemon,.scheduled,.team,.delegate] {
            let profile = RuntimeProfile(role, host: .foregroundApp)
            #expect(!profile.permits(name, resource: nil))
            #expect(!profile.permits("browser_open", resource: nil))
        }
        let digest = tool.executionAuthorizationKey(argumentsJSON: args)
        ctx.desktop.replace(try observation())
        #expect(digest != nil && tool.executionAuthorizationKey(argumentsJSON: args) == nil)
        ctx.revoke()
        #expect(ctx.desktop.snapshot == nil)
    }

    actor Mock: ComputerAdapter {
        private var current: ComputerObservation
        let focused: ComputerObservation
        private(set) var calls: [ComputerAction.Kind] = []
        let loseAccessibilityAfterFocus: Bool
        init(_ current: ComputerObservation, focused: ComputerObservation, loseAccessibilityAfterFocus: Bool = false) {
            self.current = current
            self.focused = focused
            self.loseAccessibilityAfterFocus = loseAccessibilityAfterFocus
        }
        func observe(_ target: ComputerTarget) throws -> ComputerObservation {
            let granted = !loseAccessibilityAfterFocus || calls.isEmpty
            try ComputerPermissions(accessibility: granted, recording: true, monitoring: true).require(.observe)
            return current
        }
        func perform(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) throws {
            try run.check()
            calls.append(action.kind)
            if action.kind == .focus { current = focused }
        }
    }

    @Test func mockSequenceStopsOnChangedWindow() async throws {
        let a = try observation(), b = try observation(window: 43), focused = try observation(focused: true)
        let args = json(a, #"{"kind":"focus","mode":"foreground","element_id":2},{"kind":"text","mode":"foreground","element_id":2,"text":"hello"}"#)
        let plan = try ComputerPlan.parse(args, for: .act, observation: a)
        let rejected = Mock(b, focused: b)
        await #expect(throws: ComputerDiagnostic(.observationChanged, stage: .beforeAction)) {
            try await ComputerExecution.execute(plan, approved: a, run: lease(), adapter: rejected)
        }
        #expect(await rejected.calls.isEmpty)
        let revoked = Mock(a, focused: focused, loseAccessibilityAfterFocus: true)
        let interrupted = try await ComputerExecution.execute(plan, approved: a, run: lease(), adapter: revoked)
        #expect(interrupted.status == .uncertain && !interrupted.retry_automatically)
        #expect(interrupted.error == InteractionError.missingAccessibility.rawValue)
        #expect(await revoked.calls == [.focus])
        let changed = Mock(a, focused: b)
        let uncertain = try await ComputerExecution.execute(plan, approved: a, run: lease(), adapter: changed)
        #expect(uncertain.status == .uncertain)
        #expect(await changed.calls == [.focus])
        let adapter = Mock(a, focused: focused)
        let receipt = try await ComputerExecution.execute(plan, approved: a, run: lease(), adapter: adapter)
        #expect(receipt.status == .dispatched && receipt.completed == 2)
        #expect(await adapter.calls == [.focus,.text])
    }

    @Test func deadlineCancellationAndReentrantCleanup() async throws {
        let run = lease()
        try run.consume(InteractionLimits.steps)
        #expect(throws: InteractionError.budgetExceeded) { try run.consume() }
        await #expect(throws: InteractionError.timedOut) {
            try await InteractionDeadline.run(.milliseconds(30)) { try await InteractionDeadline.bridge { (_: @Sendable (Result<Int, Error>) -> Void) in } }
        }
        let task = Task {
            try await InteractionDeadline.run(.seconds(20), lease: run) { try await Task.sleep(for: .seconds(20)) }
        }
        let id = UUID()
        run.register(id) { run.unregister(id) }
        run.revoke()
        await #expect(throws: InteractionError.expired) { try await task.value }
        let cancelled = Task { try await InteractionDeadline.run(.seconds(20)) { try await Task.sleep(for: .seconds(20)) } }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func runLifecycleCannotCrossOwnersOrExecuteAfterRevocation() async throws {
        let run = lease(), owner = run.owner
        let call = ToolArtifactCapture(store: nil, origin: .init(space: owner.space, sessionID: owner.sessionID,
            runID: owner.runID, workspaceID: nil, operationID: "call", tool: "browser_read"))
        await #expect(throws: InteractionError.expired) {
            try await run.perform(tool: "browser_read", timeout: .seconds(1)) { 1 }
        }
        try await ToolArtifactCapture.$current.withValue(call) {
            let phase = try await run.perform(tool: "browser_read", timeout: .seconds(1)) { run.phase }
            #expect(phase == .executing("browser_read"))
            #expect(run.phase == .ready)
            run.revoke()
            #expect(run.phase == .revoked)
            await #expect(throws: InteractionError.expired) {
                try await run.perform(tool: "browser_read", timeout: .seconds(1)) { 1 }
            }
        }
    }

    @Test func boundedPrivateImagesAndOneRequestLifetime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = lease(), files = SpaceTemporaryImages(root: root)
        let images = InteractionImages(run: run, files: files)
        let ctx = try #require(CGContext(data: nil, width: 1800, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 900, height: 30)
        let capture = InteractionCapture(image: try #require(ctx.makeImage()), bounds: bounds, masks: [bounds], sourceScale: 2)
        for i in 0..<55 {
            let target = "target\(i)"
            let result = try await images.process(capture, tool: "computer_screenshot", target: target, observation: UUID())
            #expect(result.receipt.frame.width == InteractionLimits.longEdge)
            #expect(result.receipt.bytes <= InteractionLimits.imageBytes && result.data != nil)
            let duplicate = try await images.process(capture, tool: "computer_screenshot", target: target, observation: UUID())
            #expect(duplicate.data == nil && duplicate.receipt.unchanged)
            let usage = await images.usage
            #expect(usage.entries <= InteractionLimits.cacheEntries && usage.bytes <= InteractionLimits.cacheBytes)
        }
        let path = root.appendingPathComponent("agroom-computer-work")
        let names = try FileManager.default.contentsOfDirectory(atPath: path.path)
        #expect(names.count == InteractionLimits.cacheEntries)
        files.discardOrphanFrames(space: .personal)
        #expect(try FileManager.default.contentsOfDirectory(atPath: path.path).count == names.count)
        await images.clear()
        #expect(try FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty)
        let owner = run.owner
        let call = ToolArtifactCapture(store: nil, origin: .init(space: .work, sessionID: owner.sessionID,
            runID: owner.runID, workspaceID: nil, operationID: "shot", tool: "computer_screenshot"))
        try ToolArtifactCapture.$current.withValue(call) {
            try InteractionOutput.emit(Data([1,2]), mime: "image/jpeg", owner: owner, tool: "computer_screenshot")
            #expect(throws: InteractionError.expired) {
                try InteractionOutput.requireCall("computer_screenshot", owner: self.lease().owner)
            }
        }
        #expect(call.modelImages.count == 1)
        let snapshot = EngineMessageSnapshot(message: .init(role: .toolResult, text: "", images: call.modelImages))
        #expect(snapshot.images.isEmpty)
    }

    @MainActor private final class MockPage: BrowserPageAdapter {
        var revision = 1
        var changeDuringCapture = false
        func evaluate(_ view: WKWebView, script: String, world: WKContentWorld) async throws -> String? {
            if script == BrowserStability.probe { return String(revision) }
            guard script == BrowserStability.privacy else { throw InteractionError.unavailable }
            return #"{"viewport":[[0,0],[160,90]],"masks":[[[20,10],[90,14]]],"revision":\#(revision)}"#
        }
        func capture(_ view: WKWebView, rect: CGRect, scale: Double) async throws -> CGImage {
            if changeDuringCapture { revision += 1 }
            let context = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            return try #require(context.makeImage())
        }
    }

    @MainActor @Test func browserCaptureUsesTheMatchingCallAndRejectsLateChanges() async throws {
        _ = NSApplication.shared
        let adapter = MockPage()
        let service = BrowserService(space: .work, dataStore: .nonPersistent(), adapter: adapter)
        let tab = service.addTab()
        let owner = lease().owner
        let context = ForegroundInteractions(owner: owner, desktopEnabled: false)
        defer { context.revoke(); service.closeTab(tab) }
        func call() -> ToolArtifactCapture {
            ToolArtifactCapture(store: nil, origin: .init(space: .work, sessionID: owner.sessionID,
                runID: owner.runID, workspaceID: nil, operationID: UUID().uuidString, tool: "browser_screenshot"))
        }
        func take(_ output: ToolArtifactCapture) async throws -> String {
            try await ToolArtifactCapture.$current.withValue(output) {
                try await ForegroundInteractions.$current.withValue(context) { try await service.screenshot(tabId: tab.id) }
            }
        }
        ForegroundInteractions.$current.withValue(context) { tab.recordRead(revision: 1) }
        let first = call(), second = call(), changed = call()
        let receipt = try await take(first)
        #expect(receipt.contains("untrusted") && receipt.contains(#""masked":1"#))
        #expect(!receipt.contains(".jpg") && !receipt.contains("/tmp"))
        #expect(first.modelImages.count == 1 && first.modelImages.first?.mimeType == "image/jpeg")
        let encoded = try #require(first.modelImages.first?.data)
        let source = try #require(CGImageSourceCreateWithData(encoded as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        func intensity(x: Int, y: Int) throws -> UInt8 {
            let sample = try #require(decoded.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            let pixel = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return try #require(pixel.data).load(as: UInt8.self)
        }
        #expect(try intensity(x: 60, y: 30) < 10)
        #expect(try intensity(x: 60, y: 150) > 240)
        #expect(try await take(second).contains(#""unchanged":true"#))
        #expect(second.modelImages.isEmpty)
        adapter.changeDuringCapture = true
        await #expect(throws: InteractionError.changedTarget) { try await take(changed) }
        #expect(changed.modelImages.isEmpty)
        context.revoke()
        context.desktop.replace(try observation())
        #expect(context.desktop.snapshot == nil)
    }

    @MainActor @Test func approvalLayoutInBothDirections() throws {
        _ = NSApplication.shared
        let observed = try observation()
        let json = json(observed, #"{"kind":"click","element_id":2}"#)
        let plan = try ComputerPlan.parse(json, for: .act, observation: observed)
        let approval = plan.approval(.act, observation: observed)
        let pending = PendingConfirmation(messageId: UUID(), toolName: "computer_act", argumentsDisplay: json)
        let previous = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = previous }
        for language in AppLanguage.allCases where language != .system {
            LanguageManager.shared.currentLanguage = language
            let direction = LanguageManager.shared.layoutDirection
            #expect(direction == (language == .arabic ? LayoutDirection.rightToLeft : .leftToRight))
            #expect(L.string("computer.title") != "computer.title")
            let hosted = NSHostingView(rootView: ComputerApprovalCard(pending: pending, approval: approval, onDecision: { _ in })
                .environment(\.layoutDirection, direction).frame(width: 430))
            hosted.layoutSubtreeIfNeeded()
            #expect(hosted.fittingSize.width == 430)
            #expect(hosted.fittingSize.height > 80 && hosted.fittingSize.height < 900)
        }
    }
}
