import Foundation
import GRDB
import Testing
@testable import AgRoomCore

private actor WorkflowHandoffs {
    var starts: [UUID] = []
    var inputs: [UUID: Set<UUID>] = [:]
    var statuses: [TeamTaskStatus] = []

    func started(_ id: UUID, inputs artifacts: [TeamArtifact]) {
        starts.append(id)
        inputs[id] = Set(artifacts.map(\.subtaskID))
    }
    func observed(_ status: TeamTaskStatus) { statuses.append(status) }
}

private struct WorkflowWorker: TeamWorker {
    let name: String
    let result: TeamSubtaskResult
    func run() async throws -> TeamSubtaskResult { result }
}

private struct WorkflowFactory: TeamWorkerFactory {
    let handoffs: WorkflowHandoffs

    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact],
                    budget: TeamBudget) async throws -> any TeamWorker {
        await handoffs.started(subtask.id, inputs: inputs)
        return WorkflowWorker(name: subtask.title, result: TeamSubtaskResult(subtaskID: subtask.id,
            summary: subtask.role == .reviewer ? "Review completed; defects require revision" : "Stage completed",
            artifacts: [.init(title: subtask.title, content: "Complete material for \(subtask.title)")],
            evidence: ["Synthetic evidence for \(subtask.id)"]))
    }
}

private struct WorkflowVerifier: TeamVerifier {
    func verify(plan: TeamPlan, artifacts: [TeamArtifact], subtasks: [TeamSubtaskReport]) async -> TeamVerification {
        #expect(artifacts.contains { plan.deliverableSubtaskIDs.contains($0.subtaskID) })
        return TeamVerification(passed: true, summary: "Final deliverable checked")
    }
}

