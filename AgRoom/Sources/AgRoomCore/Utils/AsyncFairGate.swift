import Foundation

/// FIFO within each priority. The lock covers ticket ownership only; continuations resume outside it.
public final class AsyncFairGate: @unchecked Sendable {
    public final class GateLease: Sendable {
        private let gate: AsyncFairGate
        private let id: UUID
        fileprivate init(_ gate: AsyncFairGate, _ id: UUID) { self.gate = gate; self.id = id }
        public func release() { gate.release(id) }
        deinit { release() }
    }
    private struct Waiter {
        let id: UUID
        let background: Bool
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var owner: UUID?
    private var waiting: [Waiter] = []
    public init() {}
    public var isIdle: Bool { lock.withLock { owner == nil } }
    public var waitingCount: Int { lock.withLock { waiting.count } }

    public func acquire(background: Bool = false) async throws -> GateLease {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let result: Result<Void, Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if owner == nil { owner = id; return .success(()) }
                    waiting.append(Waiter(id: id, background: background, continuation: continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: { self.cancel(id) }
        let lease = GateLease(self, id)
        if Task.isCancelled { lease.release(); throw CancellationError() }
        return lease
    }

    private func release(_ id: UUID) {
        let next = lock.withLock { () -> Waiter? in
            guard owner == id else { return nil }
            guard !waiting.isEmpty else { owner = nil; return nil }
            let next = waiting.remove(at: waiting.firstIndex(where: { !$0.background }) ?? 0)
            owner = next.id
            return next
        }
        next?.continuation.resume()
    }

    private func cancel(_ id: UUID) {
        let waiter = lock.withLock { waiting.firstIndex(where: { $0.id == id }).map { waiting.remove(at: $0) } }
        waiter?.continuation.resume(throwing: CancellationError())
    }

    public func cancelWaiting() {
        let pending = lock.withLock { let pending = waiting; waiting.removeAll(); return pending }
        for item in pending { item.continuation.resume(throwing: CancellationError()) }
    }
}
