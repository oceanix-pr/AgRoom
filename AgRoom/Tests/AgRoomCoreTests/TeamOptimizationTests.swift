import Foundation
import GRDB
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

private actor TeamScenario {
    var calls: [String: Int] = [:]
    var inputs: [String: Set<UUID>] = [:]
    var ledgerIDs = Set<ObjectIdentifier>()
    var failFirst: Set<String>
    let content: [String: String]
    init(failFirst: Set<String> = [], content: [String: String] = [:]) { self.failFirst = failFirst; self.content = content }
    func result(_ stage: TeamSubtask, inputs artifacts: [TeamArtifact], ledger: ExecutionBudgetLedger?) -> TeamSubtaskResult {
        calls[stage.title, default: 0] += 1
        inputs[stage.title] = Set(artifacts.map(\.subtaskID))
        if let ledger { ledgerIDs.insert(ObjectIdentifier(ledger)) }
        let failed = calls[stage.title] == 1 && failFirst.contains(stage.title)
        return TeamSubtaskResult(subtaskID: stage.id, outcome: failed ? .failed : .succeeded,
            summary: failed ? "Synthetic failure" : "Complete \(stage.title)",
            artifacts: failed ? [] : [.init(kind: "report", title: stage.title, content: content[stage.title] ?? "Complete output for \(stage.title)")],
            evidence: failed ? [] : ["Synthetic source for \(stage.title)"],
            usage: TeamUsage(tokens: 4, inputTokens: 2, outputTokens: 2))
    }
}

/// Mutates the original immediately after safe preparation, exposing accidental double reads.
private actor SnapshotScenarioFactory: TeamWorkerFactory {
    let reader: DispatcherTeamWorkerFactory
    let file: URL
    let scenario: TeamScenario
    var preparations = 0
    var observed: [TeamPreparedInput] = []
    init(reader: DispatcherTeamWorkerFactory, file: URL, scenario: TeamScenario) {
        self.reader = reader; self.file = file; self.scenario = scenario
    }
    func preparePlan(_ plan: TeamPlan) async throws -> TeamPlan {
        preparations += 1
        let prepared = try await reader.preparePlan(plan)
        if preparations == 1 { try "Changed after preparation".write(to: file, atomically: true, encoding: .utf8) }
        return prepared
    }
    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact], budget: TeamBudget) async throws -> any TeamWorker {
        observed.append(contentsOf: subtask.preparedInputs ?? [])
        return ScenarioWorker(name: subtask.title, stage: subtask, inputs: inputs, scenario: scenario, ledger: nil)
    }
}

private actor TeamInputVersion {
    var value: String
    init(_ value: String) { self.value = value }
    func change(_ value: String) { self.value = value }
}
private struct ScenarioWorker: TeamWorker {
    let name: String
    let stage: TeamSubtask
    let inputs: [TeamArtifact]
    let scenario: TeamScenario
    let ledger: ExecutionBudgetLedger?
    func run() async throws -> TeamSubtaskResult {
        if let ledger {
            let reservation = try await ledger.reserve(inputEstimate: 2, outputCap: 2, purpose: .worker)
            await ledger.settle(reservation, inputTokens: 2, outputTokens: 2)
        }
        return await scenario.result(stage, inputs: inputs, ledger: ledger)
    }
}
private struct ScenarioFactory: TeamWorkerFactory {
    let scenario: TeamScenario
    var version: TeamInputVersion? = nil
    var requiresSourceVersion: Bool { version != nil }
    func sourceVersion() async throws -> String? { await version?.value }
    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact], budget: TeamBudget) async throws -> any TeamWorker {
        ScenarioWorker(name: subtask.title, stage: subtask, inputs: inputs, scenario: scenario, ledger: nil)
    }
    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact], budget: TeamBudget,
                    budgetLedger: ExecutionBudgetLedger?) async throws -> any TeamWorker {
        ScenarioWorker(name: subtask.title, stage: subtask, inputs: inputs, scenario: scenario, ledger: budgetLedger)
    }
}
private actor ScenarioVerifier: TeamVerifier {
    var calls = 0
    var ledgerIDs = Set<ObjectIdentifier>()
    let verdicts: [Bool]
    init(_ verdicts: [Bool]) { self.verdicts = verdicts }
    func verify(plan: TeamPlan, artifacts: [TeamArtifact], subtasks: [TeamSubtaskReport]) async -> TeamVerification {
        await verify(plan: plan, artifacts: artifacts, subtasks: subtasks, budgetLedger: nil)
    }
    func verify(plan: TeamPlan, artifacts: [TeamArtifact], subtasks: [TeamSubtaskReport], budgetLedger: ExecutionBudgetLedger?) async -> TeamVerification {
        calls += 1
        if let budgetLedger {
            ledgerIDs.insert(ObjectIdentifier(budgetLedger))
            do {
                let reservation = try await budgetLedger.reserve(inputEstimate: 1, outputCap: 1, purpose: .verifier)
                await budgetLedger.settle(reservation, inputTokens: 1, outputTokens: 1)
            } catch { return TeamVerification(passed: false, summary: "Synthetic unavailable", failureKind: .unavailable) }
        }
        let passed = verdicts[min(calls - 1, verdicts.count - 1)]
        return TeamVerification(passed: passed, summary: passed ? "Verified" : "Content needs revision",
            issues: passed ? [] : ["Correct the final output"], usage: TeamUsage(tokens: 2, inputTokens: 1, outputTokens: 1),
            failureKind: passed ? nil : .acceptance)
    }
}

