import Foundation
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

private struct DynamicTestWorker: TeamWorker {
    let name: String
    let subtaskID: UUID
    let result: TeamSubtaskResult

    func run() async throws -> TeamSubtaskResult {
        result
    }
}

private actor DynamicTestFactory: TeamWorkerFactory {
    private var resultsByTitle: [String: TeamSubtaskResult]
    private var startedTitles: [String] = []

    init(resultsByTitle: [String: TeamSubtaskResult]) {
        self.resultsByTitle = resultsByTitle
    }

    func started() -> [String] {
        startedTitles
    }

    func makeWorker(
        taskID: UUID,
        plan: TeamPlan,
        subtask: TeamSubtask,
        inputs: [TeamArtifact],
        budget: TeamBudget
    ) async throws -> any TeamWorker {
        startedTitles.append(subtask.title)
        if var predefined = resultsByTitle[subtask.title] {
            predefined.subtaskID = subtask.id
            return DynamicTestWorker(name: "worker-\(subtask.title)", subtaskID: subtask.id, result: predefined)
        }
        return DynamicTestWorker(
            name: "worker-\(subtask.title)",
            subtaskID: subtask.id,
            result: TeamSubtaskResult(
                subtaskID: subtask.id,
                outcome: .succeeded,
                summary: "\(subtask.title) completed",
                artifacts: [TeamArtifactDraft(kind: "report", title: subtask.title, content: "content for \(subtask.title)")],
                evidence: ["evidence: \(subtask.title)"]
            )
        )
    }
}

@Suite("Team diagnostics, dynamic orchestration & human-in-the-loop")
struct TeamDynamicOrchestrationTests {
    @Test("TeamTaskReport.digest keeps verification and errors ahead of long artifact excerpts")
    func digestPreservesErrorsBeforeTruncation() {
        let taskID = UUID()
        let subtaskID = UUID()
        let report = TeamTaskReport(
            taskID: taskID,
            goal: "Audit V11 PDF",
            status: .failed,
            subtasks: [
                TeamSubtaskReport(
                    id: subtaskID,
                    title: "Reviewer A",
                    role: "reviewer",
                    outcome: .succeeded,
                    summary: "Finished review"
                )
            ],
            artifacts: [
                TeamArtifact(
                    taskID: taskID,
                    subtaskID: subtaskID,
                    kind: "report",
                    title: "Detailed Review",
                    content: String(repeating: "A", count: 10_000),
                    producer: "Reviewer A"
                )
            ],
            usage: TeamUsage(tokens: 500),
            openQuestions: ["Which baseline version is authoritative?"],
            errors: ["Verification failed: missing evidence citation for section 3."],
            startedAt: Date(),
            finishedAt: Date(),
            verification: TeamVerification(
                passed: false,
                summary: "Missing citation",
                issues: ["Section 3 has no verifiable source."]
            )
        )

        let digest = report.digest(maxArtifactCharacters: 700, maxTotalCharacters: 600)
        #expect(digest.contains("Verification: failed — Missing citation"))
        #expect(digest.contains("Verification issues:"))
        #expect(digest.contains("Errors:"))
        #expect(digest.contains("missing evidence citation"))
        #expect(digest.contains("team digest truncated"))
    }

    @Test("arrangementFailureDetail extracts verification issues, blocked status, and skips Team task echo") @MainActor
    func arrangementFailureDetailExtractsVerificationAndBlockedReasons() {
        let spec = TurnExecutionSpec.team(.parallel, [.init(agentID: UUID()), .init(agentID: UUID())])

        let verificationDigest = """
        Team task: Review V11.pdf
        Task ID: 00000000-0000-0000-0000-000000000001
        Status: failed
        Verification: failed — Outputs disagree
        Verification issues:
        - Baseline requirement #4 is not verified in V11.pdf.
        """
        let trace1 = [DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "{}", resultPreview: verificationDigest, duration: 5, succeeded: false)]
        #expect(ChatViewModel.arrangementFailureDetail(spec: spec, trace: trace1) == "Baseline requirement #4 is not verified in V11.pdf.")

