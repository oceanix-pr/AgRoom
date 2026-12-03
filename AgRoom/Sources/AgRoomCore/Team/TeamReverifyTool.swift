import Foundation

public enum TeamReverificationError: Error, LocalizedError, Sendable {
    case unavailable
    public var errorDescription: String? { "Reverification is unavailable for this execution or the saved task changed." }
}

struct TeamStoredExecution: Sendable {
    let plan: TeamPlan
    var report: TeamTaskReport
    let runID: UUID
    let budget: TeamBudget
    let deadline: Date
}

/// Rechecks a completed execution after the parent has obtained real project_build
/// receipts. It never runs workers, applies files, or grants execution permission.
struct TeamReverifyTool: DispatcherTool {
    let access: TeamArtifactAccess
    let verifier: any TeamVerifier
    let store: TeamTaskStore?
    let parentBudget: AgentBudgetRelay
    let executionContext: AgentExecutionContextRelay
    let space: AppSpace

    var definition: ToolDefinition {
        ToolDefinition(name: "team_verify", description: "Reverify a team task from this execution without replaying workers or file writes. "
            + "A projectCheck requirement needs the exact host-issued receipt from its normal approval path before calling this tool. "
            + "A model's statement that tests passed is not a check receipt. Available only for this host's recently completed team runs.",
            parametersSchemaJSON: #"{"type":"object","properties":{"task_id":{"type":"string"}},"required":["task_id"]}"#)
    }
    let requiresConfirmation = false
    var permissionClass: PermissionClass { .readOnly }
    var sideEffectClass: ToolSideEffectClass { .readOnly }

    func execute(argumentsJSON: String) async throws -> String {
        let args = ToolArguments.parse(argumentsJSON)
        guard let id = UUID(uuidString: ToolArguments.string(args, "task_id")),
              let source = await access.claimVerification(id) else { throw TeamReverificationError.unavailable }
        do {
            guard source.report.status.isTerminal,
                  source.report.subtasks.contains(where: { $0.outcome == .succeeded }),
                  source.report.subtasks.allSatisfy({ $0.outcome == .succeeded || $0.outcome == .skipped }) else { throw TeamReverificationError.unavailable }
            if let store {
                guard let saved = try await store.task(id: id), saved.plan == source.plan,
                      saved.report == source.report, saved.runID == source.runID else { throw TeamReverificationError.unavailable }
            }
            let deadline = min(source.deadline, min(executionContext.value?.deadline ?? .distantFuture, Date().addingTimeInterval(120)))
            let checkpoint = source.report.budgetCheckpoint
            let spent = max(source.report.usage.tokens, checkpoint?.spentTokens ?? 0)
            let tokenLimit = source.budget.maxTokens ?? checkpoint?.maxTokens
            let remaining = tokenLimit.map { max(0, $0 - spent) }
            if remaining == 0 { throw BudgetError.tokensExhausted }
            let ledger = ExecutionBudgetLedger(maxTokens: remaining, maxToolCalls: 1, deadline: deadline, parent: parentBudget.value)
            let verificationTask = Task {
                let result = try await TaskDeadline.run(until: deadline) {
                    await verifier.verify(taskID: id, plan: source.plan, artifacts: source.report.artifacts,
                        subtasks: source.report.subtasks, budgetLedger: ledger)
                }
                try Task.checkCancellation()
                return result
            }
            let verificationID = UUID()
            await TeamRunRegistry.shared.registerVerification(verificationTask, id: verificationID, taskID: id, space: space)
            defer { Task { await TeamRunRegistry.shared.unregisterVerification(id: verificationID, taskID: id, space: space) } }
            var verdict = try await withTaskCancellationHandler { try await verificationTask.value } onCancel: { verificationTask.cancel() }
            try Task.checkCancellation()
            let nextSpent = spent + max(verdict.usage.tokens, ledger.checkpoint.spentTokens)
            if tokenLimit.map({ nextSpent > $0 }) == true {
                verdict.passed = false; verdict.failureKind = .unavailable
                verdict.summary = BudgetError.tokensExhausted.localizedDescription
            }
            var updated = source.report.replacingVerification(verdict)
            updated.budgetCheckpoint = ExecutionBudgetCheckpoint(maxTokens: tokenLimit,
                maxToolCalls: source.budget.maxToolCalls, spentTokens: nextSpent,
                toolCalls: max(source.report.usage.toolCalls, checkpoint?.toolCalls ?? 0), deadline: source.deadline)
            if let store { try await store.applyVerification(plan: source.plan, previous: source.report, updated: updated, runID: source.runID) }
            await access.finishVerification(id, report: updated)
            return updated.digest(prioritizing: Set(updated.finalDeliverableSubtaskIDs ?? []))
        } catch {
            await access.finishVerification(id, report: nil)
            throw error
        }
    }
}

extension TeamTaskReport {
    func replacingVerification(_ verdict: TeamVerification) -> TeamTaskReport {
        var issues = errors.filter { !$0.hasPrefix("Verification failed:") }
        if !verdict.passed { issues.append("Verification failed: \(verdict.summary)") }
        var updated = TeamTaskReport(taskID: taskID, goal: goal, status: verdict.passed ? .completed : .failed,
            subtasks: subtasks, artifacts: artifacts, usage: usage.adding(verdict.usage), openQuestions: openQuestions,
            errors: issues, startedAt: startedAt, finishedAt: Date(), verification: verdict, estimatedTokens: estimatedTokens)
        updated.sourceVersion = sourceVersion; updated.checks = verdict.checks
        updated.finalDeliverableSubtaskIDs = finalDeliverableSubtaskIDs; updated.reuseInvalidated = reuseInvalidated
        updated.budgetCheckpoint = budgetCheckpoint
        return updated
    }
}
