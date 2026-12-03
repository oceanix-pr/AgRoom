import Foundation

/// Process-local ownership per space/account, including callers parked between UID batches.
public actor MailAccountCoordinator {
    public static let shared = MailAccountCoordinator()
    @TaskLocal private static var tickets: [String: UUID] = [:]
    private final class Account {
        let gate = AsyncFairGate()
        var users = 0
        var generation: UInt = 0
        var active: (id: UUID, lease: AsyncFairGate.GateLease, cancel: @Sendable () -> Void)?
    }
    private var accounts: [String: Account] = [:]
    public init() {}
    var waitingCount: Int { accounts.values.reduce(0) { $0 + $1.gate.waitingCount } }

    public func withLease<T: Sendable>(space: AppSpace, accountId: UUID, background: Bool = false,
                                       maintenanceKey: String? = nil,
                                       operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let maintenance: ResourceMaintenance.Lease?
        if let maintenanceKey, !ResourceMaintenance.owned.contains(maintenanceKey) {
            maintenance = try ResourceMaintenance.Lease(key: maintenanceKey, exclusive: false)
        } else { maintenance = nil }
        defer { withExtendedLifetime(maintenance) {} }
        let key = "\(space.rawValue)|\(accountId.uuidString)"
        let account = accounts[key] ?? Account()
        accounts[key] = account
        account.users += 1
        defer {
            account.users -= 1
            if account.users == 0 { accounts[key] = nil }
        }
        let generation = account.generation
        let lease = try await account.gate.acquire(background: background)
        let id = UUID()
        defer {
            if account.active?.id == id { account.active?.lease.release(); account.active = nil }
            lease.release()
        }
        guard generation == account.generation else { throw CancellationError() }
        try Task.checkCancellation()
        var tickets = Self.tickets
        tickets[key] = id
        let owned = tickets
        let task = Task { try await Self.$tickets.withValue(owned) { try await operation() } }
        account.active = (id, lease, { task.cancel() })
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func invalidate(space: AppSpace, accountId: UUID) {
        guard let account = accounts["\(space.rawValue)|\(accountId.uuidString)"] else { return }
        account.generation &+= 1
        account.active?.cancel()
        account.gate.cancelWaiting()
    }

    public func yieldLease(space: AppSpace, accountId: UUID) async throws {
        let key = "\(space.rawValue)|\(accountId.uuidString)"
        guard let account = accounts[key], let active = account.active, Self.tickets[key] == active.id else { throw CancellationError() }
        let generation = account.generation
        account.active = nil
        active.lease.release()
        await Task.yield()
        let lease = try await account.gate.acquire(background: true)
        guard account.generation == generation, !Task.isCancelled else { lease.release(); throw CancellationError() }
        account.active = (active.id, lease, active.cancel)
    }
}
