import AgRoomCore
import AppKit
import os

struct SettingsDisplay: Equatable, Sendable {
    let id: CGDirectDisplayID
    let topology: String
}

/// No arbitrary URL, file path, keyboard input or access to the content of another pane.
protocol ComputerSettingsAdapter: Sendable {
    func display() throws -> SettingsDisplay
    @MainActor func open(_ pane: ComputerSettingsPlan.Pane) async throws -> pid_t
    @MainActor func settingsVisible(pid: pid_t) -> Bool
    @MainActor func matches(_ image: String, on display: SettingsDisplay) throws -> Bool
    @MainActor func apply(_ image: String, on display: SettingsDisplay) throws
}

struct SystemSettingsAdapter: ComputerSettingsAdapter {
    static func isSystemApp(_ url: URL?) -> Bool {
        url?.standardizedFileURL.path == "/System/Applications/System Settings.app"
    }

    func display() throws -> SettingsDisplay {
        let topology = try ComputerAccessibility.topology()
        let id = CGMainDisplayID()
        guard topology.ids.contains(id) else { throw ComputerDiagnostic(.displayTopologyChanged, stage: .displayLookup) }
        return .init(id: id, topology: topology.digest)
    }

    @MainActor func open(_ pane: ComputerSettingsPlan.Pane) async throws -> pid_t {
        let workspace = NSWorkspace.shared
        guard let url = URL(string: "x-apple.systempreferences:" + pane.extensionID),
              let application = workspace.urlForApplication(toOpen: url), Self.isSystemApp(application)
        else { throw InteractionError.unavailable }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try Task.checkCancellation()
        let app: NSRunningApplication
        do { app = try await workspace.open([url], withApplicationAt: application, configuration: configuration) }
        catch { throw InteractionError.unavailable }
        guard Self.isSystemApp(app.bundleURL), app.bundleIdentifier == ComputerSettingsPlan.bundle,
              !app.isTerminated else { throw ComputerDiagnostic(.applicationIdentityChanged, stage: .systemSettings) }
        return app.processIdentifier
    }

    @MainActor func settingsVisible(pid: pid_t) -> Bool {
        // A nonactivating host or an approval panel may retain focus. No event is sent
        // to the frontmost process: only the returned system PID and the pinned screen matter.
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == ComputerSettingsPlan.bundle,
              Self.isSystemApp(app.bundleURL), !app.isHidden, !app.isTerminated else { return false }
        return ComputerAccessibility.windows().contains { $0.pid == pid && $0.layer == 0 }
    }

    @MainActor private func screen(_ expected: SettingsDisplay) throws -> NSScreen {
        guard try display() == expected, let screen = NSScreen.screens.first,
              (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == expected.id
        else { throw ComputerDiagnostic(.displayTopologyChanged, stage: .displayLookup) }
        return screen
    }

    private func builtin(_ name: String) throws -> URL {
        guard ComputerSettingsPlan.builtins.contains(name) else { throw InteractionError.deniedTarget }
        let url = URL(fileURLWithPath: "/System/Library/Desktop Pictures", isDirectory: true).appendingPathComponent(name)
        guard FileManager.default.isReadableFile(atPath: url.path),
              url.resolvingSymlinksInPath().path == url.path else { throw InteractionError.unavailable }
        return url
    }

    @MainActor func matches(_ image: String, on target: SettingsDisplay) throws -> Bool {
        let url = try builtin(image)
        return NSWorkspace.shared.desktopImageURL(for: try screen(target))?.standardizedFileURL.path == url.path
    }

    @MainActor func apply(_ image: String, on target: SettingsDisplay) throws {
        let url = try builtin(image), screen = try screen(target)
        try Task.checkCancellation()
        try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
    }
}

final class ComputerSettingsTool: DispatcherTool {
    private let context: ForegroundInteractions
    private let adapter: any ComputerSettingsAdapter
    private let serial = OSAllocatedUnfairLock(initialState: UInt64(0))
    let requiresConfirmation = true
    let permissionClass: PermissionClass = .externalEffect
    let sideEffectClass: ToolSideEffectClass = .nonIdempotentWrite
    func requiresHardConfirmation(argumentsJSON: String) -> Bool { true }
    func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason { .desktopInteraction }

    init(context: ForegroundInteractions, adapter: any ComputerSettingsAdapter = SystemSettingsAdapter()) {
        self.context = context
        self.adapter = adapter
    }

    let definition = ToolDefinition(name: "computer_settings",
        description: "Open a safe macOS System Settings pane. To also change the primary display wallpaper, use pane wallpaper and supply one built-in wallpaper filename in this same call. No file paths, sensitive settings or arbitrary URLs. Confirm once per call. Only wallpaper_status verified proves the image was applied.",
        parametersSchemaJSON: """
        {"type":"object","additionalProperties":false,"properties":{
          "pane":{"type":"string","enum":\(ComputerSettingsPlan.Pane.allCases.map(\.rawValue))},
          "wallpaper":{"type":"string","enum":\(ComputerSettingsPlan.builtins)}
        },"required":["pane"]}
        """)

