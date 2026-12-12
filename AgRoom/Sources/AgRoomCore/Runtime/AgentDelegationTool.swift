import Foundation
import CryptoKit
import Darwin
import AgRoomScriptIPC

// MARK: - Agent Tool

/// 子代理进度转发中继（引用类型）：宿主引擎接线 handler，
/// AgentTool 为 struct——数组存取产生的拷贝共享同一 relay，接线不会丢失
final class AgentProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (@Sendable (DispatcherTraceEntry) -> Void)?

    var handler: (@Sendable (DispatcherTraceEntry) -> Void)? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    func emit(_ entry: DispatcherTraceEntry) {
        handler?(entry)
    }
}

/// 本轮授权记录中继（引用类型）：宿主引擎在 init 时接线本轮的 `RoundAuthorizationStore`。
/// AgentTool 为 struct——数组存取产生的拷贝共享同一 relay，接线不会丢失；
/// 子代理引擎据此与宿主共享同一份授权记录（同一轮内已授权范围对子代理同样生效）
final class AgentAuthorizationRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _store: RoundAuthorizationStore?

    var value: RoundAuthorizationStore? {
        get { lock.withLock { _store } }
        set { lock.withLock { _store = newValue } }
    }
}

/// 预算中继：AgentTool 是 struct，数组拷贝共享同一引用盒子。
final class AgentBudgetRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _ledger: ExecutionBudgetLedger?

    var value: ExecutionBudgetLedger? {
        get { lock.withLock { _ledger } }
        set { lock.withLock { _ledger = newValue } }
    }
}

/// 执行上下文中继。
final class AgentExecutionContextRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var _context: ExecutionContext?

    var value: ExecutionContext? {
        get { lock.withLock { _context } }
        set { lock.withLock { _context = newValue } }
    }
}

/// 智体工具：把任务委托给指定智体。
/// 智体内部以嵌套引擎运行，携带受限工具集（只读工具 + 技能脚本），
/// 多步任务可在智体内闭环，最终答复与工具轨迹摘要一并返回调度 Agent。
/// 子代理的确认需求经 ToolSuspensionError 透传给宿主用户（不再要求用户改去主对话重做）；
/// 嵌套引擎的轨迹经 progress relay 实时转发到宿主引擎的轨迹流（带 "agent > " 前缀）
struct AgentTool: DispatcherTool {
    let agent: Agent
    let provider: CloudProvider
    let agentProviderResolver: AgentProviderResolver?
    /// 智体开启知识库时，委派前按相关性附带 Top-3 条目
    let knowledgeService: KnowledgeService?
    /// 嵌套引擎可用的记忆检索（只读）
    let memoryService: MemoryService?
    let fileAreaService: FileAreaService?
    let resourceContext: RunResourceContext?
    let repository: RepositoryReader?
    let space: AppSpace
    /// 子代理继承进程宿主的平台能力上限，直接构造时默认无头。
    let hostCapabilities: EngineHostCapabilities
    /// 嵌套引擎可用的技能库（渐进式披露 + 包内脚本）
    let skillStore: SkillStore?
    let skills: [Skill]
    let pythonExecutor: PythonExecutor?
    /// 父会话的权限策略快照：子代理只能继承，不能放大
    let permissionPolicy: PermissionPolicy?
    /// 子代理轨迹实时转发（宿主引擎在 init 时接线到自己的 publishTrace）
    let progress = AgentProgressRelay()
    /// 本轮授权记录中继（宿主引擎在 init 时接线本轮的 RoundAuthorizationStore）：
    /// 子代理引擎据此与宿主共享同一份授权记录，同一轮内已授权范围不再重复询问
    let authorizations = AgentAuthorizationRelay()
    /// 宿主任务预算中继：传统子代理的模型请求与工具调用也计入同一账本。
    let budget = AgentBudgetRelay()
    /// 宿主执行上下文中继：子代理派生新 run，但保留空间/会话/父运行与 deadline。
    let executionContext = AgentExecutionContextRelay()

