import AgRoomCore
import AppKit

struct ComputerLaunchReceipt: Encodable, Sendable {
    let bundle_id: String
    let pid: pid_t
    let launch_status: String
    let visible_window: Bool?
    let next_action = "Call computer_observe with this bundle_id. Launching does not prove that a window is ready or a task is complete."
    let retry_automatically = false
}

protocol ComputerApplicationAdapter: Sendable {
    @MainActor func open(bundle: String, check: @escaping @MainActor @Sendable () throws -> Void) async throws -> ComputerLaunchReceipt
}

/// Launch Services resolves an installed bundle. No model-supplied paths, URLs, arguments or environment.
struct SystemComputerApplication: ComputerApplicationAdapter {
    @MainActor func open(bundle: String, check: @escaping @MainActor @Sendable () throws -> Void) async throws -> ComputerLaunchReceipt {
        try check()
        guard ComputerFence.allows(bundle: bundle, host: Bundle.main.bundleIdentifier) else { throw InteractionError.deniedTarget }
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: bundle)?.resolvingSymlinksInPath(),
              Bundle(url: url)?.bundleIdentifier == bundle else {
            throw ComputerDiagnostic(.applicationNotInstalled, stage: .applicationLookup, error: .unavailable)
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter { !$0.isTerminated }
        guard running.count <= 1 else {
            throw ComputerDiagnostic(.ambiguousApplication, stage: .applicationLookup, candidates: running.count)
        }
        if let app = running.first, app.bundleURL?.resolvingSymlinksInPath() != url || app.processIdentifier == getpid() {
            throw ComputerDiagnostic(.applicationIdentityChanged, stage: .applicationLookup)
        }
        if let app = running.first {
            try check()
            let visible = (try? ComputerAccessibility.visibleWindows())?.contains { $0.pid == app.processIdentifier && $0.layer == 0 }
            return .init(bundle_id: bundle, pid: app.processIdentifier, launch_status: "already_running", visible_window: visible)
        }
        let hostWasFrontmost = NSRunningApplication.current.isActive
            || workspace.frontmostApplication?.processIdentifier == getpid()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        try check()
        let app: NSRunningApplication
        do { app = try await workspace.openApplication(at: url, configuration: configuration) }
        catch is CancellationError { throw CancellationError() }
        catch {
            throw ComputerDiagnostic(.applicationLaunchFailed, stage: .applicationLaunch, error: .unavailable,
                                     systemError: (error as NSError).code)
        }
        try check()
        guard !app.isTerminated, app.bundleIdentifier == bundle, app.bundleURL?.resolvingSymlinksInPath() == url else {
            throw ComputerDiagnostic(.applicationIdentityChanged, stage: .applicationLaunch)
        }
        // Give a newly launched or reopened app bounded time to create its window.
        // Query failure remains unknown, rather than asserting that no window exists.
        let deadline = ContinuousClock.now + .seconds(InteractionLimits.settleSeconds)
        var visible: Bool?
        repeat {
            try check()
            guard !app.isTerminated else { throw ComputerDiagnostic(.applicationNotRunning, stage: .applicationLaunch) }
            // Some macOS apps ignore configuration.activates = false during launch.
            // If AgRoom was frontmost and the newly launched app stole focus, return focus to AgRoom.
            if hostWasFrontmost, app.isActive {
                NSRunningApplication.current.activate(options: [])
            }
            visible = (try? ComputerAccessibility.visibleWindows()).map { rows in
                rows.contains { $0.pid == app.processIdentifier && $0.layer == 0 }
            }
            if visible != false || ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: InteractionLimits.probe)
        } while true
        if hostWasFrontmost, app.isActive {
            NSRunningApplication.current.activate(options: [])
        }
        return .init(bundle_id: bundle, pid: app.processIdentifier,
                     launch_status: "launched",
                     visible_window: visible)
    }
}
