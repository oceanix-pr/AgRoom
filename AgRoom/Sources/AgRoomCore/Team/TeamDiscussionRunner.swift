import Foundation

/// A bounded, sequential advisory turn. Every accepted reply is saved before the
/// next speaker starts; cancellation and stale revisions cannot replay a write.
public struct TeamDiscussionRunner: Sendable {
    public let store: TeamDiscussionStore
    public let generator: any TeamDiscussionReplying
    public init(store: TeamDiscussionStore, generator: any TeamDiscussionReplying) {
        self.store = store; self.generator = generator
    }

    public func run(discussion: TeamDiscussion, agents: [Agent], target: UUID?, rounds: Int,
                    summary: Bool, language: String, budgetLedger: ExecutionBudgetLedger?,
                    onProgress: @escaping @Sendable (TeamDiscussion, String?) async -> Void = { _, _ in }) async throws -> TeamDiscussion {
        let order = try TeamDiscussionPolicy.speakers(members: discussion.memberIDs, target: target, rounds: rounds)
        let speakers = summary ? Array(order.prefix(1)) : order
        guard discussion.messages.count + speakers.count <= TeamDiscussionPolicy.maxMessages,
              speakers.allSatisfy({ id in agents.contains { $0.id == id && $0.isEnabled } }) else {
            throw TeamDiscussionError.invalidSelection
        }
        var current = discussion
        for id in speakers {
            try Task.checkCancellation()
            guard let agent = agents.first(where: { $0.id == id && $0.isEnabled }) else { throw TeamDiscussionError.invalidSelection }
            await onProgress(current, agent.displayName)
            var message = try await generator.reply(agent: agent, discussion: current, summary: summary,
                language: language, budgetLedger: budgetLedger)
            try Task.checkCancellation()
            message.kind = summary ? .summary : .member
            message.agentID = agent.id; message.speaker = agent.displayName
            message.summaryMemberIDs = summary ? current.memberIDs : nil
            guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TeamDiscussionError.unavailable }
            current.messages.append(message)
            current = try await store.save(current)
            await onProgress(current, nil)
        }
        return current
    }
}

public extension TeamDiscussion {
    /// Preserve all original user requests alongside the advisory conclusion.
    /// Long histories require explicit editing instead of silent truncation.
    func executionReference() throws -> String {
        guard let summary = currentSummary else { throw TeamDiscussionError.unavailable }
        struct Reference: Encodable { let topic: String; let userRequests: [String]; let referenceMaterials: [String]; let advisoryConclusion: String }
        let text = try CodingJSON.encode(Reference(topic: title,
            userRequests: messages.filter { $0.kind == .user }.map(\.text),
            referenceMaterials: messages.filter { $0.kind == .reference }.map(\.text), advisoryConclusion: summary))
        guard text.count <= 32_000 else { throw TeamDiscussionError.limitReached }
        return text
    }
}
