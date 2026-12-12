import Foundation

/// A deadline must return even when a framework never completes its callback.
/// Detached work must recheck the task and lease immediately before every side effect.
public enum InteractionDeadline {
    public static func run<T: Sendable>(_ limit: Duration, lease: InteractionRun? = nil, allowPaused: Bool = false,
        operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let race = Race<T>()
        let id = UUID()
        return try await withTaskCancellationHandler {
            defer { lease?.unregister(id) }
            return try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                lease?.register(id) { race.resolve(.failure(InteractionError.expired)) }
                let work = Task {
                    do {
                        try Task.checkCancellation()
                        try lease?.check(allowPaused: allowPaused)
                        guard !race.finished else { return }
                        let value = try await operation()
                        try lease?.check(allowPaused: allowPaused)
                        race.resolve(.success(value))
                    } catch { race.resolve(.failure(error)) }
                }
                let timer = Task {
                    do { try await Task.sleep(for: limit) } catch { return }
                    race.resolve(.failure(InteractionError.timedOut))
                }
                race.attach([work, timer])
            }
        } onCancel: { race.resolve(.failure(CancellationError())) }
    }

    /// Cancellation and a late WebKit / ScreenCaptureKit callback may race.
    public static func bridge<T: Sendable>(isolation: isolated (any Actor)? = #isolation,
        start: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.install(continuation)
                if !race.finished { start { race.resolve($0) } }
            }
        } onCancel: { race.resolve(.failure(CancellationError())) }
    }

    private final class Race<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var complete = false
        private var tasks: [Task<Void, Never>] = []
        var finished: Bool { lock.withLock { complete } }

        func install(_ value: CheckedContinuation<T, Error>) {
            let done = lock.withLock { if !complete { continuation = value }; return complete }
            if done { value.resume(throwing: CancellationError()) }
        }
        func attach(_ values: [Task<Void, Never>]) {
            let done = lock.withLock { if !complete { tasks = values }; return complete }
            if done { values.forEach { $0.cancel() } }
        }
        func resolve(_ value: Result<T, Error>) {
            let state = lock.withLock { () -> (CheckedContinuation<T, Error>?, [Task<Void, Never>]) in
                guard !complete else { return (nil, []) }
                complete = true
                defer { continuation = nil; tasks = [] }
                return (continuation, tasks)
            }
            state.1.forEach { $0.cancel() }
            state.0?.resume(with: value)
        }
    }
}

/// One instance per foreground run. A revocation is permanent, including after switching back.
public final class InteractionRun: @unchecked Sendable {
    public let owner: InteractionOwner
    public let generation = UUID()
    public enum Phase: Sendable, Equatable { case ready, executing(String), revoked }
    private let serial = AsyncFairGate()
    private var executing: String?
    public var phase: Phase {
        lock.withLock { revoked ? .revoked : executing.map(Phase.executing) ?? .ready }
    }

