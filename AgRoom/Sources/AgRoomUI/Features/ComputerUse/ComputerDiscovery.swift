import AgRoomCore
import AppKit
import ApplicationServices

enum ComputerDiscovery {
    struct Process: Sendable {
        let bundle: String
        let pid: Int32
        let launch: TimeInterval
        let active: Bool
        let frontmostPID: Int32?
    }

    /// AppKit objects never cross the main-actor boundary. A known PID must not
    /// fall back to a replacement instance with the same bundle identifier.
    @MainActor static func application(_ target: ComputerTarget) throws -> Process {
        let app: NSRunningApplication
        if let pid = target.pid {
            guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else {
                throw ComputerDiagnostic(.applicationNotRunning, stage: .applicationLookup, candidates: 0)
            }
            app = running
        } else {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundle)
                .filter { !$0.isTerminated && $0.processIdentifier != getpid() }
            guard !apps.isEmpty else {
                throw ComputerDiagnostic(.applicationNotRunning, stage: .applicationLookup, candidates: 0)
            }
            guard apps.count == 1, let running = apps.first else {
                throw ComputerDiagnostic(.ambiguousApplication, stage: .applicationLookup, candidates: apps.count)
            }
            app = running
        }
        guard app.processIdentifier != getpid(), let bundle = app.bundleIdentifier, let launch = app.launchDate else {
            throw ComputerDiagnostic(.applicationIdentityChanged, stage: .applicationLookup)
        }
        if target.bundle == ComputerSettingsPlan.bundle, !SystemSettingsAdapter.isSystemApp(app.bundleURL) {
            throw InteractionError.deniedTarget
        }
        let process = Process(bundle: bundle, pid: app.processIdentifier, launch: launch.timeIntervalSince1970,
                              active: app.isActive, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        try validate(process, for: target)
        return process
    }

    static func validate(_ process: Process, for target: ComputerTarget) throws {
        guard process.bundle == target.bundle,
              target.pid == nil || target.pid == process.pid,
              target.launch == nil || target.launch == process.launch else {
            throw ComputerDiagnostic(.applicationIdentityChanged, stage: .applicationLookup)
        }
    }

    @MainActor static func activate(_ target: ComputerTarget, run: InteractionRun, explicit: Bool) throws -> Bool {
        let process = try application(target)
        guard let app = NSRunningApplication(processIdentifier: process.pid), !app.isTerminated else {
            throw ComputerDiagnostic(.applicationNotRunning, stage: .applicationLookup, candidates: 0)
        }
        guard explicit || process.active || process.frontmostPID == getpid() else {
            throw ComputerDiagnostic(.focusChanged, stage: .beforeAction)
        }
        try run.check()
        ComputerExecution.markDispatched()
        return app.activate(options: [])
    }
    struct Application: Encodable, Sendable { let bundle_id: String; let name: String }
    @MainActor static func applications(query: String) -> [Application] {
        let exactBundle = ComputerFence.allows(bundle: query)
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard let bundle = app.bundleIdentifier, !app.isTerminated,
                  ComputerFence.allows(bundle: bundle, host: Bundle.main.bundleIdentifier),
                  (exactBundle ? bundle == query : (bundle.localizedCaseInsensitiveContains(query) || (app.localizedName ?? "").localizedCaseInsensitiveContains(query)))
            else { return nil }
            return Application(bundle_id: bundle, name: app.localizedName ?? bundle)
        }.prefix(32).map { $0 }
    }
}

extension ComputerAccessibility {
    func listWindows(bundle: String) async throws -> [ComputerWindow] {
        guard AXIsProcessTrusted(), ComputerFence.mayResolve(bundle: bundle, host: Bundle.main.bundleIdentifier) else {
            throw InteractionError.deniedTarget
        }
        let app = try await ComputerDiscovery.application(.init(bundle: bundle, window: nil))
        try Task.checkCancellation()
        let ax = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(ax, InteractionLimits.axTimeout)
        var count: CFIndex = 0
        guard AXUIElementGetAttributeValueCount(ax, "AXWindows" as CFString, &count) == .success,
              count >= 0, count <= 64 else { throw InteractionError.unavailable }
        if count == 0 { return [] }
        var raw: CFArray?
        guard AXUIElementCopyAttributeValues(ax, "AXWindows" as CFString, 0, count, &raw) == .success,
              let windows = raw as? [AXUIElement] else { throw InteractionError.unavailable }
        let rows = try Self.visibleWindows(), topology = try Self.topology().digest
        return try windows.compactMap { window in
            try Task.checkCancellation()
            AXUIElementSetMessagingTimeout(window, InteractionLimits.axTimeout)
            guard bool(window, "AXMinimized") != true, !secure(window), let rect = bounds(window),
                  ComputerFence.allows(bundle: bundle, title: string(window, "AXTitle")),
                  !["AXDialog", "AXSheet", "AXSystemDialog"].contains(string(window, "AXSubrole")),
                  let match = try? Self.matchWindow(pid: app.pid, bounds: rect, pinned: nil, rows: rows) else { return nil }
            return ComputerWindow(bundle: bundle, pid: app.pid, window: match.id,
                launch: app.launch, bounds: rect, title: string(window, "AXTitle"), topology: topology)
        }
    }
}