    func validateArguments(argumentsJSON: String) throws {
        try context.run.checkDesktop()
        guard context.desktopEnabled else { throw InteractionError.deniedTarget }
        _ = try ComputerSettingsPlan.parse(argumentsJSON)
    }

    private func key(_ json: String, target: SettingsDisplay, nonce: UInt64) -> String {
        InteractionEvidence.hash([context.run.generation.uuidString, definition.name, json,
                                  String(target.id), target.topology, String(nonce)])
    }

    func executionAuthorizationKey(argumentsJSON: String) -> String? {
        guard (try? validateArguments(argumentsJSON: argumentsJSON)) != nil,
              let target = try? adapter.display() else { return nil }
        return key(argumentsJSON, target: target, nonce: serial.withLock { $0 })
    }

    func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? {
        guard let plan = try? ComputerSettingsPlan.parse(argumentsJSON), let target = try? adapter.display() else { return nil }
        let actions = plan.wallpaper.map { ["\($0) · #\(target.id)"] } ?? []
        return InteractionApproval(target: "\(ComputerSettingsPlan.bundle) · \(plan.pane.extensionID)",
            actions: actions, risk: .change, desktopMode: .foreground).presentation(reason: definition.name)
    }

    func execute(argumentsJSON: String) async throws -> String { throw InteractionError.expired }

    func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        try await context.run.perform(tool: definition.name, timeout: InteractionLimits.step) { [self] in
            try validateArguments(argumentsJSON: argumentsJSON)
            let plan = try ComputerSettingsPlan.parse(argumentsJSON)
            let target = try adapter.display()
            let nonce = serial.withLock { $0 }
            guard let authorizationKey, authorizationKey == key(argumentsJSON, target: target, nonce: nonce) else {
                throw ComputerDiagnostic(.authorizationChanged, stage: .authorization)
            }
            serial.withLock { $0 &+= 1 }
            try context.run.consume(plan.wallpaper == nil ? 1 : 2)
            context.desktop.replace(nil)
            return try await ComputerCoordination.perform(pid: 0, foreground: true, owner: context.run.generation) {
                try await dispatch(plan, target: target)
            }
        }
    }

    @MainActor private func dispatch(_ plan: ComputerSettingsPlan, target: SettingsDisplay) async throws -> String {
        func check() throws {
            try context.run.check()
            guard context.isCurrent() else { throw ComputerDiagnostic(.foregroundContextChanged, stage: .systemSettings) }
            guard try adapter.display() == target else { throw ComputerDiagnostic(.displayTopologyChanged, stage: .displayLookup) }
        }
        try check()
        let alreadyApplied = try plan.wallpaper.map { try adapter.matches($0, on: target) } ?? false
        try check()
        let pid = try await adapter.open(plan.pane)
        let deadline = ContinuousClock.now + .seconds(InteractionLimits.settleSeconds)
        var stage = "window_visibility"
        do {
            while !adapter.settingsVisible(pid: pid) {
                try check()
                guard ContinuousClock.now < deadline else { throw InteractionError.noReceipt }
                try await Task.sleep(for: InteractionLimits.probe)
            }
            try check()
            // A visible Settings window only proves activation, not which pane finished loading.
            var receipt = ["pane": plan.pane.rawValue, "pane_status": "dispatched", "application": "visible"]
            if let image = plan.wallpaper {
                if !alreadyApplied {
                    stage = "wallpaper_apply"
                    guard adapter.settingsVisible(pid: pid) else { throw ComputerDiagnostic(.windowNotVisible, stage: .wallpaper) }
                    try check()
                    try adapter.apply(image, on: target)
                }
                stage = "wallpaper_readback"
                while try !adapter.matches(image, on: target) {
                    try check()
                    guard ContinuousClock.now < deadline else { throw InteractionError.noReceipt }
                    try await Task.sleep(for: InteractionLimits.probe)
                }
                try check()
                receipt["wallpaper"] = image
                receipt["wallpaper_status"] = "verified"
                receipt["display_id"] = String(target.id)
                receipt["previously_matched"] = String(alreadyApplied)
            }
            return try InteractionEvidence.json(receipt)
        } catch is CancellationError { throw CancellationError() }
        catch {
            struct Failure: Encodable {
                let status = "uncertain"
                let stage: String
                let error: String
                let diagnostic: ComputerDiagnostic?
                let retry_automatically = false
            }
            let diagnostic = error as? ComputerDiagnostic
            let code = diagnostic?.error ?? (error as? InteractionError ?? .noReceipt).rawValue
            throw ToolExecutionFailure(message: try InteractionEvidence.json(Failure(stage: stage, error: code, diagnostic: diagnostic)))
        }
    }
}