    /// One serialized operation across both interaction surfaces. A timed-out framework
    /// cannot hand its ticket to another action until it has unwound its cleanup.
    public func perform<T: Sendable>(tool: String, timeout: Duration, allowPaused: Bool = false,
        _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try InteractionOutput.requireCall(tool, owner: owner)
        return try await InteractionDeadline.run(timeout, lease: self, allowPaused: allowPaused) { [self] in
            let ticket = try await serial.acquire()
            defer {
                lock.withLock { executing = nil }
                ticket.release()
            }
            try check(allowPaused: allowPaused)
            lock.withLock { executing = tool }
            let result = try await operation()
            try check(allowPaused: allowPaused)
            return result
        }
    }
    private let lock = NSLock()
    // First cause wins, including when cleanup races the monitor. Never store input data.
    public enum EndReason: Sendable { case contextEnded, pointerMoved, inputDetected, monitorLost, stopRequested }
    private var termination: EndReason?
    public var endReason: EndReason? { lock.withLock { termination } }
    private var revoked: Bool { termination != nil } // Called only under lock.
    private var paused = false
    private var controlEpoch: UInt64 = 0
    public var controlRevision: UInt64 { lock.withLock { controlEpoch } }
    public var isPaused: Bool { lock.withLock { paused } }
    public func pauseControl() { lock.withLock { paused = true; controlEpoch &+= 1 } }
    public func resumeControl() { lock.withLock { if !revoked { paused = false; controlEpoch &+= 1 } } }
    private var remaining = InteractionLimits.steps
    private var cancellations: [UUID: @Sendable () -> Void] = [:]
    public init(owner: InteractionOwner) { self.owner = owner }
    public var active: Bool { lock.withLock { !revoked } }
    public func check(allowPaused: Bool = false) throws {
        try Task.checkCancellation()
        guard active else { throw InteractionError.expired }
        guard allowPaused || !isPaused else { throw InteractionError.busy }
    }
    public func consume(_ count: Int = 1) throws {
        try Task.checkCancellation()
        try lock.withLock {
            guard !revoked else { throw InteractionError.expired }
            guard count > 0, remaining >= count else { throw InteractionError.budgetExceeded }
            remaining -= count
        }
    }
    public func register(_ id: UUID, cancel: @escaping @Sendable () -> Void) {
        let expired = lock.withLock { if !revoked { cancellations[id] = cancel }; return revoked }
        if expired { cancel() }
    }
    public func unregister(_ id: UUID) { _ = lock.withLock { cancellations.removeValue(forKey: id) } }
    public func revoke(_ reason: EndReason = .contextEnded) {
        let callbacks = lock.withLock {
            if termination == nil { termination = reason }
            defer { cancellations = [:] }
            return cancellations
        }
        serial.cancelWaiting()
        for callback in callbacks.values { callback() }
    }
}

public struct InteractionApproval: Codable, Equatable, Sendable {
    public enum Risk: String, Codable, Sendable { case observation, change, high }
    public let target: String
    public let actions: [String]
    public let risk: Risk
    public let irreversible: Bool
    public let visual: Bool
    public let desktopMode: ComputerAction.Mode?
    public init(target: String, actions: [String], risk: Risk, irreversible: Bool = false, visual: Bool = false,
                desktopMode: ComputerAction.Mode? = nil) {
        self.desktopMode = desktopMode
        self.target = target; self.actions = actions; self.risk = risk; self.irreversible = irreversible; self.visual = visual
    }
    public func presentation(reason: String, browser: ToolApprovalPresentation.BrowserAction? = nil) -> ToolApprovalPresentation {
        ToolApprovalPresentation(executionKind: .other, resourceAccess: .init(verified: false), network: .init(allowed: true),
            childProcesses: .init(allowed: false), reasonCode: reason, constraintSources: ["space", "task", "observation"],
            executionDetails: actions, browserAction: browser, interaction: self)
    }
}

/// UI tools can emit a frame only to the matching live dispatcher call.
public enum InteractionOutput {
    public static func requireCall(_ name: String, owner: InteractionOwner) throws {
        guard let origin = ToolArtifactCapture.current?.origin,
              origin.space == owner.space, origin.runID == owner.runID,
              origin.sessionID == owner.sessionID, origin.tool == name else { throw InteractionError.expired }
    }
    public static func emit(_ data: Data, mime: String, owner: InteractionOwner, tool: String) throws {
        try requireCall(tool, owner: owner)
        guard ["browser_screenshot", "computer_screenshot"].contains(tool),
              ["image/png", "image/jpeg"].contains(mime), !data.isEmpty,
              data.count <= InteractionLimits.imageBytes else { throw InteractionError.budgetExceeded }
        var frame = EngineImage(data: data, mimeType: mime)
        frame.transientObservation = true
        ToolArtifactCapture.current?.modelImages = [frame]
    }
}
