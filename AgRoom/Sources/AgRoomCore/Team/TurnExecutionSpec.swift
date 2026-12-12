import Foundation

/// A user selection, not a permission grant. `nil` on a message means ordinary automatic routing.
public enum TurnExecutionSpec: Codable, Equatable, Sendable {
    public struct Stage: Codable, Equatable, Sendable {
        public let agentID: UUID
        public var skill: String?
        public var role: TeamRole?
        /// Zero-based indices of earlier stages, used only for a custom DAG.
        public var predecessors: [Int]
        public init(agentID: UUID, skill: String? = nil, role: TeamRole? = nil, predecessors: [Int] = []) {
            self.agentID = agentID; self.skill = skill; self.role = role; self.predecessors = predecessors
        }

        fileprivate func upstream(in workflow: TeamWorkflow, at index: Int) -> [Int] {
            switch workflow {
            case .parallel, .discussion: []
            case .pipeline, .review: index == 0 ? [] : [index - 1]
            case .custom: predecessors
            }
        }
    }
    case skill(String)
    case agent(Stage)
    case team(TeamWorkflow, [Stage])

    public static let maxStages = 6
    public var stages: [Stage] {
        switch self { case .skill: []; case .agent(let stage): [stage]; case .team(_, let stages): stages }
    }
    public var requiredTool: String {
        switch self {
        case .skill: "skill_load"
        case .agent(let stage): Agent.toolName(for: stage.agentID)
        case .team: "team_run"
        }
    }
    public var isValid: Bool {
        let validSkill = Skill.isValidName
        switch self {
        case .skill(let name): return validSkill(name)
        case .agent(let stage): return stage.role == nil && stage.predecessors.isEmpty && (stage.skill.map(validSkill) ?? true)
        case .team(let workflow, let stages):
            guard (2...Self.maxStages).contains(stages.count),
                  workflow != .review || (stages.count == 3 && stages[0].agentID != stages[1].agentID) else { return false }
            return stages.enumerated().allSatisfy { i, stage in
                let fixed = workflow.fixedRole(at: i)
                return (stage.role.map { TeamRole.selectable.contains($0) && (fixed == nil || fixed == $0) } ?? true) &&
                    (stage.skill.map(validSkill) ?? true) && stage.predecessors.count <= i &&
                    (workflow == .custom || stage.predecessors.isEmpty) &&
                    stage.predecessors.allSatisfy { (0..<i).contains($0) } && Set(stage.predecessors).count == stage.predecessors.count
            }
        }
    }

    /// Only validated slugs, stable IDs and host-defined modes enter the developer instruction.
    var directive: String {
        let action: String
        switch self {
        case .skill(let slug): action = "Load skill '\(slug)' with skill_load and follow its instructions."
        case .agent: action = "Delegate a self-contained task with necessary context using \(requiredTool)."
        case .team(let workflow, let stages):
            let order = stages.enumerated().map { index, stage in
                let role = workflow.fixedRole(at: index) ?? stage.role
                return stage.agentID.uuidString + (role.map { " (\($0.rawValue))" } ?? "")
            }.joined(separator: ", ")
            action = "Call team_run with workflow \(workflow.rawValue), exactly \(stages.count) ordered subtasks for these agent IDs: \(order). Provide meaningful self-contained objectives. Omit agent names, conditional stages, extra revision rounds and dependency edges: the host binds members, selected roles, skills and edges."
        }
        return "[Explicit arrangement for this turn only]\n\(action) Call the required tool by itself before other work, then use the actual result. Do not replace or repeat a delegation. All existing scope, budget and approval rules still apply."
    }

    /// Apply user-owned fields to the model's proposed objectives before any worker starts.
    /// Omissions are filled; contradictory explicit assignments and unselected stages are rejected.
    func binding(_ proposed: TeamPlan) throws -> TeamPlan {
        guard case let .team(workflow, stages) = self, isValid, stages.count == proposed.subtasks.count,
              Set(proposed.subtasks.map(\.id)).count == stages.count,
              proposed.workflow == nil || proposed.workflow == workflow,
              (proposed.automation?.maxRevisionRounds ?? 0) == 0 else { throw TurnArrangementError.mismatch }
        var plan = proposed
        plan.workflow = workflow
        for (i, stage) in stages.enumerated() {
            let node = plan.subtasks[i]
            guard node.assignee == nil, node.assigneeID == nil || node.assigneeID == stage.agentID,
                  node.requiredSkill == nil || node.requiredSkill == stage.skill,
                  node.runCondition == nil else { throw TurnArrangementError.mismatch }
            let dependencies = stage.upstream(in: workflow, at: i).map { plan.subtasks[$0].id }
            guard Set(node.dependsOn).isSubset(of: Set(dependencies)) else { throw TurnArrangementError.mismatch }
            plan.subtasks[i].dependsOn = dependencies
            plan.subtasks[i].assigneeID = stage.agentID
            plan.subtasks[i].requiredSkill = stage.skill
            if let role = stage.role { plan.subtasks[i].role = role }
        }
        return try plan.preparingWorkflow()
    }

    /// Trace text, model prose, discovery and a suspended child are not execution receipts.
    public func isFulfilled(by trace: [DispatcherTraceEntry]) -> Bool {
        let tool = requiredTool
        return trace.contains { entry in
            guard entry.succeeded, entry.toolName == tool else { return false }
            switch self {
            case .skill(let slug): return entry.evidence?.loadedSkill == slug
            case .agent(let stage):
                let child = entry.evidence?.delegation
                return child?.agentID == stage.agentID && child?.status == .finished && (stage.skill == nil || child?.loadedSkill == stage.skill)
            case .team: return entry.evidence?.teamRun?.status == .completed && entry.evidence?.teamRun?.confirmedSpec == self
            }
        }
    }

