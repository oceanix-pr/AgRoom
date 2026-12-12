import AgRoomCore
import AppKit

/// Only process identifiers and short-lived tickets are global. No space data is retained.
@MainActor
enum ComputerCoordination {
    private struct Claim { let pid: Int32; let foreground: Bool; let owner: UUID? }
    private static var claims: [UUID: Claim] = [:]
    static func acquire(pid: Int32, foreground: Bool, owner: UUID? = nil) throws -> UUID {
        guard !claims.values.contains(where: { (owner == nil || $0.owner != owner) && (foreground || $0.foreground || $0.pid == pid) }) else {
            throw InteractionError.busy
        }
        let id = UUID()
        claims[id] = Claim(pid: pid, foreground: foreground, owner: owner)
        return id
    }
    static func perform<T: Sendable>(pid: Int32, foreground: Bool, owner: UUID,
        body: @Sendable () async throws -> T) async throws -> T {
        let ticket = try acquire(pid: pid, foreground: foreground, owner: owner)
        defer { release(ticket) }
        return try await body()
    }
    static func release(_ id: UUID) { claims[id] = nil }
    static var activeCount: Int { claims.count }
}

/// Notifications continue between actions and while the model is thinking.
/// It observes activation/deactivation only and stores no user's input.
@MainActor
final class ComputerTargetWatch {
    private var observer: NSObjectProtocol?
    private var deactivationObserver: NSObjectProtocol?
    private weak var run: InteractionRun?
    private var target: Int32?
    private var allowActivation = false
    private var registration: UUID?
    nonisolated init() {}

    func observe(_ pid: Int32, context: ForegroundInteractions) {
        guard target != pid || run !== context.run else { return }
        stop()
        target = pid
        run = context.run
        let id = UUID()
        registration = id
        context.run.register(id) { [weak self] in Task { @MainActor in self?.stop() } }
        deactivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self, weak context] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let context else { return }
                self.targetDeactivated(pid, context: context)
            }
        }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self, weak context] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, !self.allowActivation, let context,
                      context.run.active,
                      pid == self.target else { return }
                context.pauseControl()
            }
        }
    }
    func targetDeactivated(_ pid: Int32?, context: ForegroundInteractions) {
        guard context.run.active, context.run.isPaused, pid == target else { return }
        context.preview.setPhase("resumable")
    }
    func permitForeground(_ allowed: Bool) { allowActivation = allowed }
    func stop() {
        if let deactivationObserver { NSWorkspace.shared.notificationCenter.removeObserver(deactivationObserver) }
        deactivationObserver = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        if let registration { run?.unregister(registration) }
        observer = nil; registration = nil; target = nil; run = nil; allowActivation = false
    }
}