        let blockedDigest = """
        Team task: Review V11.pdf
        Status: failed
        Subtask results:
        - [blocked] Reviewer B: Worker requested confirmation for files_write
        """
        let trace2 = [DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "{}", resultPreview: blockedDigest, duration: 5, succeeded: false)]
        #expect(ChatViewModel.arrangementFailureDetail(spec: spec, trace: trace2) == "Reviewer B: Worker requested confirmation for files_write")
    }

    @Test("DispatcherTeamVerifier.hostCheck accepts document review artifacts up to 32,000 chars")
    func hostCheckAllowsUpTo32kArtifact() {
        let taskID = UUID()
        let subtaskID = UUID()
        let subtask = TeamSubtask(id: subtaskID, title: "Review", objective: "Audit PDF")
        let plan = TeamPlan(goal: "Audit PDF", subtasks: [subtask])
        let artifact = TeamArtifact(
            taskID: taskID,
            subtaskID: subtaskID,
            kind: "report",
            title: "Full Audit",
            content: String(repeating: "x", count: 16_000),
            producer: "Reviewer"
        )
        let report = TeamSubtaskReport(
            id: subtaskID,
            title: "Review",
            role: "researcher",
            outcome: .succeeded,
            summary: "Done",
            artifacts: [artifact.ref],
            evidence: ["V11.pdf page 12"]
        )
        let issues = DispatcherTeamVerifier.hostCheck(plan: plan, artifacts: [artifact], subtasks: [report])
        #expect(issues.isEmpty)
    }

    @Test("Plan gate pauses for review, executes modified plan, and cancels cleanly on reject")
    func planGateSupportsModifyAndReject() async throws {
        let a = TeamSubtask(title: "Initial", objective: "initial")
        let plan = TeamPlan(goal: "Plan gate test", subtasks: [a])

        // 1. Reject before starting any worker
        let rejectFactory = DynamicTestFactory(resultsByTitle: [:])
        let rejectCoordinator = TeamCoordinator(
            plan: plan,
            factory: rejectFactory,
            planGate: { _, _ in .reject(reason: "Need narrower scope") }
        )
        let rejected = try await rejectCoordinator.run()
        #expect(rejected.status == .cancelled)
        #expect(rejected.errors.contains("Need narrower scope"))
        #expect(await rejectFactory.started().isEmpty)

        // 2. Approve with an added subtask
        let approveFactory = DynamicTestFactory(resultsByTitle: [:])
        let approveCoordinator = TeamCoordinator(
            plan: plan,
            factory: approveFactory,
            planGate: { _, proposed in
                var modified = proposed
                modified.subtasks.append(TeamSubtask(title: "Added by user", objective: "extra check", dependsOn: [a.id]))
                return .approve(modified)
            }
        )
        let approved = try await approveCoordinator.run()
        #expect(approved.status == .completed)
        #expect(approved.subtasks.count == 2)
        #expect(await approveFactory.started() == ["Initial", "Added by user"])
    }

    @Test("Dynamic replanHook can insert a reconciliation stage and retry a failed node with downstream rewiring")
    func dynamicOrchestrationAddAndRetry() async throws {
        let draft = TeamSubtask(title: "Draft", objective: "produce draft", maxSteps: 6)
        let summary = TeamSubtask(title: "Summary", objective: "summarize draft", dependsOn: [draft.id])
        let plan = TeamPlan(goal: "Dynamic retry and reconcile", subtasks: [draft, summary], maxConcurrency: 1)

        let factory = DynamicTestFactory(resultsByTitle: [
            "Draft": TeamSubtaskResult(
                subtaskID: draft.id,
                outcome: .failed,
                summary: "Hit step limit"
            )
        ])

        let coordinator = TeamCoordinator(
            plan: plan,
            factory: factory,
            replanHook: { context in
                if context.completedSubtask.title == "Draft" && context.completedSubtask.outcome == .failed {
                    return [.retrySubtask(id: context.completedSubtask.id, feedback: "Focus on sections 1-3 and call team_submit_result.", additionalSteps: 8)]
                }
                if context.completedSubtask.title == "Summary" && context.completedSubtask.outcome == .succeeded {
                    let reconcile = TeamSubtask(
                        title: "Reconcile",
                        objective: "Verify final consensus",
                        role: .synthesizer,
                        dependsOn: [context.completedSubtask.id]
                    )
                    return [.addSubtask(reconcile)]
                }
                return []
            }
        )

        let report = try await coordinator.run()
        #expect(report.status == .completed)
        let started = await factory.started()
        #expect(started == ["Draft", "Draft (Retry)", "Summary", "Reconcile"])
    }

    @Test("TeamInterruptCenter suspends and resumes with space isolation and planGate bridge")
    func interruptCenterPlanGateBridge() async throws {
        let center = TeamInterruptCenter()
        let task = TeamSubtask(title: "Analyze", objective: "analyze docs")
        let plan = TeamPlan(goal: "HITL test", subtasks: [task])
        let factory = DynamicTestFactory(resultsByTitle: [:])
        let coordinator = TeamCoordinator(
            space: .work,
            plan: plan,
            factory: factory,
            planGate: center.makePlanGate(space: .work, timeout: 30)
        )

        let runTask = Task { try await coordinator.run() }

        var pending: TeamInterrupt?
        for _ in 0..<200 {
            if let first = await center.pendingInterrupts(space: "work").first {
                pending = first
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let interrupt = try #require(pending)
        #expect(interrupt.kind == .planApproval)
        #expect(await center.pendingInterrupts(space: "personal").isEmpty)
        #expect(await center.resolve(id: interrupt.id, space: "personal", decision: .approved) == false)
        #expect(await center.resolve(id: interrupt.id, space: "work", decision: .approved) == true)

        let report = try await runTask.value
        #expect(report.status == .completed)
        #expect(await center.pendingInterrupts(space: "work").isEmpty)
    }
}