@Suite("Team assignment and executable policies")
struct TeamAssignmentAndPolicyTests {
    @Test("Explicit IDs survive renaming; missing, disabled and ambiguous name selections never substitute")
    func explicitSelection() throws {
        let id = UUID()
        let renamed = Agent(id: id, name: "Renamed")
        let stage = TeamSubtask(title: "Work", objective: "Work", assigneeID: id)
        #expect(try TeamAgentSelection.resolve(stage, agents: [renamed], availableTools: { _ in [] }).0.id == id)
        #expect(throws: TeamAssignmentError.unavailable) {
            try TeamAgentSelection.resolve(stage, agents: [Agent(name: "Other")], availableTools: { _ in [] })
        }
        var disabled = renamed; disabled.isEnabled = false
        #expect(throws: TeamAssignmentError.unavailable) {
            try TeamAgentSelection.resolve(stage, agents: [disabled], availableTools: { _ in [] })
        }
        let named = TeamSubtask(title: "Work", objective: "Work", assignee: "Duplicate")
        #expect(throws: TeamAssignmentError.ambiguous) {
            try TeamAgentSelection.resolve(named, agents: [Agent(name: "Duplicate"), Agent(name: "Duplicate")], availableTools: { _ in [] })
        }
    }

    @Test("Capability requirements select a capable agent and cannot open a missing tool")
    func capabilitySelection() throws {
        let first = Agent(name: "General")
        let second = Agent(name: "Knowledge")
        let stage = TeamSubtask(title: "Read", objective: "Read", requiredTools: ["knowledge_search"])
        let selected = try TeamAgentSelection.resolve(stage, agents: [first, second]) { $0.id == second.id ? ["knowledge_search"] : [] }
        #expect(selected.0.id == second.id)
        let forbidden = TeamSubtask(title: "Execute", objective: "Execute", requiredTools: ["shell_run"])
        #expect(throws: TeamAssignmentError.unsupportedTools) {
            try TeamAgentSelection.resolve(forbidden, agents: [first, second], availableTools: { _ in ["web_search"] })
        }
    }

    @Test("Model requirements are enforced by the real worker factory before any network request")
    func modelRequirement() async throws {
        let agent = Agent(name: "Specialist", modelName: "chosen-model")
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/assignment", model: "default"), apiKey: "synthetic")
        let factory = DispatcherTeamWorkerFactory(provider: provider, agents: [agent])
        let stage = TeamSubtask(title: "Read", objective: "Read", assigneeID: agent.id, requiredModel: "different-model")
        await #expect(throws: TeamAssignmentError.modelMismatch) { try await factory.preparePlan(TeamPlan(goal: "Work", subtasks: [stage])) }
    }

    @Test("Required tools are checked after skill restriction; allowlisted tools are not requirements")
    func skillRestrictedPreflight() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        let agent = Agent(name: "Reviewer")
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/preflight", model: "fixture"), apiKey: "synthetic")
        let empty = Skill(name: "review", description: "Review", content: "Review", allowedTools: "[]")
        try store.save(empty)
        var stage = TeamSubtask(title: "Review", objective: "Review", assigneeID: agent.id, requiredTools: ["web_search"])
        stage.requiredSkill = "review"
        let restricted = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], skillStore: store, skills: [empty])
        await #expect(throws: TeamError.self) { try await restricted.preparePlan(TeamPlan(goal: "Review", subtasks: [stage])) }
        let permitted = Skill(name: "review", description: "Review", content: "Review", allowedTools: "web_search shell_run")
        try store.save(permitted)
        let available = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], skillStore: store, skills: [permitted])
        let prepared = try await available.preparePlan(TeamPlan(goal: "Review", subtasks: [stage]))
        #expect(prepared.subtasks[0].assigneeID == agent.id)
        let outputSkill = Skill(name: "review", description: "Review", content: "Create package output", outputs: ["scratch/report.json"])
        try store.save(outputSkill)
        let outputFactory = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], skillStore: store, skills: [outputSkill])
        await #expect(throws: TeamError.self) { try await outputFactory.preparePlan(TeamPlan(goal: "Review", subtasks: [stage])) }
        // Merely allowing shell_run does not require or enable it.
        stage.requiredTools = ["shell_run"]
        await #expect(throws: TeamError.self) { try await available.preparePlan(TeamPlan(goal: "Review", subtasks: [stage])) }
    }

    @Test("Required text snapshots are complete, versioned, stage-scoped and rebuilt instead of trusting old extraction")
    func preparedSourceSnapshots() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.txt")
        let text = "开始\r\n" + String(repeating: "证据🙂\n", count: 1_001)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let agent = Agent(name: "Reader")
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/preflight", model: "fixture"), apiKey: "synthetic")
        let factory = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], fileAreaService: files)
        var stage = TeamSubtask(title: "Read", objective: "Read", assigneeID: agent.id, inputFiles: [.init(path: file.path)])
        stage.preparedInputs = [.init(path: file.path, sha256: "forged", content: "FORGED", parser: "untrusted")]
        let unrelated = TeamSubtask(title: "Other", objective: "Other", assigneeID: agent.id)
        var plan = try await factory.preparePlan(TeamPlan(goal: "Read", subtasks: [stage, unrelated]))
        let snapshot = try #require(plan.subtasks[0].preparedInputs?.first)
        #expect(snapshot.content == text && snapshot.sha256.count == 64)
        #expect(plan.subtasks[1].preparedInputs == nil)
        #expect(snapshot.parser.contains("no visual coverage"))
        plan.subtasks[0].inputFiles = [.init(path: file.path, sha256: snapshot.sha256)]
        let same = try await factory.preparePlan(plan)
        #expect(same.subtasks[0].preparedInputs?.first == snapshot)
        try "New source revision".write(to: file, atomically: true, encoding: .utf8)
        await #expect(throws: TeamError.self) { try await factory.preparePlan(plan) }

        let data = try JSONEncoder().encode(stage)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "inputFiles"); legacy.removeValue(forKey: "preparedInputs")
        let decoded = try JSONDecoder().decode(TeamSubtask.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.inputFiles == nil && decoded.preparedInputs == nil)
        let payload: [String: Any] = ["goal": "Read", "subtasks": [["title": "Read", "objective": "Read", "input_files": [["path": file.path, "sha256": snapshot.sha256]], "preparedInputs": [["content": "FORGED"]]]]]
        let parsed = try TeamPlanPayload.decode(String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self))
        #expect(parsed.subtasks[0].inputFiles?.first?.sha256 == snapshot.sha256)
        #expect(parsed.subtasks[0].preparedInputs == nil)
    }

    @Test("Source snapshots match worker and persisted plan, including approved metadata edits", arguments: [false, true])
    func sourceSnapshotExecutionMatchesPersistence(approvedEdit: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.txt")
        try "Original source".write(to: file, atomically: true, encoding: .utf8)
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/preflight", model: "fixture"), apiKey: "synthetic")
        let reader = DispatcherTeamWorkerFactory(provider: provider, agents: [Agent(name: "Reader")],
            fileAreaService: FileAreaService(baseDirectory: root).scoped(to: [root]))
        let factory = SnapshotScenarioFactory(reader: reader, file: file, scenario: TeamScenario())
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue)
        let stage = TeamSubtask(title: "Read", objective: "Read", inputFiles: [.init(path: file.path)])
        let gate: TeamPlanGate?
        if approvedEdit {
            gate = { _, plan in
                var edited = plan; edited.subtasks[0].title = "Approved title edit"
                return .approve(edited)
            }
        } else { gate = nil }
        let report = try await TeamRunTool(factory: factory, store: store, planGate: gate).run(plan: TeamPlan(goal: "Read", subtasks: [stage]), parentTaskID: nil)
        #expect(report.status == .completed)
        #expect(await factory.preparations == (approvedEdit ? 2 : 1))
        let observed = await factory.observed
        let saved = try #require(try await store.task(id: report.taskID))
        #expect(observed.first?.content == "Original source")
        #expect(saved.plan.subtasks[0].preparedInputs == observed)
        // Retrying a node preserves the source requirement and pins its observed version,
        // but never copies the extraction body as a newly prepared source.
        let patch = TeamPlanPatch.retrySubtask(id: stage.id, feedback: "Recheck", additionalSteps: 1)
        let retried = try saved.plan.applying(patch, budget: .default, maxSubtasks: TeamPlanValidator.maximumSubtasks,
            pendingSubtaskIDs: []).plan
        #expect(retried.subtasks.last?.inputFiles?.first?.sha256 == observed.first?.sha256)
        #expect(retried.subtasks.last?.preparedInputs == nil)
    }

    @Test("Rejected automatic revision preparation never publishes a DAG absent from the stored plan")
    func failedRevisionPreparationKeepsPlanConsistent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.txt")
        try "Original source".write(to: file, atomically: true, encoding: .utf8)
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/preflight", model: "fixture"), apiKey: "synthetic")
        let reader = DispatcherTeamWorkerFactory(provider: provider, agents: [Agent(name: "Reader")],
            fileAreaService: FileAreaService(baseDirectory: root).scoped(to: [root]))
        let factory = SnapshotScenarioFactory(reader: reader, file: file, scenario: TeamScenario())
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue)
        let stage = TeamSubtask(title: "Read", objective: "Read", inputFiles: [.init(path: file.path)])
        let plan = TeamPlan(goal: "Read", subtasks: [stage], workflow: .pipeline, automation: .init(maxRevisionRounds: 1))
        let report = try await TeamRunTool(factory: factory, store: store, verifier: ScenarioVerifier([false])).run(plan: plan, parentTaskID: nil)
        let saved = try #require(try await store.task(id: report.taskID))
        #expect(report.status == .failed && saved.plan.subtasks.count == 1)
        #expect((saved.plan.automaticRevisionCount ?? 0) == 0)
        #expect(report.finalDeliverableSubtaskIDs == [stage.id])
        #expect(report.subtasks.map(\.id) == saved.plan.subtasks.map(\.id))
        #expect(saved.plan.subtasks[0].preparedInputs?.first?.content == "Original source")
        #expect(report.errors.contains { $0.contains("Automatic revision could not be prepared") })
    }

    @Test("Unsupported, missing, binary, empty, oversized and out-of-scope required inputs block before workers start")
    func invalidRequiredSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileAreaService(baseDirectory: root).scoped(to: [root])
        let agent = Agent(name: "Reader")
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/preflight", model: "fixture"), apiKey: "synthetic")
        let factory = DispatcherTeamWorkerFactory(provider: provider, agents: [agent], fileAreaService: files)
        try Data([0, 1, 2]).write(to: root.appendingPathComponent("binary.txt"))
        try "".write(to: root.appendingPathComponent("empty.txt"), atomically: true, encoding: .utf8)
        try String(repeating: "x", count: 8_001).write(to: root.appendingPathComponent("large.txt"), atomically: true, encoding: .utf8)
        try "Text must not masquerade as Office".write(to: root.appendingPathComponent("source.pptx"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: root.appendingPathComponent("large.txt"))
        for path in ["source.pptx", "missing.txt", "binary.txt", "empty.txt", "large.txt", "link.txt", "../outside.txt"] {
            let stage = TeamSubtask(title: "Read", objective: "Read", assigneeID: agent.id,
                inputFiles: [.init(path: root.appendingPathComponent(path).path)])
            let report = try await TeamRunTool(factory: factory).run(plan: TeamPlan(goal: "Read", subtasks: [stage]), parentTaskID: nil)
            #expect(report.status == .failed && report.usage == .zero)
            #expect(report.subtasks.allSatisfy { $0.outcome == .blocked && $0.assignment == nil })
            #expect(report.errors.contains { $0.contains("No workers were started") })
        }
    }

    @Test("Structured checks inspect actual artifacts and fail on malformed JSON or missing evidence")
    func executableAcceptance() throws {
        let stage = TeamSubtask(title: "Report", objective: "Report")
        let schema = #"{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"],"additionalProperties":false}"#
        let plan = TeamPlan(goal: "JSON report", subtasks: [stage], checks: [
            .init(kind: .jsonSchema, value: schema), .init(kind: .evidenceCount, minimum: 1),
            .init(kind: .artifactCount, minimum: 1), .init(kind: .textContains, value: "true")])
        try TeamPlanValidator.validate(plan, budget: .default)
        let artifact = TeamArtifact(taskID: UUID(), subtaskID: stage.id, kind: "report", title: "Report", content: #"{"ok":true}"#, producer: "Synthetic")
        let report = TeamSubtaskReport(id: stage.id, title: "Report", role: "researcher", outcome: .succeeded, summary: "Done", evidence: ["Source"])
        let checks = TeamDeterministicAcceptance.evaluate(plan: plan, artifacts: [artifact], subtasks: [report])
        #expect(checks.allSatisfy { $0.passed })
        let invalid = TeamArtifact(taskID: artifact.taskID, subtaskID: stage.id, kind: "report", title: "Report", content: "not JSON", producer: "Synthetic")
        #expect(TeamDeterministicAcceptance.evaluate(plan: plan, artifacts: [invalid], subtasks: []).contains { !$0.passed })
    }

    @Test("Tool payloads wire stable assignment, conditions, checks and bounded revisions but cannot inject checkpoints")
    func payloadPolicies() throws {
        let id = UUID()
        let json = """
        {"goal":"Choose a branch","workflow":"custom","max_revision_rounds":1,"rationale":"Different expertise",
          "checks":[{"kind":"artifactCount","minimum":1}],"reuseCheckpoint":{"subtasks":[]},"subtasks":[
          {"key":"decision","title":"Decision","objective":"Decide","agent_id":"\(id)","required_tools":["web_search"]},
          {"key":"branch","title":"Branch","objective":"Work","depends_on":["decision"],
           "run_if":{"subtask":"decision","artifact_title":"Decision","json_pointer":"/run","equals_json":"true"}}]}
        """
        let plan = try TeamPlanPayload.decode(json)
        try TeamPlanValidator.validate(plan, budget: .default)
        #expect(plan.subtasks[0].assigneeID == id)
        #expect(plan.subtasks[1].runCondition?.subtaskID == plan.subtasks[0].id)
        #expect(plan.automation?.maxRevisionRounds == 1 && plan.reuseCheckpoint == nil)
    }

    @Test("Team guidance advertises build execution only when the parent actually provides it")
    func verificationGuidanceRespectsHost() {
        let headless = DispatcherToolFactory.buildToolPromptModules(teamToolAvailable: true,
            availableToolNames: ["team_run", "team_verify"]).map(\.text).joined()
        #expect(!headless.contains("project_build"))
        let foreground = DispatcherToolFactory.buildToolPromptModules(teamToolAvailable: true, permissionMode: .dangerFullAccess,
            availableToolNames: ["team_run", "team_verify", "project_build"], taskAllowsHostChecks: true).map(\.text).joined()
        #expect(foreground.contains("project_build"))
    }
}

