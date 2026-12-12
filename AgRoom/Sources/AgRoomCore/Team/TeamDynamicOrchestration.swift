import Foundation

// MARK: - Plan Gate (Task Planning)

/// 执行前计划闸门的决策：允许用户原样批准、修改后批准（增删子任务/调步数/换角色）或拒绝执行。
public enum TeamPlanGateDecision: Sendable, Equatable {
    case approve(TeamPlan)
    case reject(reason: String)
}

/// 计划审批钩子：在 `TeamCoordinator` 启动任何 Worker 之前触发。
public typealias TeamPlanGate = @Sendable (UUID, TeamPlan) async throws -> TeamPlanGateDecision

// MARK: - Dynamic Orchestration (Plan Patch & Replan Hook)

/// 受控的动态图变更原语：所有变更在应用后都会重新通过 `TeamPlanValidator`（无环、节点上限、预算约束）。
public enum TeamPlanPatch: Codable, Sendable, Equatable {
    /// 动态追加一个新子任务（例如在发现分歧后插入对质/核证节点，或补充调研节点）。
    case addSubtask(TeamSubtask)
    /// 跳过某个尚未启动的子任务。
    case skipSubtask(id: UUID, reason: String)
    /// 针对未达预期的子任务追加一个带反馈的重试/修订节点，并把尚未启动的下游依赖改接到新节点。
    case retrySubtask(id: UUID, feedback: String, additionalSteps: Int = 4)
}

/// 动态重排上下文：每当一个子任务完成（或失败/阻塞）时传给 `TeamReplanHook`。
public struct TeamReplanContext: Sendable {
    public let taskID: UUID
    public let plan: TeamPlan
    public let completedSubtask: TeamSubtaskReport
    public let reports: [UUID: TeamSubtaskReport]
    public let artifacts: [TeamArtifact]
    public let pendingSubtaskIDs: Set<UUID>
    public let usage: TeamUsage

    public init(
        taskID: UUID,
        plan: TeamPlan,
        completedSubtask: TeamSubtaskReport,
        reports: [UUID: TeamSubtaskReport],
        artifacts: [TeamArtifact],
        pendingSubtaskIDs: Set<UUID>,
        usage: TeamUsage
    ) {
        self.taskID = taskID
        self.plan = plan
        self.completedSubtask = completedSubtask
        self.reports = reports
        self.artifacts = artifacts
        self.pendingSubtaskIDs = pendingSubtaskIDs
        self.usage = usage
    }
}

/// 动态编排钩子：在调度循环的 Observe -> Replan -> Dispatch 检查点返回要应用的图补丁。
public typealias TeamReplanHook = @Sendable (TeamReplanContext) async -> [TeamPlanPatch]

