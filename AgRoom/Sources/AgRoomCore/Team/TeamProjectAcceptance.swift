import Foundation

public protocol TeamProjectCheckProviding: Sendable {
    func hasVerifiedCheck(identity: String) async -> Bool
}

extension CodingTaskRuntime: TeamProjectCheckProviding {
    /// Reads receipts produced by project_build. Never executes a command or
    /// accepts a worker's prose as a build/test receipt.
    public func hasVerifiedCheck(identity: String) async -> Bool {
        do {
            guard let snapshot = try await state(), snapshot.latestChecks.contains(where: {
                $0.identity == identity && $0.revisionVerified
            }) else { return false }
            return try await assessment().status == .completed
        } catch {
            HubLogger.shared.warning("Team project receipt verification unavailable")
            return false
        }
    }
}