@Suite("Team partial continuation and conditional execution")
struct TeamContinuationTests {
    private func setup() throws -> TeamTaskStore {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        return TeamTaskStore(databaseQueue: queue)
    }
    private func stages() -> [TeamSubtask] {
        let first = TeamSubtask(title: "A", objective: "A", estimatedTokens: 4)
        return [first, .init(title: "B", objective: "B", dependsOn: [first.id], estimatedTokens: 4),
                .init(title: "C", objective: "C", estimatedTokens: 4)]
    }

    @Test("Read-only continuation reuses completed branches and preserves their original observation dates")
    func partialContinuation() async throws {
        let store = try setup(); let scenario = TeamScenario(failFirst: ["B"])
        let plan = TeamPlan(goal: "Finish all stages", subtasks: stages(), workflow: .custom)
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), store: store, verifier: ScenarioVerifier([true]))
        let first = try await tool.run(plan: plan, parentTaskID: nil)
        let record = try #require(try await store.task(id: first.taskID))
        #expect(record.retryAction == .resume)
        let next = try await tool.retry(plan: record.plan, parentTaskID: first.taskID, revisionTitle: nil)
        #expect(next.status == .completed)
        #expect(await scenario.calls == ["A": 1, "B": 2, "C": 1])
        let cached = try #require(next.subtasks.first { $0.title == "A" })
        #expect(cached.reusedFromTaskID == first.taskID && cached.usage.tokens == 0)
        #expect(cached.observedAt == first.subtasks.first { $0.title == "A" }?.observedAt)
    }

    @Test("Changed workspace inputs invalidate completed-node reuse")
    func inputInvalidation() async throws {
        let store = try setup(); let scenario = TeamScenario(failFirst: ["B"]); let version = TeamInputVersion("v1")
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario, version: version), store: store)
        let first = try await tool.run(plan: TeamPlan(goal: "Finish", subtasks: stages()), parentTaskID: nil)
        let saved = try #require(try await store.task(id: first.taskID))
        await version.change("v2")
        let next = try await tool.retry(plan: saved.plan, parentTaskID: first.taskID, revisionTitle: nil)
        #expect(await scenario.calls == ["A": 2, "B": 2, "C": 2])
        #expect(next.reuseInvalidated == true)
        #expect(try await store.task(id: next.taskID)?.report?.reuseInvalidated == true)
    }

    @Test("A tampered cached artifact invalidates that node and its dependents")
    func tamperedCheckpoint() async throws {
        let store = try setup(); let scenario = TeamScenario(failFirst: ["B"])
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), store: store)
        let first = try await tool.run(plan: TeamPlan(goal: "Finish", subtasks: stages()), parentTaskID: nil)
        let saved = try #require(try await store.task(id: first.taskID))
        var retry = try await store.planForRetry(id: first.taskID, expectedPlan: saved.plan, revisionTitle: nil)
        let checkpoint = try #require(retry.reuseCheckpoint)
        let bad = checkpoint.artifacts.map { artifact in
            artifact.title == "A" ? TeamArtifact(id: artifact.id, taskID: artifact.taskID, subtaskID: artifact.subtaskID,
                kind: artifact.kind, title: artifact.title, content: "Tampered", producer: artifact.producer,
                contentDigest: artifact.contentDigest) : artifact
        }
        retry.reuseCheckpoint = TeamReuseCheckpoint(sourceTaskID: checkpoint.sourceTaskID, sourceVersion: checkpoint.sourceVersion,
            observedAt: checkpoint.observedAt, subtasks: checkpoint.subtasks, artifacts: bad)
        _ = try await tool.run(plan: retry, parentTaskID: first.taskID)
        #expect(await scenario.calls == ["A": 2, "B": 2, "C": 1])
    }

    @Test("Conditional branches skip unselected work and a join consumes the selected branch")
    func branchingJoin() async throws {
        let decision = TeamSubtask(title: "Decision", objective: "Decide", estimatedTokens: 4)
        let yes = TeamSubtask(title: "Yes", objective: "Yes", dependsOn: [decision.id], estimatedTokens: 4,
            runCondition: .init(subtaskID: decision.id, artifactTitle: "Decision", jsonPointer: "/run", equalsJSON: "true"))
        let no = TeamSubtask(title: "No", objective: "No", dependsOn: [decision.id], estimatedTokens: 4,
            runCondition: .init(subtaskID: decision.id, artifactTitle: "Decision", jsonPointer: "/run", equalsJSON: "false"))
        let join = TeamSubtask(title: "Join", objective: "Join", dependsOn: [yes.id, no.id], estimatedTokens: 4)
        let scenario = TeamScenario(content: ["Decision": #"{"run":true}"#])
        let report = try await TeamRunTool(factory: ScenarioFactory(scenario: scenario), verifier: ScenarioVerifier([true]))
            .run(plan: TeamPlan(goal: "Choose", subtasks: [decision, yes, no, join], workflow: .custom), parentTaskID: nil)
        #expect(report.status == .completed)
        let calls = await scenario.calls
        #expect(calls["No"] == nil && calls["Join"] == 1)
        #expect(report.subtasks.first { $0.id == no.id }?.outcome == .skipped)
        #expect(await scenario.inputs["Join"] == [decision.id, yes.id])
    }

    @Test("Malformed branch data fails closed without launching conditional work")
    func malformedDecision() async throws {
        let decision = TeamSubtask(title: "Decision", objective: "Decide", estimatedTokens: 4)
        let work = TeamSubtask(title: "Work", objective: "Work", dependsOn: [decision.id], estimatedTokens: 4,
            runCondition: .init(subtaskID: decision.id, artifactTitle: "Decision", jsonPointer: "/run", equalsJSON: "true"))
        let scenario = TeamScenario(content: ["Decision": "not JSON"])
        let report = try await TeamRunTool(factory: ScenarioFactory(scenario: scenario))
            .run(plan: TeamPlan(goal: "Choose", subtasks: [decision, work], workflow: .custom), parentTaskID: nil)
        #expect(report.status == .failed && report.subtasks.last?.outcome == .failed)
        #expect(await scenario.calls["Work"] == nil)
    }

    @Test("Manual revision retains programmatic acceptance and binds checks to the replacement deliverable")
    func revisionRetainsChecks() async throws {
        let store = try setup()
        let stage = TeamSubtask(title: "Initial", objective: "Deliver", estimatedTokens: 4)
        let plan = TeamPlan(goal: "Deliver required content", subtasks: [stage],
            checks: [.init(kind: .textContains, subtaskID: stage.id, value: "REQUIRED")])
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/unused-check", model: "test"), apiKey: "synthetic")
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: TeamScenario()), store: store,
            verifier: DispatcherTeamVerifier(provider: provider))
        let first = try await tool.run(plan: plan, parentTaskID: nil)
        let saved = try #require(try await store.task(id: first.taskID))
        #expect(saved.retryAction == .revise)
        let next = try await store.planForRetry(id: first.taskID, expectedPlan: saved.plan, revisionTitle: "Revise")
        #expect(next.checks?.first?.kind == .textContains && next.checks?.first?.value == "REQUIRED")
        #expect(next.checks?.first?.subtaskID == next.subtasks.first?.id)
    }

    @Test("Usage statistics read current-space metadata and compute even-sample medians")
    func executionStatistics() async throws {
        let store = try setup(); let stage = TeamSubtask(title: "Work", objective: "Work")
        let plan = TeamPlan(goal: "Statistics", subtasks: [stage], workflow: .parallel)
        for (tokens, seconds, status) in [(10, 2.0, TeamTaskStatus.completed), (30, 10.0, .failed)] {
            let report = TeamTaskReport(taskID: UUID(), goal: plan.goal, status: status, subtasks: [], artifacts: [],
                usage: TeamUsage(tokens: tokens, duration: seconds), openQuestions: [], errors: [], startedAt: Date(), finishedAt: Date())
            try await store.save(plan: plan, report: report)
        }
        let statistics = try await store.executionStatistics()
        let sample = try #require(statistics.first)
        #expect(sample.workflow == .parallel && sample.attempts == 2 && sample.completed == 1)
        #expect(sample.medianTokens == 20 && sample.medianSeconds == 6)
    }
}

