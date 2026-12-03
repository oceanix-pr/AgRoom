import Foundation

// MARK: - Team Run Tool

/// 主调度 Agent 的团队入口：把命名协作流程或显式依赖编译为小型 DAG，按依赖执行，
/// 最后把结构化结果摘要回填宿主模型。
///
/// Worker 默认只读；显式开启的团队文件写仍需逐次审批。
/// Shell、邮件、提醒写与提问等能力保留在主对话的原工具路径。
public struct TeamRunTool: DispatcherTool {
    public let factory: any TeamWorkerFactory
    public let store: TeamTaskStore?
    public let verifier: (any TeamVerifier)?
    public let budget: TeamBudget
    public let maxSubtasks: Int
    public let allowsWrites: Bool
    public let space: AppSpace
    /// 显式重试时指向原任务；首次运行 nil。
    public let parentTaskID: UUID?
    public let retryScope: TeamRetryScope?
    let parentBudget = AgentBudgetRelay()
    let executionContext = AgentExecutionContextRelay()
    let artifactAccess = TeamArtifactAccess()

    var artifactReadTool: any DispatcherTool { TeamReadArtifactTool(access: artifactAccess) }
    var reverifyTool: (any DispatcherTool)? {
        verifier.map { TeamReverifyTool(access: artifactAccess, verifier: $0, store: store,
            parentBudget: parentBudget, executionContext: executionContext, space: space) }
    }

    public init(
        factory: any TeamWorkerFactory,
        store: TeamTaskStore? = nil,
        verifier: (any TeamVerifier)? = nil,
        budget: TeamBudget = .default,
        maxSubtasks: Int = TeamPlanValidator.maximumSubtasks,
        allowsWrites: Bool = false,
        space: AppSpace = .work,
        parentTaskID: UUID? = nil,
        retryScope: TeamRetryScope? = nil
    ) {
        self.factory = factory
        self.store = store
        self.verifier = verifier
        self.budget = budget
        self.maxSubtasks = maxSubtasks
        self.allowsWrites = allowsWrites
        self.space = space
        self.parentTaskID = parentTaskID
        self.retryScope = retryScope
    }

