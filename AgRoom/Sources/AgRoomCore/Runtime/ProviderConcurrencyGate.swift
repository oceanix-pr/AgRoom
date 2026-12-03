import Foundation

// MARK: - Provider Concurrency Gate

/// 一次并发槽位的所有权凭据。释放必须凭票且只生效一次，
/// 避免重复 defer/取消路径把同一槽位释放两次。
public struct ProviderGateTicket: Sendable, Hashable {
    public let key: String
    public let id: UUID
}

public enum ProviderGateError: LocalizedError, Sendable, Equatable {
    case cancelled
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "The model request was cancelled while waiting for a provider slot."
        case .timedOut(let key):
            return "Timed out waiting for a provider concurrency slot (\(key))."
        }
    }
}

/// 按 Provider 端点限制同时进行的模型请求数。等待者拥有稳定 ID：
/// 取消会把它从队列移除，排队超时会返回明确错误，槽位只释放一次。
/// 流式请求的槽位由消费方持有到流结束（见 CloudProvider）。
public actor ProviderConcurrencyGate {
    public static let shared = ProviderConcurrencyGate()
    public static let defaultQueueTimeout: TimeInterval = 120

    private let limit: Int
    private let recoverySuccesses: Int
    private let recoveryDelay: TimeInterval
    private let now: @Sendable () -> Date
    private struct Health { var limit: Int; var successes: Int; var limitedAt: Date }
    private var health: [String: Health] = [:]
    private var active: [String: Int] = [:]
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<ProviderGateTicket, Error>
    }
    private var waiters: [String: [Waiter]] = [:]
    private var activeTickets: [UUID: String] = [:]
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]

    public init(limit: Int = 4, recoverySuccesses: Int = 8, recoveryDelay: TimeInterval = 30,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.limit = max(1, limit)
        self.recoverySuccesses = max(1, recoverySuccesses)
        self.recoveryDelay = max(0, recoveryDelay)
        self.now = now
    }

    public func effectiveLimit(_ key: String) -> Int { health[key]?.limit ?? limit }

    /// Existing requests keep their tickets; new requests wait until active work
    /// falls below the reduced ceiling. No in-flight request is replayed here.
    public func recordRateLimit(_ key: String) {
        if health.count >= 256, health[key] == nil,
           let expired = health.keys.first(where: { active[$0, default: 0] == 0 && (waiters[$0]?.isEmpty ?? true) }) {
            health[expired] = nil
        }
        health[key] = Health(limit: max(1, effectiveLimit(key) / 2), successes: 0, limitedAt: now())
    }

    public func recordSuccess(_ key: String) {
        guard var state = health[key] else { return }
        state.successes += 1
        if state.successes >= recoverySuccesses, now().timeIntervalSince(state.limitedAt) >= recoveryDelay {
            state.limit = min(limit, state.limit + 1)
            state.successes = 0
            state.limitedAt = now()
        }
        health[key] = state.limit == limit ? nil : state
        drain(key)
    }

    public func acquire(
        _ key: String,
        timeout: TimeInterval? = ProviderConcurrencyGate.defaultQueueTimeout
    ) async throws -> ProviderGateTicket {
        let waiterID = UUID()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    enqueue(key: key, id: waiterID, continuation: continuation, timeout: timeout)
                }
            } onCancel: {
                Task { await self.cancelWaiting(key: key, id: waiterID) }
            }
        } catch ProviderGateError.cancelled {
            throw CancellationError()
        }
    }

    /// 凭票释放；重复释放、未知票和越界计数都静默忽略，绝不把 active 减成负数。
    public func release(_ ticket: ProviderGateTicket) {
        guard activeTickets[ticket.id] == ticket.key else { return }
        activeTickets[ticket.id] = nil
        let remaining = max(0, active[ticket.key, default: 0] - 1)
        active[ticket.key] = remaining == 0 ? nil : remaining
        drain(ticket.key)
    }

    private func drain(_ key: String) {
        while active[key, default: 0] < effectiveLimit(key), var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            waiters[key] = queue.isEmpty ? nil : queue
            timeoutTasks.removeValue(forKey: next.id)?.cancel()
            active[key, default: 0] += 1
            activeTickets[next.id] = key
            next.continuation.resume(returning: ProviderGateTicket(key: key, id: next.id))
        }
    }

    public func activeCount(_ key: String) -> Int {
        active[key, default: 0]
    }

    public func waitingCount(_ key: String) -> Int {
        waiters[key]?.count ?? 0
    }
    var retainedTicketCount: Int { activeTickets.count }

    // MARK: Actor-isolated queue operations

    private func enqueue(
        key: String,
        id: UUID,
        continuation: CheckedContinuation<ProviderGateTicket, Error>,
        timeout: TimeInterval?
    ) {
        if Task.isCancelled {
            continuation.resume(throwing: ProviderGateError.cancelled)
            return
        }
        waiters[key, default: []].append(Waiter(id: id, continuation: continuation))
        drain(key)
        guard activeTickets[id] == nil else { return }
        if let timeout, timeout.isFinite, timeout > 0 {
            timeoutTasks[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(min(timeout, 86_400) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.timeoutWaiting(key: key, id: id)
            }
        }
    }

    private func cancelWaiting(key: String, id: UUID) {
        guard var queue = waiters[key],
              let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        timeoutTasks.removeValue(forKey: id)?.cancel()
        waiter.continuation.resume(throwing: ProviderGateError.cancelled)
    }

    private func timeoutWaiting(key: String, id: UUID) {
        guard var queue = waiters[key],
              let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        timeoutTasks.removeValue(forKey: id)?.cancel()
        waiter.continuation.resume(throwing: ProviderGateError.timedOut(key))
    }
}