public extension TeamPlan {
    /// 应用单个动态图补丁并执行确定性校验，确保动态编排不会引入依赖环或越过上限。
    func applying(
        _ patch: TeamPlanPatch,
        budget: TeamBudget,
        maxSubtasks: Int = TeamPlanValidator.maximumSubtasks,
        pendingSubtaskIDs: Set<UUID> = []
    ) throws -> (plan: TeamPlan, addedSubtaskID: UUID?, skippedSubtaskID: UUID?) {
        var updated = self

        func ensureCustomWorkflowIfNeeded() {
            if let wf = updated.workflow, wf != .custom {
                if updated.originalWorkflow == nil {
                    updated.originalWorkflow = wf
                }
                updated.workflow = .custom
            }
        }

        switch patch {
        case .addSubtask(let subtask):
            ensureCustomWorkflowIfNeeded()
            updated.subtasks.append(subtask)
            try TeamPlanValidator.validate(updated, budget: budget, maxSubtasks: maxSubtasks)
            return (updated, subtask.id, nil)

        case .skipSubtask(let id, _):
            guard updated.subtasks.contains(where: { $0.id == id }) else {
                throw TeamPlanError.unknownDependency(subtask: id, dependency: id)
            }
            return (updated, nil, id)

        case .retrySubtask(let failedID, let feedback, let additionalSteps):
            guard let original = updated.subtasks.first(where: { $0.id == failedID }) else {
                throw TeamPlanError.unknownDependency(subtask: failedID, dependency: failedID)
            }
            ensureCustomWorkflowIfNeeded()
            let trimmedFeedback = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            let revisedObjective = trimmedFeedback.isEmpty
                ? original.objective
                : "\(original.objective)\n\n[Coordinator feedback for retry]\n\(trimmedFeedback)"
            var retryNode = TeamSubtask(
                title: "\(original.title) (Retry)",
                objective: revisedObjective,
                role: original.role,
                assignee: original.assignee,
                dependsOn: original.dependsOn,
                outputKind: original.outputKind,
                acceptance: original.acceptance,
                maxSteps: min(40, max(2, original.maxSteps + max(0, additionalSteps))),
                estimatedTokens: original.estimatedTokens,
                writeScopes: original.writeScopes,
                assigneeID: original.assigneeID,
                requiredTools: original.requiredTools,
                requiredModel: original.requiredModel,
                runCondition: nil, inputFiles: original.versionedInputFiles.isEmpty ? nil : original.versionedInputFiles
            )
            retryNode.requiredSkill = original.requiredSkill
            updated.subtasks.append(retryNode)

            // 仅把尚未启动的下游节点从 failedID 改接到 retryNode，已启动/已结束节点保持不可变。
            for idx in updated.subtasks.indices {
                let candidateID = updated.subtasks[idx].id
                guard candidateID != retryNode.id,
                      pendingSubtaskIDs.isEmpty || pendingSubtaskIDs.contains(candidateID),
                      updated.subtasks[idx].dependsOn.contains(failedID) else { continue }
                updated.subtasks[idx].dependsOn = updated.subtasks[idx].dependsOn.map {
                    $0 == failedID ? retryNode.id : $0
                }
            }
            try TeamPlanValidator.validate(updated, budget: budget, maxSubtasks: maxSubtasks)
            return (updated, retryNode.id, nil)
        }
    }
}

// MARK: - Human-in-the-Loop (TeamInterrupt & TeamInterruptCenter)

/// 统一的人机协同中断类型：覆盖计划审批、运行中澄清、操作审批与产物复核。
public enum TeamInterruptKind: String, Codable, Sendable, Equatable {
    case planApproval
    case clarification
    case actionApproval
    case deliverableReview
}

/// 一个挂起等待人工决策的协同中断请求。
public struct TeamInterrupt: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let space: String
    public let taskID: UUID
    public let taskGoal: String
    public let subtaskID: UUID?
    public let subtaskTitle: String?
    public let kind: TeamInterruptKind
    public let prompt: String
    public let questionForm: QuestionForm?
    public let proposedPlan: TeamPlan?
    public let requestedAt: Date
    public let expiresAt: Date
    public let sessionID: UUID?

    public init(
        id: UUID = UUID(),
        space: String,
        taskID: UUID,
        taskGoal: String,
        subtaskID: UUID? = nil,
        subtaskTitle: String? = nil,
        kind: TeamInterruptKind,
        prompt: String,
        questionForm: QuestionForm? = nil,
        proposedPlan: TeamPlan? = nil,
        requestedAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(600),
        sessionID: UUID? = nil
    ) {
        self.id = id
        self.space = space
        self.taskID = taskID
        self.taskGoal = taskGoal
        self.subtaskID = subtaskID
        self.subtaskTitle = subtaskTitle
        self.kind = kind
        self.prompt = prompt
        self.questionForm = questionForm
        self.proposedPlan = proposedPlan
        self.requestedAt = requestedAt
        self.expiresAt = expiresAt
        self.sessionID = sessionID
    }
}

/// 人工对中断请求的决策。
public enum TeamInterruptDecision: Sendable, Equatable {
    case approved
    case answered(json: String)
    case modifiedPlan(TeamPlan)
    case rejected(reason: String?)
    case cancelled
    case expired
}

/// 中断处理回调：Worker 或 Coordinator 在需要人机协同时调用，挂起当前分支而不阻塞无关并行分支。
public typealias TeamInterruptHandler = @Sendable (TeamInterrupt) async -> TeamInterruptDecision

/// 单次恢复保护：防止超时、取消与人工决定竞争导致重复 resume。
private final class TeamInterruptWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TeamInterruptDecision, Never>?
    private var result: TeamInterruptDecision?

    func install(_ continuation: CheckedContinuation<TeamInterruptDecision, Never>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(_ decision: TeamInterruptDecision) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: decision)
        } else {
            if result == nil { result = decision }
            lock.unlock()
        }
    }
}