@Suite("Bounded team revision")
struct TeamAutomaticRevisionTests {
    @Test("Content rejection triggers a complete revision and reuses the original ledger and deadline", arguments: [TeamWorkflow.parallel, .pipeline, .review])
    func revisionSuccess(workflow: TeamWorkflow) async throws {
        let scenario = TeamScenario(); let verifier = ScenarioVerifier([false, true])
        let count = workflow == .review ? 3 : 1
        let stages = (0..<count).map { TeamSubtask(title: "Stage \($0)", objective: "Work", estimatedTokens: 4) }
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue)
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), store: store, verifier: verifier)
        let report = try await tool.run(plan: TeamPlan(goal: "Deliver", subtasks: stages, workflow: workflow,
            automation: .init(maxRevisionRounds: 2)), parentTaskID: nil)
        #expect(report.status == .completed)
        #expect(await verifier.calls == 2)
        let workerLedgers = await scenario.ledgerIDs
        let verifierLedgers = await verifier.ledgerIDs
        #expect(workerLedgers == verifierLedgers)
        let saved = try #require(try await store.task(id: report.taskID))
        #expect(saved.plan.automaticRevisionCount == 1 && saved.plan.subtasks.count == count + 1)
        let finalStage = try #require(saved.plan.subtasks.last)
        #expect(report.finalDeliverableSubtaskIDs == [finalStage.id])
        #expect(report.errors.isEmpty)
    }

    @Test("Repeated rejection stops at the declared revision limit")
    func revisionLimit() async throws {
        let verifier = ScenarioVerifier([false]); let scenario = TeamScenario()
        let report = try await TeamRunTool(factory: ScenarioFactory(scenario: scenario), verifier: verifier)
            .run(plan: TeamPlan(goal: "Deliver", subtasks: [.init(title: "Initial", objective: "Work", estimatedTokens: 4)],
                workflow: .pipeline, automation: .init(maxRevisionRounds: 2)), parentTaskID: nil)
        #expect(report.status == .failed && report.subtasks.count == 3)
        #expect(await verifier.calls == 3)
        #expect(await scenario.ledgerIDs.count == 1)
    }

    @Test("Automatic revisions cannot replay a write-capable team")
    func noAutomaticWrites() async throws {
        let scenario = TeamScenario()
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), allowsWrites: true)
        await #expect(throws: TeamError.retryUnavailable) {
            try await tool.run(plan: TeamPlan(goal: "Write", subtasks: [.init(title: "Write", objective: "Write")],
                automation: .init(maxRevisionRounds: 1)), parentTaskID: nil)
        }
        #expect(await scenario.calls.isEmpty)
    }

    @Test("Automatic revisions stop when the original shared token budget is exhausted")
    func originalBudgetIsNotReset() async throws {
        let scenario = TeamScenario(); let verifier = ScenarioVerifier([false])
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), verifier: verifier,
            budget: TeamBudget(maxTokens: 12))
        let report = try await tool.run(plan: TeamPlan(goal: "Deliver", subtasks: [
            .init(title: "Initial", objective: "Work", estimatedTokens: 4)], workflow: .pipeline,
            automation: .init(maxRevisionRounds: 2)), parentTaskID: nil)
        #expect(report.status == .failed && report.usage.tokens <= 12)
        #expect(await verifier.calls == 2)
        let calls = await scenario.calls.values.reduce(0, +)
        #expect(calls == 2)
    }
}