    /// A host-verified failed run resolves the attempt, never the requested business goal.
    /// Textual reports, interrupted snapshots and arbitrary tool errors remain insufficient.
    public func terminalFailure(in trace: [DispatcherTraceEntry]) -> DispatcherTraceEntry? {
        guard case .team = self else { return nil }
        return trace.first { entry in
            guard !entry.succeeded, entry.toolName == requiredTool,
                  let receipt = entry.evidence?.teamRun else { return false }
            return (receipt.status == .failed || receipt.status == .cancelled) && receipt.terminalSpec == self
        }
    }

    public func isResolved(by trace: [DispatcherTraceEntry]) -> Bool {
        isFulfilled(by: trace) || terminalFailure(in: trace) != nil
    }

    func permits(batch: [ToolCallRaw], fulfilled: Bool, terminalFailure: Bool = false) -> Bool {
        // A failed arranged run may be reported, but must never authorize another tool batch.
        guard !terminalFailure else { return false }
        // Inspect invocation envelopes too. Only ToolCatalog.resolve can authorize their execution.
        let calls = batch.map { ToolCatalog.invocationTarget($0) ?? $0 }
        func matches(_ call: ToolCallRaw) -> Bool {
            guard call.name == requiredTool else { return false }
            if case .skill(let name) = self { return ToolArguments.string(ToolArguments.parse(call.argumentsJSON), "name") == name }
            return true
        }
        if !fulfilled {
            guard calls.count == 1, let call = calls.first else { return false }
            return matches(call) || call.name == ToolCatalog.searchName || call.name == "ask_user"
        }
        return calls.allSatisfy { call in
            if call.name.hasPrefix("agent_") || call.name == "team_run" || call.name == "team_reverify" { return false }
            if case .skill = self, call.name == "skill_load" { return matches(call) }
            return true
        }
    }
}

public enum TurnArrangementError: String, LocalizedError, Sendable {
    case unavailable, mismatch, missingReceipt
    public var errorDescription: String? {
        switch self {
        case .unavailable: "The selected tool or skill is unavailable in this execution scope. Check the selection and permissions."
        case .mismatch: "The proposed call does not match the selected arrangement. No substitute was run."
        case .missingReceipt: "The selected arrangement has no successful execution receipt. Inspect the trace before retrying."
        }
    }
}

public struct ArrangedTeamReceipt: Codable, Equatable, Sendable {
    public let taskID: UUID
    public let status: TeamTaskStatus
    public let confirmedSpec: TurnExecutionSpec?
    /// Separate from success; absent in legacy receipts. Only constructed from host results.
    public let terminalSpec: TurnExecutionSpec?
    public let failure: Failure?

    public struct Failure: Codable, Equatable, Sendable {
        public enum Phase: String, Codable, Sendable { case preparation, execution, verification }
        public let phase: Phase
        public let stages: [UUID]
        public let reasons: [String]
    }

    init(selection: TurnExecutionSpec?, plan: TeamPlan, report: TeamTaskReport, preparationFailed: Bool = false) {
        taskID = report.taskID; status = report.status
        let failed = report.status == .failed || report.status == .cancelled
        let blocked = report.subtasks.filter { $0.outcome != .succeeded }
        let reportedIDs = Set(report.subtasks.map(\.id))
        let unstarted = plan.subtasks.filter { !reportedIDs.contains($0.id) }.map(\.id)
        failure = failed ? Failure(
            phase: preparationFailed ? .preparation : (blocked.isEmpty && unstarted.isEmpty ? .verification : .execution),
            stages: blocked.map(\.id) + unstarted,
            reasons: Array((report.errors + blocked.compactMap(\.error)).prefix(16)).map { String($0.prefix(1_000)) }
        ) : nil
        guard let selection, case let .team(mode, stages) = selection,
              report.status == .completed || failed,
              selection.isValid, mode == plan.workflow, stages.count == plan.subtasks.count,
              (plan.automation?.maxRevisionRounds ?? 0) == 0,
              failed || stages.count == report.subtasks.count,
              Set(plan.subtasks.map(\.id)).count == stages.count,
              Set(report.subtasks.map(\.id)).count == report.subtasks.count,
              Set(report.subtasks.map(\.id)).isSubset(of: Set(plan.subtasks.map(\.id))) else {
            confirmedSpec = nil; terminalSpec = nil; return
        }
        let nodes = Dictionary(report.subtasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let matches = stages.enumerated().allSatisfy { index, selected in
            let node = plan.subtasks[index]
            let role = mode.fixedRole(at: index) ?? selected.role
            let upstream = selected.upstream(in: mode, at: index).map { plan.subtasks[$0].id }
            guard node.dependsOn.count == upstream.count, Set(node.dependsOn) == Set(upstream), node.runCondition == nil,
                  role == nil || role == node.role, node.assigneeID == selected.agentID,
                  node.requiredSkill == selected.skill else { return false }
            // A rejected/cancelled host plan may terminate before any stage report exists.
            // Missing stages can explain a failure, but can never produce successful confirmation.
            guard let result = nodes[node.id] else { return failed }
            guard result.role == node.role.rawValue, result.reusedFromTaskID == nil else { return false }
            if let actual = result.assignment {
                guard actual.agentID == selected.agentID else { return false }
                if result.outcome == .succeeded, let skill = selected.skill, actual.loadedSkill != skill { return false }
            } else if result.outcome == .succeeded { return false }
            // An unstarted/blocked stage has no assignment or skill-load receipt.
            return failed || result.outcome == .succeeded
        }
        confirmedSpec = matches && report.status == .completed ? selection : nil
        terminalSpec = matches && failed ? selection : nil
    }
}