/// 统一的人机协同中断中心：支持按空间订阅待处理数量、单分支挂起与原地恢复。
public actor TeamInterruptCenter {
    public static let shared = TeamInterruptCenter()

    private struct Pending {
        let interrupt: TeamInterrupt
        let waiter: TeamInterruptWaiter
        let timeoutTask: Task<Void, Never>
    }

    private var pending: [UUID: Pending] = [:]
    private var subscribers: [String: [UUID: AsyncStream<Int>.Continuation]] = [:]

    public init() {}

    public func counts(space: String) -> AsyncStream<Int> {
        let id = UUID()
        let (stream, sink) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        subscribers[space, default: [:]][id] = sink
        sink.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id, space: space) } }
        sink.yield(pending.values.filter { $0.interrupt.space == space }.count)
        return stream
    }

    private func unsubscribe(_ id: UUID, space: String) { subscribers[space]?[id] = nil }

    private func publish(_ space: String) {
        guard let sinks = subscribers[space] else { return }
        let count = pending.values.filter { $0.interrupt.space == space }.count
        for sink in sinks.values { sink.yield(count) }
    }

    /// 挂起当前调用方等待人工决策；超时或任务取消会返回明确状态。
    public func request(
        _ interrupt: TeamInterrupt,
        timeout: TimeInterval = 600
    ) async -> TeamInterruptDecision {
        let id = interrupt.id
        let waiter = TeamInterruptWaiter()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, timeout)))
            await self?.expire(id)
        }
        pending[id] = Pending(interrupt: interrupt, waiter: waiter, timeoutTask: timeoutTask)
        publish(interrupt.space)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.install(continuation)
                if Task.isCancelled {
                    Task { self.cancel(id) }
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    public func pendingInterrupts(space: String) -> [TeamInterrupt] {
        pending.values
            .map(\.interrupt)
            .filter { $0.space == space }
            .sorted { $0.requestedAt < $1.requestedAt }
    }

    /// 人工提交决策；强制校验 space 一致，防止跨空间误放行。
    @discardableResult
    public func resolve(id: UUID, space: String, decision: TeamInterruptDecision) -> Bool {
        guard let entry = pending[id], entry.interrupt.space == space else {
            return false
        }
        pending.removeValue(forKey: id)
        publish(entry.interrupt.space)
        entry.timeoutTask.cancel()
        entry.waiter.finish(decision)
        return true
    }

    /// 取消某任务的全部待处理中断（任务停止或删除时调用）。
    public func cancel(taskID: UUID) {
        let ids = pending.values
            .filter { $0.interrupt.taskID == taskID }
            .map { $0.interrupt.id }
        for id in ids {
            cancel(id)
        }
    }

    /// 便捷桥接：将 `TeamInterruptCenter` 包装为 `TeamCoordinator` 可直接使用的 `TeamPlanGate`。
    public nonisolated func makePlanGate(
        space: AppSpace,
        sessionID: UUID? = nil,
        timeout: TimeInterval = 600
    ) -> TeamPlanGate {
        { [self] taskID, plan in
            let interrupt = TeamInterrupt(
                space: space.rawValue,
                taskID: taskID,
                taskGoal: plan.goal,
                kind: .planApproval,
                prompt: "Review and approve the team execution plan before starting workers.",
                proposedPlan: plan,
                expiresAt: Date().addingTimeInterval(max(1, timeout)),
                sessionID: sessionID
            )
            let decision = await self.request(interrupt, timeout: timeout)
            switch decision {
            case .approved:
                return .approve(plan)
            case .modifiedPlan(let updated):
                return .approve(updated)
            case .rejected(let reason):
                return .reject(reason: reason ?? "User rejected the team execution plan.")
            case .cancelled:
                return .reject(reason: "Plan approval was cancelled.")
            case .expired:
                return .reject(reason: "Plan approval timed out before the user decided.")
            case .answered:
                return .approve(plan)
            }
        }
    }

    private func cancel(_ id: UUID) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        publish(entry.interrupt.space)
        entry.timeoutTask.cancel()
        entry.waiter.finish(.cancelled)
    }

    private func expire(_ id: UUID) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        publish(entry.interrupt.space)
        entry.timeoutTask.cancel()
        entry.waiter.finish(.expired)
    }
}
