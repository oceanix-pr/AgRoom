import Foundation

public struct TeamAssignment: Codable, Equatable, Sendable {
    public enum Reason: String, Codable, Sendable { case explicitID, exactName, role, capabilityFit }
    public let agentID: UUID
    public let name: String
    public let providerID: UUID?
    public let model: String
    public let reason: Reason
    /// Set only from the worker's real skill_load receipt, never from the proposed plan.
    public var loadedSkill: String? = nil
}

public enum TeamAssignmentError: String, Error, LocalizedError, Sendable {
    case unavailable, ambiguous, unsupportedTools, modelMismatch
    public var errorDescription: String? { "Team agent selection failed: \(rawValue)." }
}

enum TeamAgentSelection {
    static func resolve(_ subtask: TeamSubtask, agents: [Agent],
                        availableTools: (Agent) -> Set<String>) throws -> (Agent, TeamAssignment.Reason) {
        let enabled = agents.filter(\.isEnabled).sorted { $0.id.uuidString < $1.id.uuidString }
        func suitable(_ agent: Agent) -> Bool { Set(subtask.requiredTools ?? []).isSubset(of: availableTools(agent)) }
        if let id = subtask.assigneeID {
            guard let agent = enabled.first(where: { $0.id == id }) else { throw TeamAssignmentError.unavailable }
            guard suitable(agent) else { throw TeamAssignmentError.unsupportedTools }
            return (agent, .explicitID)
        }
        func matches(_ agent: Agent, _ name: String) -> Bool {
            let value = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !value.isEmpty && [agent.name, agent.nickname, agent.displayName, agent.toolName, agent.id.uuidString]
                .contains { $0.lowercased() == value }
        }
        if let name = subtask.assignee, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let found = enabled.filter { matches($0, name) }
            guard !found.isEmpty else { throw TeamAssignmentError.unavailable }
            guard found.count == 1, let agent = found.first else { throw TeamAssignmentError.ambiguous }
            guard suitable(agent) else { throw TeamAssignmentError.unsupportedTools }
            return (agent, .exactName)
        }
        let candidates = enabled.filter(suitable)
        guard !candidates.isEmpty else {
            throw enabled.isEmpty ? TeamAssignmentError.unavailable : TeamAssignmentError.unsupportedTools
        }
        if let exact = candidates.first(where: { matches($0, subtask.role.rawValue) }) { return (exact, .role) }
        let role = subtask.role.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !role.isEmpty, let described = candidates.first(where: {
            $0.description.lowercased().contains(role) || $0.systemPrompt.lowercased().contains(role)
        }) { return (described, .role) }
        return (candidates[0], .capabilityFit)
    }
}