@Suite("Team named workflows")
struct TeamWorkflowTests {
    @Test("A pipeline payload wires handoffs and carries all ancestors through actual execution")
    func pipelineHandoffs() async throws {
        let plan = try TeamPlanPayload.decode(#"""
        {"goal":"Prepare a grounded report","workflow":"pipeline","subtasks":[
          {"title":"Gather","objective":"Collect evidence"},
          {"title":"Analyze","objective":"Analyze evidence"},
          {"title":"Deliver","objective":"Write the report"}]}
        """#)
        let handoffs = WorkflowHandoffs()
        let tool = TeamRunTool(factory: WorkflowFactory(handoffs: handoffs), verifier: WorkflowVerifier())
        let report = try await tool.run(plan: plan, parentTaskID: nil)
        #expect(report.status == .completed)
        #expect(await handoffs.starts == plan.subtasks.map(\.id))
        #expect(await handoffs.inputs[plan.subtasks[2].id] == Set(plan.subtasks.prefix(2).map(\.id)))
        #expect(plan.deliverableSubtaskIDs == [plan.subtasks[2].id])
        let final = try #require(report.artifacts.first { $0.subtaskID == plan.subtasks[2].id })
        let read = try await tool.artifactReadTool.execute(argumentsJSON: "{\"artifact_id\":\"\(final.id)\"}")
        #expect(read.contains("Complete material for Deliver"))
        let manifest = try await tool.artifactReadTool.execute(argumentsJSON: "{\"task_id\":\"\(report.taskID)\"}")
        #expect(manifest.contains(final.id.uuidString))
    }

    @Test("Draft, critique and revision execute once in order; critique findings do not block revision")
    func reviewStages() async throws {
        let handoffs = WorkflowHandoffs()
        let plan = TeamPlan(goal: "Produce a reviewed report", subtasks: [
            .init(title: "Draft", objective: "Draft"), .init(title: "Critique", objective: "Critique"),
            .init(title: "Revision", objective: "Revise")], workflow: .review)
        let coordinator = TeamCoordinator(plan: plan, factory: WorkflowFactory(handoffs: handoffs),
            verifier: WorkflowVerifier(), onReport: { await handoffs.observed($0.status) })
        let report = try await coordinator.run()
        #expect(report.status == .completed)
        #expect(await handoffs.starts == plan.subtasks.map(\.id))
        #expect(report.subtasks[1].role == "reviewer")
        #expect(report.subtasks[1].summary.contains("defects"))
        #expect(await handoffs.inputs[plan.subtasks[2].id] == Set(plan.subtasks.prefix(2).map(\.id)))
        #expect(await handoffs.statuses.contains(.verifying))
        #expect(await handoffs.statuses.last == .completed)
    }

    @Test("Confirmed custom joint review exchanges both critiques and rechecks the same revision without sibling leakage")
    func jointReviewHandoffs() async throws {
        let draft = TeamSubtask(title: "Draft", objective: "Produce versioned draft")
        let reviewA = TeamSubtask(title: "Review A", objective: "Review draft independently", role: .reviewer, dependsOn: [draft.id])
        let reviewB = TeamSubtask(title: "Review B", objective: "Review draft independently", role: .reviewer, dependsOn: [draft.id])
        let revision = TeamSubtask(title: "Revision", objective: "Respond to each finding and produce a complete revision",
            dependsOn: [reviewA.id, reviewB.id])
        let finalA = TeamSubtask(title: "Recheck A", objective: "Approve or dispute the exact revision artifact version", role: .reviewer, dependsOn: [revision.id])
        let finalB = TeamSubtask(title: "Recheck B", objective: "Approve or dispute the exact revision artifact version", role: .reviewer, dependsOn: [revision.id])
        let tasks = [draft, reviewA, reviewB, revision, finalA, finalB]
        let a = UUID(), b = UUID()
        let spec = TurnExecutionSpec.team(.custom, [
            .init(agentID: a), .init(agentID: a, role: .reviewer, predecessors: [0]),
            .init(agentID: b, role: .reviewer, predecessors: [0]), .init(agentID: a, predecessors: [1, 2]),
            .init(agentID: a, role: .reviewer, predecessors: [3]), .init(agentID: b, role: .reviewer, predecessors: [3])])
        let plan = try spec.binding(TeamPlan(goal: "Joint review with bounded rechecks", subtasks: tasks, workflow: .custom))
        let handoffs = WorkflowHandoffs()
        let report = try await TeamRunTool(factory: WorkflowFactory(handoffs: handoffs), verifier: WorkflowVerifier()).run(plan: plan, parentTaskID: nil)
        #expect(report.status == .completed)
        #expect(await handoffs.inputs[reviewA.id] == [draft.id])
        #expect(await handoffs.inputs[reviewB.id] == [draft.id])
        #expect(await handoffs.inputs[revision.id] == [draft.id, reviewA.id, reviewB.id])
        let revisedInputs: Set<UUID> = [draft.id, reviewA.id, reviewB.id, revision.id]
        #expect(await handoffs.inputs[finalA.id] == revisedInputs)
        #expect(await handoffs.inputs[finalB.id] == revisedInputs)
        #expect(await handoffs.starts.count == tasks.count)
        #expect(!plan.allowsFileWrites(for: reviewA) && !plan.allowsFileWrites(for: finalB))
        // Successful execution/handoffs alone do not establish semantic agreement.
    }

    @Test("Invalid workflow graphs fail before any worker starts", arguments: [TeamWorkflow.parallel, .pipeline, .review])
    func rejectsInvalidGraph(workflow: TeamWorkflow) async throws {
        let first = TeamSubtask(title: "First", objective: "First")
        let second = TeamSubtask(title: "Second", objective: "Second", dependsOn: [first.id])
        var tasks = [first, second]
        if workflow == .pipeline { tasks[0].dependsOn = [second.id] }
        let handoffs = WorkflowHandoffs()
        let tool = TeamRunTool(factory: WorkflowFactory(handoffs: handoffs))
        await #expect(throws: TeamError.self) {
            try await tool.run(plan: TeamPlan(goal: "Invalid", subtasks: tasks, workflow: workflow), parentTaskID: nil)
        }
        #expect(await handoffs.starts.isEmpty)
    }

    @Test("Custom DAG handoffs include ancestors but exclude an unrelated sibling")
    func dependencyVisibility() async throws {
        let source = TeamSubtask(title: "Source", objective: "Source")
        let sibling = TeamSubtask(title: "Unrelated", objective: "Unrelated")
        let middle = TeamSubtask(title: "Middle", objective: "Middle", dependsOn: [source.id])
        let final = TeamSubtask(title: "Final", objective: "Final", dependsOn: [middle.id])
        let plan = TeamPlan(goal: "DAG", subtasks: [source, sibling, middle, final], workflow: .custom)
        let handoffs = WorkflowHandoffs()
        _ = try await TeamRunTool(factory: WorkflowFactory(handoffs: handoffs)).run(plan: plan, parentTaskID: nil)
        #expect(await handoffs.inputs[final.id] == [source.id, middle.id])
        #expect(await handoffs.inputs[sibling.id]?.isEmpty == true)
    }

    @Test("Named workflows persist and old snapshots retain their original DAG")
    func persistenceAndLegacyCompatibility() async throws {
        let first = TeamSubtask(title: "First", objective: "First")
        let legacy = TeamPlan(goal: "Legacy", subtasks: [first,
            .init(title: "Second", objective: "Second", dependsOn: [first.id])])
        let oldData = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: oldData, as: UTF8.self).contains("workflow"))
        #expect(try JSONDecoder().decode(TeamPlan.self, from: oldData) == legacy)
        #expect(try legacy.preparingWorkflow() == legacy)
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let store = TeamTaskStore(databaseQueue: queue)
        let plan = TeamPlan(goal: "Persist pipeline", subtasks: legacy.subtasks, workflow: .pipeline)
        let tool = TeamRunTool(factory: WorkflowFactory(handoffs: WorkflowHandoffs()), store: store)
        let report = try await tool.run(plan: plan, parentTaskID: nil)
        let saved = try #require(try await store.task(id: report.taskID))
        #expect(saved.plan.workflow == .pipeline)
        #expect(saved.plan.subtasks[1].dependsOn == [first.id])
    }

    @Test("Review workers expose the write tool only in the final stage, with the usual approval tool")
    func reviewWriteSurface() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/workflow", model: "test"), apiKey: "synthetic")
        let factory = DispatcherTeamWorkerFactory(provider: provider, agents: [Agent(name: "Specialist")],
            parentPermissionPolicy: PermissionPolicy(mode: .dangerFullAccess, fileAreaPolicy: nil), writeRoot: root, teamWritesEnabled: true)
        let plan = try TeamPlan(goal: "Review", subtasks: [
            .init(title: "Draft", objective: "Draft"), .init(title: "Review", objective: "Review"),
            .init(title: "Revision", objective: "Revise")], workflow: .review).preparingWorkflow()
        for (index, subtask) in plan.subtasks.enumerated() {
            let worker = try #require(try await factory.makeWorker(taskID: UUID(), plan: plan,
                subtask: subtask, inputs: [], budget: .default) as? DispatcherTeamWorker)
            let names = try #require(worker.engine.requestReport.availableToolNames)
            #expect(names.contains("team_write") == (index == 2))
            #expect(!names.contains("shell_run") && !names.contains("team_run"))
        }
    }

    @Test("Artifact-reading guidance appears only when that tool is actually available")
    func artifactGuidanceAvailability() {
        let without = DispatcherToolFactory.buildToolPromptModules(teamToolAvailable: true, availableToolNames: ["team_run"])
        #expect(!without.map(\.text).joined().contains("team_read_artifact"))
        let with = DispatcherToolFactory.buildToolPromptModules(teamToolAvailable: true,
            availableToolNames: ["team_run", "team_read_artifact"])
        #expect(with.map(\.text).joined().contains("team_read_artifact"))
    }

    @Test("Independent verification receives complete staged outputs including custom reviews", arguments: [TeamWorkflow.review, .custom])
    func completeStageVerification(workflow: TeamWorkflow) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WorkflowVerifierProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let provider = CloudProvider(config: .init(name: "Synthetic", endpoint: "http://localhost/verify", model: "test"),
            apiKey: "synthetic", session: session)
        var plan = try TeamPlan(goal: "Revise the draft", subtasks: [
            .init(title: "Report", objective: "Draft"), .init(title: "Report", objective: "Review"),
            .init(title: "Report", objective: "Revise")], workflow: workflow).preparingWorkflow()
        if workflow == .custom {
            plan.subtasks[1].dependsOn = [plan.subtasks[0].id]
            plan.subtasks[2].dependsOn = [plan.subtasks[1].id]
        }
        let artifacts = plan.subtasks.enumerated().map { index, stage in
            TeamArtifact(taskID: UUID(), subtaskID: stage.id, kind: "report", title: "Report",
                content: index == 2 ? String(repeating: "x", count: 4_000) + "COMPLETE_FINAL_TAIL" : "EARLIER_DRAFT_ISSUE",
                producer: "Synthetic")
        }
        let reports = plan.subtasks.map { TeamSubtaskReport(id: $0.id, title: $0.title, role: $0.role.rawValue,
            outcome: .succeeded, summary: "Complete", evidence: ["Synthetic source"]) }
        let verdict = await DispatcherTeamVerifier(provider: provider).verify(plan: plan, artifacts: artifacts, subtasks: reports)
        #expect(verdict.passed)
        #expect(!DispatcherTeamVerifier.hostCheck(plan: plan, artifacts: Array(artifacts.prefix(2)), subtasks: reports).isEmpty)
    }
}

private final class WorkflowVerifierProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let messages = body?["messages"] as? [[String: Any]] ?? []
        let prompt = messages.last?["content"] as? String ?? ""
        var complete = false
        if let range = prompt.range(of: "Workflow stages and complete materials (JSON reference data; finalDeliverable marks the final outputs):\n"),
           let stages = (try? JSONSerialization.jsonObject(with: Data(prompt[range.upperBound...].utf8))) as? [[String: Any]],
           stages.count == 3 {
            let finals = stages.filter { $0["finalDeliverable"] as? Bool == true }
            if finals.count == 1, let final = finals.first?["material"] as? [String: Any],
               let artifacts = final["artifacts"] as? [[String: Any]] {
                complete = artifacts.contains { ($0["content"] as? String)?.hasSuffix("COMPLETE_FINAL_TAIL") == true }
            }
        }
        let verdict = "{\"passed\":\(complete),\"summary\":\"Checked staged inputs\",\"issues\":[]}"
        let response: [String: Any] = ["choices": [["message": ["role": "assistant", "content": verdict], "finish_reason": "stop"]],
                                     "usage": ["prompt_tokens": 20, "completion_tokens": 10]]
        let payload = (try? JSONSerialization.data(withJSONObject: response)) ?? Data()
        if let url = request.url, let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]) {
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@Suite("Team artifact access")
struct TeamArtifactReadTests {
    @Test("Paged reads reconstruct Unicode and escaped content within the engine result limit")
    func completePagination() async throws {
        let content = String(repeating: "中文👨‍👩‍👧‍👦e\u{301}\u{1}\"\\\n", count: 900) + "Important final evidence"
        let artifact = TeamArtifact(taskID: UUID(), subtaskID: UUID(), kind: "report", title: "Evidence", content: content, producer: "Source")
        let tool = TeamReadArtifactTool(access: TeamArtifactAccess(artifacts: [artifact]))
        var offset = 0
        var reconstructed = ""
        var pages = 0
        while true {
            let json = try await tool.execute(argumentsJSON: "{\"artifact_id\":\"\(artifact.id)\",\"offset\":\(offset),\"max_characters\":3000}")
            #expect(json.count <= 5_500)
            let page = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            reconstructed += try #require(page["content"] as? String)
            pages += 1
            guard let next = page["next_offset"] as? Int else { break }
            #expect(next > offset)
            offset = next
            guard pages < 100 else { Issue.record("pagination did not converge"); break }
        }
        #expect(pages > 1)
        #expect(reconstructed == content)
    }

    @Test("Execution-local access rejects artifacts from other workers and spaces and invalid offsets")
    func accessIsolation() async throws {
        let artifact = TeamArtifact(taskID: UUID(), subtaskID: UUID(), kind: "report", title: "Own", content: "Own content", producer: "Own")
        let tool = TeamReadArtifactTool(access: TeamArtifactAccess(artifacts: [artifact]))
        for json in ["{\"artifact_id\":\"\(UUID())\"}", "{\"task_id\":\"\(UUID())\"}",
                     "{\"artifact_id\":\"\(artifact.id)\",\"offset\":-1}",
                     "{\"artifact_id\":\"\(artifact.id)\",\"offset\":100}",
                     "{\"artifact_id\":\"\(artifact.id)\",\"max_characters\":3001}",
                     "{\"artifact_id\":\"\(artifact.id)\",\"task_id\":\"\(artifact.taskID)\"}"] {
            await #expect(throws: TeamError.self) { try await tool.execute(argumentsJSON: json) }
        }
        let otherEngine = TeamReadArtifactTool(access: TeamArtifactAccess())
        await #expect(throws: TeamError.self) {
            try await otherEngine.execute(argumentsJSON: "{\"artifact_id\":\"\(artifact.id)\"}")
        }
        #expect(tool.requiresConfirmation == false)
        #expect(tool.permissionClass == .readOnly)
    }

    @Test("The host bounds retained runs and exposes a pageable manifest")
    func boundedRetentionAndManifest() async throws {
        let access = TeamArtifactAccess()
        var firstID: UUID?
        var latestTaskID = UUID()
        for index in 0..<9 {
            let taskID = UUID()
            let artifacts = (0..<15).map { part in TeamArtifact(taskID: taskID, subtaskID: UUID(), kind: "report",
                title: "Run \(index) part \(part)", content: "Evidence", producer: "Source") }
            if index == 0 { firstID = artifacts[0].id }
            latestTaskID = taskID
            await access.include(artifacts, taskID: taskID)
        }
        #expect(await access.artifact(id: try #require(firstID)) == nil)
        let tool = TeamReadArtifactTool(access: access)
        let json = try await tool.execute(argumentsJSON: "{\"task_id\":\"\(latestTaskID)\"}")
        let page = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(page["total_artifacts"] as? Int == 15)
        let next = try #require(page["next_offset"] as? Int)
        #expect(next > 0 && next < 15)
        let second = try await tool.execute(argumentsJSON: "{\"task_id\":\"\(latestTaskID)\",\"offset\":\(next)}")
        let last = try #require(JSONSerialization.jsonObject(with: Data(second.utf8)) as? [String: Any])
        #expect((last["artifacts"] as? [Any])?.count == 15 - next)
    }
}