    var definition: ToolDefinition {
        ToolDefinition(
            name: agent.toolName,
            description: agent.description.isEmpty
                ? "Delegate a task to the sub-agent '\(agent.displayName)' (\(agent.name))."
                : "Delegate a task to the sub-agent '\(agent.displayName)' (\(agent.name)): \(String(agent.description.prefix(240)))",
            parametersSchemaJSON: #"""
                {"type":"object","properties":{"message":{"type":"string","description":"The task or question for this agent — self-contained, include ALL context it needs (it cannot see this conversation)"},"context":{"type":"string","description":"Optional background from the conversation the sub-agent needs (prior findings, constraints, definitions)"}},"required":["message"]}
                """#
        )
    }
    let requiresConfirmation = false
    /// 委派本身不产生外部副作用；子代理在自己的嵌套引擎里按同一模式执行工具。
    var permissionClass: PermissionClass { .readOnly }

    init(
        agent: Agent,
        provider: CloudProvider,
        agentProviderResolver: AgentProviderResolver? = nil,
        knowledgeService: KnowledgeService? = nil,
        memoryService: MemoryService? = nil,
        fileAreaService: FileAreaService? = nil,
        skillStore: SkillStore? = nil,
        skills: [Skill] = [],
        pythonExecutor: PythonExecutor? = nil,
        permissionPolicy: PermissionPolicy? = nil,
        resourceContext: RunResourceContext? = nil,
        repository: RepositoryReader? = nil,
        space: AppSpace = .work,
        hostCapabilities: EngineHostCapabilities = .headless
    ) {
        self.agent = agent
        self.provider = provider
        self.agentProviderResolver = agentProviderResolver
        self.knowledgeService = resourceContext?.excludesKnowledge == true ? nil : knowledgeService
        self.memoryService = resourceContext?.excludesMemory == true ? nil : memoryService?.forRun(in: resourceContext?.workspaceID)
        self.fileAreaService = fileAreaService
        self.resourceContext = resourceContext
        self.repository = repository
        self.space = space
        self.hostCapabilities = hostCapabilities
        self.skillStore = skillStore
        self.skills = skills.filter {
            $0.isEnabled && agent.permitsSkill(named: $0.name)
        }
        self.pythonExecutor = pythonExecutor
        self.permissionPolicy = permissionPolicy
    }

    func execute(argumentsJSON: String) async throws -> String {
        if let resourceContext, !resourceContext.isValid || resourceContext.space != space {
            throw WorkspaceProjectError.wrongWorkspace
        }
        let provider = try AgentProviderResolver.resolve(agent, inheriting: provider, using: agentProviderResolver)
        let childSpec: TurnExecutionSpec?
        if case .agent(let stage) = ToolArtifactCapture.current?.executionSpec {
            guard stage.agentID == agent.id else { throw TurnArrangementError.mismatch }
            childSpec = stage.skill.map(TurnExecutionSpec.skill)
        } else { childSpec = nil }
        let args = ToolArguments.parse(argumentsJSON)
        let message = ToolArguments.string(args, "message")
        guard !message.isEmpty else {
            throw LLMError.configurationError(reason: "Agent tool requires a message")
        }

        // 委派上下文：主调度携带的对话背景（智体看不到主对话，背景全靠这两个字段）
        var userContent = message
        let context = ToolArguments.string(args, "context")
        if !context.isEmpty {
            userContent += "\n\n[Context from the dispatcher]\n" + context
        }

        userContent += try await builder.references(for: message, agent: agent)

        // 嵌套引擎 + 受限工具集：只读工具与技能脚本。
        // 子代理的确认需求经 ToolSuspensionError 透传宿主用户（多阶段链），
        // 但仍不下发重写类工具——写操作回主对话执行，上下文与确认体验更完整
        let nestedTools = makeNestedTools()

        let basePrompt = agent.systemPrompt.isEmpty
            ? "You are a helpful sub-agent named \(agent.name)."
            : agent.systemPrompt
        // 人设只修饰自然语言，不向委派结果添加问候或改变输出格式。
        var systemPrompt = basePrompt
            + agent.personaPromptFragment
            + "\n\n" + builder.profile.rolePrompt
        if let permissionPolicy {
            systemPrompt += "\n\n" + permissionPolicy.systemPromptSection(workspacePath: nil)
        }
        systemPrompt += try await builder.context(for: agent)
        let registry = DispatcherToolFactory.buildResourceRegistry(
            agents: [], skills: PromptContextSelection.skills(skills, query: message + " " + context, preferred: []),
            memories: [], availableToolNames: Set(nestedTools.map { $0.definition.name }), includeToolGuidance: false)
        if !registry.isEmpty { systemPrompt += "\n\n" + registry }
        let parameters = try await provider.modelParameters(mode: provider.parameterMode, modelName: agent.modelName, refreshIfNeeded: true)
        let config = parameters.config
        let engine = DispatcherEngine(
            provider: provider,
            tools: nestedTools,
            systemPrompt: systemPrompt,
            config: config,
            maxSteps: parameters.subagentSteps,
            skillAllowedTools: Dictionary(
                skills.map { ($0.name, SkillToolDeclaration(rawValue: $0.allowedTools)) },
                uniquingKeysWith: { first, _ in first }
            ),
            permissionPolicy: permissionPolicy,
            executionContext: executionContext.value.flatMap { parent in
                permissionPolicy.map { policy in
                    parent.child(
                        subtaskID: UUID(),
                        permissionPolicy: policy,
                        budgetLedger: budget.value
                    )
                }
            },
            budgetLedger: budget.value,
            budgetPurpose: .worker,
            roundAuthorizations: authorizations.value ?? RoundAuthorizationStore(),
            modelParameterSnapshot: parameters,
            toolDisclosure: provider.parameterMode == .coding ? .coding : .all
        )
        if let resourceContext { engine.setResourceContext(resourceContext) }
        // 技能脚本不再预放行：嵌套引擎与宿主共享同一份本轮授权记录，
        // 首次脚本确认经 ToolSuspensionError 透传给宿主用户；
        // 用户「本轮允许此范围」后写入共享记录，后续同一脚本不再弹卡

        // 子代理轨迹实时转发：前缀标注来源智体，宿主侧可区分是谁在执行
        let relay = progress
        let agentToolName = agent.toolName
        engine.onTrace = { entry in
            relay.emit(entry.withToolName("\(agentToolName) > \(entry.toolName)"))
        }

        let run = ChildRun(engine: engine, agentID: agent.id, toolName: agentToolName,
                           parentCapture: ToolArtifactCapture.current)
        let result = try await run.advance {
            try run.installCheckpoint(executionSpec: childSpec)
            return try await engine.run(userMessage: userContent, history: [], executionSpec: childSpec)
        }
        if let suspension = result.next { throw ToolSuspensionError(suspension: suspension) }
        return result.text
    }

    /// 执行与测试共用实际工具面；直接构造 AgentTool 时仍受宿主能力上限约束。
    private var builder: SubtaskEngineBuilder {
        SubtaskEngineBuilder(space: space, profile: .init(.delegate, host: hostCapabilities), resource: resourceContext,
            repository: repository, memory: memoryService, knowledge: knowledgeService,
            files: fileAreaService ?? permissionPolicy?.fileAreaPolicy?.service, store: skillStore, skills: skills)
    }

    func canLoadSkill(_ name: String) -> Bool { builder.canLoadSkill(name, for: agent) }

    func makeNestedTools() -> [any DispatcherTool] { builder.tools(for: agent, scriptExecutor: pythonExecutor) }

    struct ChildRun {
        let engine: DispatcherEngine
        let agentID: UUID
        let toolName: String
        let parentCapture: ToolArtifactCapture?

        func installCheckpoint(executionSpec: TurnExecutionSpec? = nil) throws {
            guard let save = parentCapture?.checkpointChild else { return }
            let runID = engine.runIdentity
            let agentID = self.agentID
            engine.onCheckpoint = { save(agentID, runID, $0, nil) }
            var initial = engine.takeSnapshot()
            initial.contextReport?.executionSpec = executionSpec
            guard save(agentID, runID, initial, nil) else {
                throw ToolExecutionFailure(message: DispatcherEngine.journalUnavailableError)
            }
        }

        func advance(declined: Bool = false, _ operation: () async throws -> DispatcherOutcome) async throws -> ToolSuspension.ResumeResult {
            let outcome: DispatcherOutcome
            do { outcome = try await operation() }
            catch {
                let snapshot = engine.takeSnapshot()
                let reason: DispatcherStopReason
                if snapshot.journalUnavailable || snapshot.requiresManualToolRecovery { reason = .recoveryRequired }
                else if error is CancellationError { reason = .cancelled }
                else { reason = .executionError }
                return try finish(text: error.localizedDescription, reason: reason, completion: snapshot.completion ?? .unassessed)
            }
            switch outcome {
            case .finished(let text, _, _, _, _, _, let completion):
                let reason = declined && engine.stopReason == .modelFinished && completion.status != .completed
                    ? DispatcherStopReason.userDeclined : engine.stopReason
                return try finish(text: text, reason: reason, completion: completion)
            case .needsConfirmation(let name, let arguments, _, let requirement):
                return suspend(name: name, arguments: arguments, form: nil, requirement: requirement, declined: declined)
            case .waitingForInput(let form):
                return suspend(name: "ask_user", arguments: form.prompt, form: form, requirement: nil, declined: declined)
            }
        }

        private func finish(text: String, reason: DispatcherStopReason, completion: TaskCompletionAssessment) throws -> ToolSuspension.ResumeResult {
            let snapshot = engine.takeSnapshot()
            var seen = Set<UUID>()
            let versions = snapshot.trace.flatMap(\.allArtifacts).compactMap(\.versionID).filter { seen.insert($0).inserted }
            let steps = snapshot.completedToolSteps
            let status = DelegatedRunResult.status(reason: reason, completion: completion, steps: steps, hasVersions: !versions.isEmpty)
            var result = DelegatedRunResult(childRunID: engine.runIdentity, agentID: agentID, status: status,
                stopReason: reason, completion: completion, artifactVersionIDs: versions,
                answer: String(text.prefix(6_000)), answerTruncated: text.count > 6_000 ? true : nil,
                recentSteps: steps.suffix(24).map { .init(tool: $0.toolName, succeeded: $0.succeeded) },
                stepCount: steps.count)
            if case .skill(let name) = snapshot.contextReport?.executionSpec, TurnExecutionSpec.skill(name).isFulfilled(by: snapshot.trace) {
                result.loadedSkill = name
            }
            if let save = parentCapture?.checkpointChild, !save(agentID, result.childRunID, snapshot, result) {
                result = DelegatedRunResult(childRunID: engine.runIdentity, agentID: agentID, status: .recoveryRequired,
                    stopReason: .recoveryRequired, completion: completion, artifactVersionIDs: versions,
                    answer: DispatcherEngine.journalUnavailableError, recentSteps: result.recentSteps, stepCount: result.stepCount)
            }
            parentCapture?.evidence = ToolExecutionEvidence(delegation: result)
            return try ToolSuspension.ResumeResult(text: result.modelText(), delegation: result)
        }

        private func suspend(name: String, arguments: String, form: QuestionForm?,
                             requirement: ConfirmationRequirement?, declined: Bool) -> ToolSuspension.ResumeResult {
            let approvalID = engine.pendingApprovalID
            let suspension = ToolSuspension(
                request: .init(toolName: "\(toolName) → \(name)", argumentsDisplay: arguments,
                               form: form, requirement: requirement),
                autoReviewRequest: { engine.pendingAutoReviewRequest() }
            ) { input in
                let rejected: Bool
                switch input {
                case .approved(false, _, _), .autoRejected, .cancelled: rejected = true
                default: rejected = declined
                }
                return try await advance(declined: rejected) {
                    if case .approved(let approved, let allow, let persist) = input, let approvalID {
                        return try await engine.resume(.confirmed(approvalID: approvalID, approved: approved,
                            alwaysAllow: allow, persistRule: persist))
                    }
                    return try await engine.resume(input)
                }
            }
            return .init(text: EngineRunSnapshot.suspensionPlaceholder, next: suspension)
        }
    }
}
