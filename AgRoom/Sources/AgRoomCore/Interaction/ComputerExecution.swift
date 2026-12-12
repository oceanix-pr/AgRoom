import Foundation

public struct ComputerTarget: Sendable {
    public let bundle: String
    public let window: UInt32?
    public let pid: Int32?
    public let launch: TimeInterval?
    /// Only an independent screenshot may recheck a previously observed off-screen window.
    public let independentCapture: Bool
    public init(bundle: String, window: UInt32?) {
        self.bundle = bundle
        self.window = window
        self.pid = nil
        self.launch = nil
        self.independentCapture = false
    }
    /// Rechecks must stay bound to the observed process, including its launch identity.
    public init(_ observed: ComputerWindow, independentCapture: Bool = false) {
        bundle = observed.bundle; window = observed.window
        pid = observed.pid; launch = observed.launch
        self.independentCapture = independentCapture
    }
}

public protocol ComputerAdapter: InteractionActuator
    where Observation == ComputerObservation, Target == ComputerTarget, Action == ComputerAction {
    func validateCapture(_ target: ComputerTarget, approved: ComputerObservation, stage: ComputerDiagnostic.Stage) async throws
    func performValidated(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) async throws
}
extension ComputerAdapter {
    public func validateCapture(_ target: ComputerTarget, approved: ComputerObservation, stage: ComputerDiagnostic.Stage) async throws {
        let live = try await observe(target)
        try approved.validateWindow(against: live, stage: stage)
    }

    public func performValidated(_ action: ComputerAction, approved: ComputerObservation, run: InteractionRun) async throws {
        let live = try await observe(.init(approved.target))
        switch action.executionMode {
        case .background: try approved.validateBackgroundAction(action, against: live)
        case .foreground: try approved.validateForegroundAction(action, against: live)
        }
        // Adapters without precise dispatch instrumentation remain conservative.
        ComputerExecution.markDispatched()
        try await perform(action, approved: live, run: run)
    }
}

public enum ComputerExecution {
    private final class DispatchState: @unchecked Sendable {
        private let lock = NSLock()
        private var dispatched = false
        var hasDispatched: Bool { lock.withLock { dispatched } }
        func mark() { lock.withLock { dispatched = true } }
    }
    @TaskLocal private static var dispatchState: DispatchState?
    /// Call immediately before the first platform side effect, including activation.
    public static func markDispatched() { dispatchState?.mark() }
    public struct Receipt: Encodable, Sendable {
        public let status: InteractionReceipt
        public let completed: Int
        public let error: String?
        public var diagnostic: ComputerDiagnostic? = nil
        public var observation: ComputerObservation? = nil
        public var already_satisfied = false
        public let retry_automatically = false
        public init(status: InteractionReceipt, completed: Int, error: String?, diagnostic: ComputerDiagnostic? = nil,
                    observation: ComputerObservation? = nil, already_satisfied: Bool = false) {
            self.status = status; self.completed = completed; self.error = error; self.diagnostic = diagnostic
            self.observation = observation; self.already_satisfied = already_satisfied
        }
    }

    public static func execute(_ plan: ComputerPlan, approved: ComputerObservation, run: InteractionRun,
                               adapter: some ComputerAdapter) async throws -> Receipt {
        guard plan.observation_id == approved.observation_id, let actions = plan.actions else { throw InteractionError.invalidPlan }
        try run.consume(actions.count)
        var completed = 0
        let target = ComputerTarget(approved.target)
        var expected = approved
        var noOp = false
        var verifiedState = false
        for step in actions {
            let dispatch = DispatchState()
            do {
                let frozen = expected
                let live = frozen
                try run.checkDesktop()
                noOp = live.tree.nodes.first(where: { $0.id == step.element_id })?.state?.satisfies(step) == true
                let result = try await $dispatchState.withValue(dispatch) {
                    try await InteractionDeadline.run(InteractionLimits.step, lease: run) {
                        try await adapter.performValidated(step, approved: live, run: run)
                        var prior: ComputerObservation?
                        var since = ContinuousClock.now
                        while true {
                            try run.check()
                            let next = try await adapter.observe(target)
                            guard next.target.pid == live.target.pid, next.target.launch == live.target.launch else {
                                throw ComputerDiagnostic(.applicationIdentityChanged, stage: .afterAction)
                            }
                            guard next.target.topology == live.target.topology else {
                                throw ComputerDiagnostic(.displayTopologyChanged, stage: .afterAction)
                            }
                            guard next.target.window == live.target.window else {
                                throw ComputerDiagnostic(.pinnedWindowChanged, stage: .afterAction)
                            }
                            if prior?.fingerprint != next.fingerprint {
                                prior = next
                                since = .now
                            } else if ContinuousClock.now - since >= InteractionLimits.silence,
                                      step.expect?.matches(next) ?? true { return next }
                            try await Task.sleep(for: InteractionLimits.probe)
                        }
                    }
                }
                completed += 1
                if step.kind == .focus {
                    let old = try approved.element(step.element_id), fresh = try result.element(step.element_id)
                    guard result.target == approved.target else { throw ComputerDiagnostic(.observationChanged, stage: .afterAction) }
                    guard fresh.focused else { throw ComputerDiagnostic(.focusChanged, stage: .afterAction) }
                    guard fresh.bounds == old.bounds,
                          fresh.title == old.title, fresh.identifier == old.identifier, fresh.role == old.role else {
                        throw ComputerDiagnostic(.elementChanged, stage: .afterAction)
                    }
                }
                let old = try? live.element(step.element_id)
                let candidates = result.tree.nodes.filter {
                    if let old, !old.identifier.isEmpty { return $0.identifier == old.identifier && $0.role == old.role }
                    return $0.id == step.element_id && $0.role == old?.role && $0.bounds == old?.bounds
                }
                verifiedState = step.expect?.matches(result) == true
                    || (candidates.count == 1 && candidates.first?.state?.satisfies(step) == true)
                if [.setValue, .setChecked, .setSelected, .setExpanded, .setNumber].contains(step.kind), !verifiedState {
                    throw ComputerDiagnostic(.elementChanged, stage: .afterAction)
                }
                expected = result
            } catch is CancellationError { throw CancellationError() }
            catch {
                if completed == 0, !dispatch.hasDispatched { throw error }
                let diagnostic = error as? ComputerDiagnostic
                return .init(status: .uncertain, completed: completed,
                             error: diagnostic?.error ?? (error as? InteractionError ?? .noReceipt).rawValue,
                             diagnostic: diagnostic)
            }
        }
        // AX focus and the front application can be verified. A click or text dispatch
        // alone is insufficient evidence of a business result.
        let verified = verifiedState || actions.last?.kind == .focus || actions.last?.kind == .activate
        return .init(status: verified ? .verified : .dispatched, completed: completed, error: nil,
                     observation: expected, already_satisfied: noOp)
    }
}
