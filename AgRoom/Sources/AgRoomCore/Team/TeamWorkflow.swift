import Foundation

/// Named workflows compile into the same bounded DAG as custom team plans.
public enum TeamWorkflow: String, Codable, CaseIterable, Sendable {
    case parallel
    case pipeline
    case review
    case discussion
    case custom

    /// Named review workflows own these two roles; the composer and planner use the same rule.
    public func fixedRole(at index: Int) -> TeamRole? {
        guard self == .review else { return nil }
        switch index { case 1: return .reviewer; case 2: return .synthesizer; default: return nil }
    }
}

public extension TeamPlan {
    /// Old snapshots have no workflow field; preserve their original dependency graph.
    var effectiveWorkflow: TeamWorkflow {
        originalWorkflow ?? workflow ?? (subtasks.allSatisfy { $0.dependsOn.isEmpty } ? .parallel : .custom)
    }

    /// Adds deterministic handoff edges without discarding model-supplied dependencies.
    /// Ordered workflows reject forward edges instead of silently changing their meaning.
    func preparingWorkflow() throws -> TeamPlan {
        var prepared = self
        switch workflow {
        case .parallel, .discussion:
            guard subtasks.allSatisfy({ $0.dependsOn.isEmpty }) else {
                throw TeamError.invalidArguments("\(workflow?.rawValue ?? "parallel") workflow cannot contain dependencies; use custom or pipeline")
            }
        case .pipeline, .review:
            if workflow == .review {
                let rounds = automaticRevisionCount ?? 0
                guard (0...2).contains(rounds), subtasks.count == 3 + rounds,
                      subtasks.dropFirst(3).allSatisfy({ $0.repairMaterial != nil && $0.revisionRound != nil }) else {
                    throw TeamError.invalidArguments("review workflow requires three base stages plus host-generated bounded revisions")
                }
            }
            var predecessors = Set<UUID>()
            for index in subtasks.indices {
                guard Set(subtasks[index].dependsOn).isSubset(of: predecessors) else {
                    throw TeamError.invalidArguments("ordered workflows may depend only on earlier subtasks")
                }
                if index > 0 {
                    let previousID = subtasks[index - 1].id
                    if !prepared.subtasks[index].dependsOn.contains(previousID) {
                        prepared.subtasks[index].dependsOn.append(previousID)
                    }
                }
                if let role = workflow?.fixedRole(at: index) { prepared.subtasks[index].role = role }
                predecessors.insert(subtasks[index].id)
            }
        case .custom, nil:
            break
        }
        return prepared
    }

    /// Only reachable ancestors are readable by a worker. Siblings and unrelated tasks
    /// never become visible merely because their artifacts share a blackboard.
    func upstreamSubtaskIDs(for subtask: TeamSubtask) -> Set<UUID> {
        let dependencies = Dictionary(subtasks.map { ($0.id, $0.dependsOn) }, uniquingKeysWith: { first, _ in first })
        var pending = subtask.dependsOn
        var visited = Set<UUID>()
        while let id = pending.popLast() {
            guard id != subtask.id, visited.insert(id).inserted else { continue }
            pending.append(contentsOf: dependencies[id] ?? [])
        }
        return visited
    }

    /// Sink nodes own the final deliverables; other nodes retain their supporting work.
    var deliverableSubtaskIDs: Set<UUID> {
        let upstream = Set(subtasks.flatMap(\.dependsOn))
        return Set(subtasks.map(\.id)).subtracting(upstream)
    }

    /// Discussion and reviewer stages stay strictly read-only; execution stages may edit/write
    /// inside the workspace when permitted by the session and approved by the user.
    func allowsFileWrites(for subtask: TeamSubtask) -> Bool {
        if workflow == .discussion { return false }
        if subtask.role == .reviewer { return false }
        if workflow == .review { return subtasks.last?.id == subtask.id }
        return true
    }

    func workflowInstruction(for subtask: TeamSubtask) -> String {
        if workflow == .discussion {
            return """
            Participate in an independent multi-perspective advisory discussion in your assigned role.
            You may inspect workspace files or knowledge with read-only tools for grounded evidence,
            but never modify files or claim actions you did not perform.
            Clearly distinguish observed facts, assumptions, risks, trade-offs, and open questions for the user.
            Challenge weak premises rather than repeating generic agreement.
            """
        }
        guard workflow == .review, let index = subtasks.firstIndex(where: { $0.id == subtask.id }) else { return "" }
        switch index {
        case 0:
            return "Produce a complete draft as artifacts for independent review. Do not apply file changes yet."
        case 1:
            return """
            Independently review the upstream draft against the original goal and acceptance criteria.
            Read the necessary artifact pages before drawing conclusions. Report specific defects, evidence,
            severity and actionable corrections as a review artifact. A completed review is outcome succeeded
            even when it finds defects; failed/blocked means the review itself could not be completed.
            Do not apply file changes or claim the draft was accepted.
            """
        default:
            return """
            Read both the original draft and the review. Produce a complete replacement deliverable, not
            merely an issue list or diff. Account for each review finding, including any evidence-backed
            disagreement. Only this final stage may propose approved file writes. Independent verification
            still decides whether the final deliverable satisfies the original acceptance criteria.
            """
        }
    }
}