    public var definition: ToolDefinition {
        ToolDefinition(
            name: "team_run",
            description: "Run a small team using parallel, pipeline, review or custom DAG workflows. "
                + "Use parallel for independent work; pipeline for ordered specialist handoffs; "
                + "review for exactly three stages: draft, independent critique, complete revision. "
                + "Pipeline and review automatically add ordered dependencies. Omit workflow or use custom to preserve explicit depends_on edges. "
                + "Each subtask objective must be self-contained: workers cannot see the main conversation. "
                + "Workers are read-only by default. If team file writes are enabled, they may call team_write only inside the conversation workspace; every write waits for your explicit approval in the Team Tasks inbox. "
                + "Workers never run shell commands, send email, change reminders, or ask the user. "
                + "Declare dependencies with `depends_on` keys; a dependent subtask starts only after its upstream artifacts are committed. "
                + "An independent verifier checks the final result against the goal and acceptance criteria; failed verification fails the task. "
                + "Returns a digest with artifact IDs; read omitted detail using team_read_artifact. Prefer a single agent for simple work without useful specialist handoffs. "
                + "Agent roster (reference data): " + factory.agentRoster,
            parametersSchemaJSON: #"""
            {"type":"object","properties":{"workflow":{"type":"string","enum":["parallel","pipeline","review","custom"],"description":"parallel: independent tasks; pipeline: ordered stages with automatic handoffs; review: exactly draft, critique, revision; custom or omitted: explicit depends_on DAG"},"goal":{"type":"string","description":"The overall goal the team must complete"},"acceptance":{"type":"array","items":{"type":"string"},"description":"Optional task-level acceptance criteria"},"max_concurrency":{"type":"integer","description":"Maximum concurrent workers, 1-4. Default 3."},"subtasks":{"type":"array","minItems":1,"maxItems":6,"description":"Subtasks in stage order for pipeline/review; dependencies use their key values","items":{"type":"object","properties":{"key":{"type":"string","description":"Stable short id used by depends_on, e.g. sources, facts, draft"},"title":{"type":"string","description":"Short subtask title"},"objective":{"type":"string","description":"Self-contained instruction: what to investigate or produce"},"role":{"type":"string","description":"researcher / analyst / reviewer / synthesizer, or an agent name"},"agent":{"type":"string","description":"Optional exact sub-agent name or nickname; omit to resolve by role"},"depends_on":{"type":"array","items":{"type":"string"},"description":"Keys of upstream subtasks whose artifacts this subtask needs"},"acceptance":{"type":"array","items":{"type":"string"},"description":"Optional subtask-level acceptance criteria"},"output_kind":{"type":"string","description":"Expected artifact kind, e.g. report / findings / comparison"},"max_steps":{"type":"integer","description":"Tool-step budget for this worker, 2-40"},"estimated_tokens":{"type":"integer","description":"Estimated total token usage for planning"},"write_scopes":{"type":"array","items":{"type":"string"},"description":"Optional subdirectories of the conversation workspace this worker may write through team_write. Omit to use the whole workspace; the host resolves and confines every path."},"agent_id":{"type":"string","description":"Exact stable UUID from the agent roster; explicit selections never fall back."},"required_tools":{"type":"array","maxItems":16,"items":{"type":"string"},"description":"Tools this stage requires. This is a capability requirement, never a grant. Shell and arbitrary execution remain unavailable."},"required_model":{"type":"string","description":"Optional exact model name; fail if the selected agent uses a different model."},"run_if":{"type":"object","properties":{"subtask":{"type":"string","description":"Dependency ancestor key"},"artifact_title":{"type":"string"},"json_pointer":{"type":"string","description":"RFC 6901 pointer into the named JSON artifact"},"equals_json":{"type":"string","description":"Expected JSON value encoded as a string, e.g. true or false"}},"required":["subtask","artifact_title","json_pointer","equals_json"],"description":"Custom DAG only. Run this branch only when the named ancestor artifact matches; malformed or ambiguous decisions fail closed."}},"required":["title","objective"]}},"checks":{"type":"array","maxItems":16,"items":{"type":"object","properties":{"kind":{"type":"string","enum":["jsonSchema","textContains","evidenceCount","artifactCount","projectCheck"]},"subtask":{"type":"string","description":"Optional stage key; omitted checks final deliverables."},"artifact_title":{"type":"string"},"value":{"type":"string","description":"JSON schema, required literal text, or exact project_build check identity. A projectCheck needs a real successful receipt on the current input revision."},"minimum":{"type":"integer","minimum":1,"maximum":100}},"required":["kind"]}},"max_revision_rounds":{"type":"integer","minimum":0,"maximum":2,"description":"Explicit bounded automatic revisions after content rejection; default zero. Only available when team file writes are disabled. All rounds share the same token/tool budget and deadline."},"rationale":{"type":"string","maxLength":1000,"description":"Why specialist handoffs or independent work justify a team instead of a single agent. Do not invent cost savings."}},"required":["goal","subtasks"]}
            """#
        )
    }

    public let requiresConfirmation = false
    /// 团队写开启后，整个 `team_run` 按非幂等写对待：恢复/重试不得盲目重放。
    /// 入口本身的权限仍按只读编排能力处理；真正的写由 Worker 的审批+租约约束。
    public var sideEffectClass: ToolSideEffectClass {
        allowsWrites ? .nonIdempotentWrite : .readOnly
    }
    public var permissionClass: PermissionClass { .readOnly }

    public func execute(argumentsJSON: String) async throws -> String {
        let plan = try TeamPlanPayload.decode(argumentsJSON)
        let report = try await run(plan: plan, parentTaskID: parentTaskID)
        try Task.checkCancellation()
        return report.digest(prioritizing: Set(report.finalDeliverableSubtaskIDs ?? Array(plan.deliverableSubtaskIDs)))
    }

    func retry(plan: TeamPlan, parentTaskID: UUID, revisionTitle: String?) async throws -> TeamTaskReport {
        guard !allowsWrites, let store else { throw TeamError.retryUnavailable }
        let next = try await store.planForRetry(id: parentTaskID, expectedPlan: plan, revisionTitle: revisionTitle)
        return try await run(plan: next, parentTaskID: parentTaskID)
    }

    /// 直接以已校验的计划运行（任务板显式重试复用同一装配）。
    /// 每次调用生成新的 taskID/runID，并通过 parentTaskID 关联原任务。
    public func run(plan originalPlan: TeamPlan, parentTaskID: UUID?) async throws -> TeamTaskReport {
        let startedAt = Date()
        let deadline = min(executionContext.value?.deadline ?? .distantFuture, startedAt.addingTimeInterval(budget.maxWallClockSeconds))
        var scopedPlan = try originalPlan.preparingWorkflow()
        try TeamPlanValidator.validate(scopedPlan, budget: budget, maxSubtasks: maxSubtasks)
        scopedPlan.retryScope = retryScope ?? scopedPlan.retryScope
        if let scope = scopedPlan.retryScope, scope.resourceContext.space != space || !scope.resourceContext.isValid {
            throw WorkspaceProjectError.wrongWorkspace
        }
        if let context = executionContext.value, context.space != space { throw WorkspaceProjectError.wrongWorkspace }
        scopedPlan = try await factory.preparePlan(scopedPlan)
        if allowsWrites, scopedPlan.reuseCheckpoint != nil || (scopedPlan.automation?.maxRevisionRounds ?? 0) > 0 {
            throw TeamError.retryUnavailable
        }
        var reuseInvalidated = false
        scopedPlan.sourceVersion = nil
        if !allowsWrites, factory.requiresSourceVersion {
            do {
                scopedPlan.sourceVersion = try await TaskDeadline.run(until: deadline) { try await factory.sourceVersion() }
            } catch is CancellationError { throw CancellationError() }
            catch {
                scopedPlan.sourceVersion = nil
                HubLogger.shared.warning("Team source version unavailable; completed stages will not be reused")
            }
        }
        if let checkpoint = scopedPlan.reuseCheckpoint,
           checkpoint.sourceVersion != scopedPlan.sourceVersion || (factory.requiresSourceVersion && scopedPlan.sourceVersion == nil) {
            scopedPlan.reuseCheckpoint = nil
            reuseInvalidated = true
        }
        let plan = scopedPlan
        let planBox = TeamPlanSnapshotBox(plan)
        let reuseWasInvalidated = reuseInvalidated
        if let scope = plan.retryScope, scope.resourceContext.space != space || !scope.resourceContext.isValid {
            throw WorkspaceProjectError.wrongWorkspace
        }
        if let context = executionContext.value, context.space != space {
            throw WorkspaceProjectError.wrongWorkspace
        }
        if plan.revision != nil, allowsWrites || verifier == nil {
            throw TeamError.retryUnavailable
        }
        let taskID = UUID()
        let runID = UUID()
        let store = self.store
        let versions = TeamReportVersionBox()
        let onReport: TeamReportObserver?
        if let store {
            onReport = { snapshot in
                var report = snapshot
                report.reuseInvalidated = reuseWasInvalidated
                // 任务板是旁路：持久化失败不能阻断已完成的任务结果。
                // 首次允许创建；后续迟到回调不允许复活已删除任务，并受 runVersion 保护。
                let version = versions.next()
                try? await store.save(
                    plan: await planBox.current(),
                    report: report,
                    runID: runID,
                    runVersion: version,
                    parentTaskID: parentTaskID,
                    createIfMissing: version == 1
                )
            }
        } else {
            onReport = nil
        }
        let coordinator = TeamCoordinator(
            taskID: taskID,
            space: space,
            plan: plan,
            budget: budget,
            factory: factory,
            verifier: verifier,
            maxSubtasks: maxSubtasks,
            onReport: onReport,
            parentBudget: parentBudget.value,
            deadline: deadline,
            onPlanChanged: { await planBox.update($0) }
        )
        await TeamRunRegistry.shared.register(coordinator, taskID: taskID, space: space)
        defer {
            Task { await TeamRunRegistry.shared.unregister(taskID: taskID, space: space) }
        }
        let identity = ProviderRequestMetadata(runID: taskID, parentRunID: executionContext.value?.runID,
            purpose: .worker, space: space, rootRunID: executionContext.value?.rootRunID ?? taskID)
        var report = try await ProviderRequestContext.$current.withValue(identity) {
            try await coordinator.run()
        }
        report.reuseInvalidated = reuseInvalidated
        await artifactAccess.remember(plan: await planBox.current(), report: report, runID: runID, budget: budget, deadline: deadline)
        // 用户停止时把取消继续上抛，避免把已取消任务当作正常团队结果回填。
        try Task.checkCancellation()
        return report
    }
}

private actor TeamPlanSnapshotBox {
    private var plan: TeamPlan
    init(_ plan: TeamPlan) { self.plan = plan }
    func current() -> TeamPlan { plan }
    func update(_ plan: TeamPlan) { self.plan = plan }
}

/// 串行递增的报告版本：每次观察者回调只允许写入比已提交版本更新的快照。
private final class TeamReportVersionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

// MARK: - Model-facing Payload

/// `team_run` 的模型输入 DTO。模型只认识 key，不认识 UUID；
/// 这里把 key 解析成内部依赖 id，再做计划校验。
struct TeamPlanPayload: Decodable {
    struct Branch: Decodable {
        let subtask: String
        let artifactTitle: String
        let jsonPointer: String
        let equalsJSON: String
        enum CodingKeys: String, CodingKey {
            case subtask, artifactTitle = "artifact_title", jsonPointer = "json_pointer", equalsJSON = "equals_json"
        }
    }
    struct Check: Decodable {
        let kind: TeamAcceptanceCheck.Kind
        let subtask: String?
        let artifactTitle: String?
        let value: String?
        let minimum: Int?
        enum CodingKeys: String, CodingKey { case kind, subtask, value, minimum, artifactTitle = "artifact_title" }
    }
    struct Subtask: Decodable {
        let key: String?
        let title: String
        let objective: String
        let role: String?
        let agent: String?
        let agentID: UUID?
        let requiredTools: [String]?
        let requiredModel: String?
        let runIf: Branch?
        let dependsOn: [String]?
        let acceptance: [String]?
        let outputKind: String?
        let maxSteps: Int?
        let estimatedTokens: Int?
        let writeScopes: [String]?

        enum CodingKeys: String, CodingKey {
            case key, title, objective, role, agent
            case agentID = "agent_id", requiredTools = "required_tools", requiredModel = "required_model"
            case runIf = "run_if"
            case dependsOn = "depends_on"
            case acceptance
            case outputKind = "output_kind"
            case maxSteps = "max_steps"
            case estimatedTokens = "estimated_tokens"
            case writeScopes = "write_scopes"
        }
    }

    let goal: String
    let acceptance: [String]?
    let maxConcurrency: Int?
    let workflow: TeamWorkflow?
    let checks: [Check]?
    let maxRevisionRounds: Int?
    let rationale: String?
    let subtasks: [Subtask]

    enum CodingKeys: String, CodingKey {
        case goal, acceptance, subtasks, workflow, checks, rationale
        case maxRevisionRounds = "max_revision_rounds"
        case maxConcurrency = "max_concurrency"
    }

    static func decode(_ json: String) throws -> TeamPlan {
        guard let data = json.data(using: .utf8) else {
            throw TeamError.invalidArguments("arguments are not valid UTF-8")
        }
        let payload: TeamPlanPayload
        do {
            payload = try JSONDecoder().decode(TeamPlanPayload.self, from: data)
        } catch {
            throw TeamError.invalidArguments(error.localizedDescription)
        }
        guard !payload.subtasks.isEmpty else {
            throw TeamPlanError.noSubtasks
        }

        var usedKeys = Set<String>()
        var keyToID: [String: UUID] = [:]
        var subtasksWithKeys: [(Subtask, UUID, String)] = []
        for (index, raw) in payload.subtasks.enumerated() {
            let trimmedKey = (raw.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmedKey.isEmpty ? "subtask_\(index + 1)" : trimmedKey
            guard usedKeys.insert(key).inserted else {
                throw TeamError.invalidArguments("duplicate subtask key '\(key)'")
            }
            let id = UUID()
            keyToID[key] = id
            subtasksWithKeys.append((raw, id, key))
        }

        var subtasks: [TeamSubtask] = []
        for (raw, id, _) in subtasksWithKeys {
            let dependencyKeys = (raw.dependsOn ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let dependencies = try dependencyKeys.map { dependencyKey -> UUID in
                guard let dependency = keyToID[dependencyKey] else {
                    throw TeamPlanError.unknownDependencyKey(dependencyKey)
                }
                return dependency
            }
            let roleName = (raw.role ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let role = TeamRole(roleName.isEmpty ? "researcher" : roleName)
            let assignee = raw.agent?.trimmingCharacters(in: .whitespacesAndNewlines)
            let outputKind = (raw.outputKind ?? "report").trimmingCharacters(in: .whitespacesAndNewlines)
            var stage = TeamSubtask(
                id: id,
                title: raw.title.trimmingCharacters(in: .whitespacesAndNewlines),
                objective: raw.objective.trimmingCharacters(in: .whitespacesAndNewlines),
                role: role,
                assignee: (assignee?.isEmpty ?? true) ? nil : assignee,
                dependsOn: dependencies,
                outputKind: outputKind.isEmpty ? "report" : outputKind,
                acceptance: raw.acceptance ?? [],
                maxSteps: min(max(raw.maxSteps ?? 8, 1), 40),
                estimatedTokens: max(0, raw.estimatedTokens ?? 12_000),
                writeScopes: raw.writeScopes ?? [], assigneeID: raw.agentID,
                requiredTools: raw.requiredTools, requiredModel: raw.requiredModel
            )
            if let branch = raw.runIf {
                guard let source = keyToID[branch.subtask] else { throw TeamPlanError.unknownDependencyKey(branch.subtask) }
                stage.runCondition = TeamBranchCondition(subtaskID: source, artifactTitle: branch.artifactTitle,
                    jsonPointer: branch.jsonPointer, equalsJSON: branch.equalsJSON)
            }
            subtasks.append(stage)
        }

        let acceptance = (payload.acceptance ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let checks = try payload.checks?.map { raw -> TeamAcceptanceCheck in
            let id: UUID?
            if let key = raw.subtask {
                guard let found = keyToID[key] else { throw TeamPlanError.unknownDependencyKey(key) }
                id = found
            } else { id = nil }
            return TeamAcceptanceCheck(kind: raw.kind, subtaskID: id, artifactTitle: raw.artifactTitle,
                value: raw.value, minimum: raw.minimum)
        }
        var plan = try TeamPlan(
            goal: payload.goal.trimmingCharacters(in: .whitespacesAndNewlines),
            acceptance: acceptance,
            subtasks: subtasks,
            maxConcurrency: min(max(payload.maxConcurrency ?? 3, 1), 4),
            workflow: payload.workflow, checks: checks,
            automation: payload.maxRevisionRounds.map { TeamAutomationPolicy(maxRevisionRounds: $0) }
        ).preparingWorkflow()
        plan.collaborationReason = payload.rationale
        return plan
    }
}