private actor ProjectReceiptFixture: TeamProjectCheckProviding {
    var available = Set<String>()
    func allow(_ id: String) { available.insert(id) }
    func hasVerifiedCheck(identity: String) async -> Bool { available.contains(identity) }
}

private final class TeamCheckProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let result: [String: Any] = ["choices": [["message": ["role": "assistant", "content": #"{"passed":true,"summary":"Verified final output","issues":[]}"#], "finish_reason": "stop"]],
            "usage": ["prompt_tokens": 1, "completion_tokens": 1]]
        if let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]),
           let data = try? JSONSerialization.data(withJSONObject: result) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@Suite("Team project receipts and reverification")
struct TeamProjectAcceptanceTests {
    @Test("An exact real check receipt must still match the current project version and other required checks")
    func realReceiptVersionBinding() async throws {
        let fixture = try CodingWorkflowTests.Fixture(); defer { try? FileManager.default.removeItem(at: fixture.base) }
        _ = try fixture.file("source.txt", "initial")
        let runtime = fixture.runtime()
        try await runtime.begin(request: "Verify this project")
        let version = try fixture.reader.revision()
        var receipt = CodingVerification(runID: runtime.runID, action: "swift_test", directory: fixture.reader.root.path,
            exitCode: 0, succeeded: true, inputRevision: version, outputRevision: version, logPath: "synthetic.log", diagnostics: [])
        receipt.checkID = "exact-filter"
        try await runtime.recordVerification(receipt)
        #expect(await runtime.hasVerifiedCheck(identity: "exact-filter"))
        #expect(await !runtime.hasVerifiedCheck(identity: "other-filter"))
        try await runtime.updateNotes([:], requiredChecks: [.init(id: "required-filter", action: "swift_test", argumentsJSON: "{}")])
        #expect(await !runtime.hasVerifiedCheck(identity: "exact-filter"))
        receipt.checkID = "required-filter"; try await runtime.recordVerification(receipt)
        #expect(await runtime.hasVerifiedCheck(identity: "exact-filter"))
        _ = try fixture.file("source.txt", "changed")
        #expect(await !runtime.hasVerifiedCheck(identity: "exact-filter"))
    }

    @Test("A parent can supply an approved check receipt then reverify without replaying a worker")
    func reverifyAfterReceipt() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TeamCheckProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/team-check", model: "test"), apiKey: "synthetic", session: session)
        let checks = ProjectReceiptFixture(); let scenario = TeamScenario()
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue)
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: scenario), store: store,
            verifier: DispatcherTeamVerifier(provider: provider, projectChecks: checks))
        let plan = TeamPlan(goal: "Deliver", subtasks: [.init(title: "Only", objective: "Work", estimatedTokens: 4)],
            checks: [.init(kind: .projectCheck, value: "exact-check")])
        let first = try await tool.run(plan: plan, parentTaskID: nil)
        #expect(first.status == .failed && first.verification?.failureKind == .evidence)
        await checks.allow("exact-check")
        let verifier = try #require(tool.reverifyTool)
        let result = try await verifier.execute(argumentsJSON: "{\"task_id\":\"\(first.taskID)\"}")
        #expect(result.contains("Status: completed"))
        #expect(await scenario.calls == ["Only": 1])
        let saved = try #require(try await store.task(id: first.taskID))
        #expect(saved.status == .completed && saved.report?.checks?.first?.passed == true)
        #expect((saved.report?.usage.tokens ?? 0) > first.usage.tokens)
    }

    @Test("Deleted tasks fail reverification before spending another model request")
    func deletedReverification() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue); let verifier = ScenarioVerifier([true])
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: TeamScenario()), store: store, verifier: verifier)
        let report = try await tool.run(plan: TeamPlan(goal: "Work", subtasks: [.init(title: "One", objective: "Work")]), parentTaskID: nil)
        try await store.delete(id: report.taskID)
        let reverify = try #require(tool.reverifyTool)
        await #expect(throws: TeamReverificationError.unavailable) {
            try await reverify.execute(argumentsJSON: "{\"task_id\":\"\(report.taskID)\"}")
        }
        #expect(await verifier.calls == 1)
        #expect(try await store.task(id: report.taskID) == nil)
    }

    @Test("Repeated reverification cannot reset the team's local token budget")
    func reverifyBudgetIsNotReset() async throws {
        let verifier = ScenarioVerifier([true])
        let tool = TeamRunTool(factory: ScenarioFactory(scenario: TeamScenario()), verifier: verifier, budget: TeamBudget(maxTokens: 10))
        let report = try await tool.run(plan: TeamPlan(goal: "Work", subtasks: [
            .init(title: "One", objective: "Work", estimatedTokens: 4)]), parentTaskID: nil)
        let reverify = try #require(tool.reverifyTool)
        let arguments = "{\"task_id\":\"\(report.taskID)\"}"
        _ = try await reverify.execute(argumentsJSON: arguments)
        _ = try await reverify.execute(argumentsJSON: arguments)
        await #expect(throws: BudgetError.tokensExhausted) { try await reverify.execute(argumentsJSON: arguments) }
        #expect(await verifier.calls == 3)
    }

    @Test("Verification cancellation is scoped to the task's space")
    func verificationCancellationIsolation() async throws {
        let registry = TeamRunRegistry(); let id = UUID(); let runID = UUID()
        let task = Task<TeamVerification, Error> {
            try await Task.sleep(for: .seconds(30))
            return TeamVerification(passed: true, summary: "Unexpected")
        }
        await registry.registerVerification(task, id: runID, taskID: id, space: .personal)
        #expect(await registry.cancel(taskID: id, space: .work) == false)
        #expect(!task.isCancelled)
        #expect(await registry.cancel(taskID: id, space: .personal))
        await #expect(throws: CancellationError.self) { try await task.value }
        await registry.unregisterVerification(id: runID, taskID: id, space: .personal)
        #expect(await registry.isRunning(taskID: id, space: .personal) == false)
    }
}
