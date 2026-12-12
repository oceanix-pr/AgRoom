import Foundation
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

private actor ArrangedFailureCounter {
    var starts = 0
    var preparations = 0
    func started() { starts += 1 }
    func prepared() { preparations += 1 }
}

private struct ArrangedFailureFactory: TeamWorkerFactory {
    let failPreparation: Bool
    let counter: ArrangedFailureCounter
    func preparePlan(_ plan: TeamPlan) async throws -> TeamPlan {
        await counter.prepared()
        if failPreparation { throw TeamError.workerUnavailable("fixture source unavailable") }
        return plan
    }
    func makeWorker(taskID: UUID, plan: TeamPlan, subtask: TeamSubtask, inputs: [TeamArtifact], budget: TeamBudget) async throws -> any TeamWorker {
        await counter.started()
        throw TeamError.workerUnavailable("fixture source unavailable")
    }
}

@Suite("Explicit conversation arrangements")
struct TurnExecutionSpecTests {
    let a = UUID(), b = UUID()
    private func proposed() throws -> TeamPlan {
        try TeamPlanPayload.decode(#"{"goal":"Compare two options","subtasks":[{"title":"Research","objective":"Find sources"},{"title":"Review","objective":"Compare the evidence"}]}"#)
    }

    @Test("Old messages remain automatic; only the selected user message carries the frozen arrangement")
    func codingCompatibility() throws {
        let selected = TurnExecutionSpec.team(.pipeline, [.init(agentID: a, skill: "research"), .init(agentID: b)])
        let message = ChatMessage(role: .user, content: "Compare", executionSpec: selected)
        let data = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(ChatMessage.self, from: data).executionSpec == selected)
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "executionSpec")
        let legacy = try JSONDecoder().decode(ChatMessage.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.executionSpec == nil)
        #expect(try JSONDecoder().decode(RequestContextReport.self, from: JSONEncoder().encode(RequestContextReport())).executionSpec == nil)
    }

    @Test("Bindings precede scheduling; contradictory members, skipped stages and forward edges fail closed")
    func bindPlan() throws {
        let spec = TurnExecutionSpec.team(.custom, [.init(agentID: a), .init(agentID: b, skill: "review", predecessors: [0])])
        var original = try proposed()
        let bound = try spec.binding(original)
        #expect(bound.workflow == .custom)
        #expect(bound.subtasks.map(\.assigneeID) == [a, b])
        #expect(bound.subtasks[1].dependsOn == [bound.subtasks[0].id])
        #expect(bound.subtasks[1].requiredSkill == "review")
        original.subtasks[0].assigneeID = b
        #expect(throws: TurnArrangementError.mismatch) { try spec.binding(original) }
        #expect(!TurnExecutionSpec.team(.custom, [.init(agentID: a, predecessors: [1]), .init(agentID: b)]).isValid)
        #expect(!TurnExecutionSpec.team(.review, [.init(agentID: a), .init(agentID: a), .init(agentID: b)]).isValid)
        #expect(!TurnExecutionSpec.skill("../other").isValid && !TurnExecutionSpec.skill("x--y").isValid)
        original = try proposed()
        original.subtasks[1].runCondition = TeamBranchCondition(subtaskID: original.subtasks[0].id, artifactTitle: "x", jsonPointer: "", equalsJSON: "false")
        #expect(throws: TurnArrangementError.mismatch) { try spec.binding(original) }
        #expect(!TurnExecutionSpec.team(.parallel, [.init(agentID: a)]).isValid)
    }

    @Test("Team evidence is bound to actual members, skills and successful stages, not a finished outer tool")
    func teamEvidence() throws {
        let spec = TurnExecutionSpec.team(.pipeline, [.init(agentID: a, skill: "research", role: .analyst), .init(agentID: b)])
        var plan = try spec.binding(proposed())
        #expect(plan.subtasks[0].role == .analyst)
        var results = plan.subtasks.map { stage in
            TeamSubtaskReport(id: stage.id, title: stage.title, role: stage.role.rawValue, outcome: .succeeded, summary: "Done")
        }
        results[0].assignment = .init(agentID: a, name: "A", providerID: nil, model: "fixture", reason: .explicitID)
        results[1].assignment = .init(agentID: b, name: "B", providerID: nil, model: "fixture", reason: .explicitID)
        func receipt(_ status: TeamTaskStatus = .completed) -> ArrangedTeamReceipt {
            .init(selection: spec, plan: plan, report: .init(taskID: UUID(), goal: plan.goal, status: status, subtasks: results,
                artifacts: [], usage: .zero, openQuestions: [], errors: [], startedAt: Date(), finishedAt: Date()))
        }
        #expect(receipt().confirmedSpec == nil)
        results[0].assignment?.loadedSkill = "research"
        let entry = DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "", resultPreview: "", duration: 0, succeeded: true, evidence: .init(teamRun: receipt()))
        #expect(spec.isFulfilled(by: [entry]))
        #expect(!TurnExecutionSpec.team(.parallel, spec.stages).isFulfilled(by: [entry]))
        #expect(receipt(.failed).confirmedSpec == nil)
        let bound = plan
        plan.subtasks[1].dependsOn = []
        #expect(receipt().confirmedSpec == nil)
        plan = bound; plan.subtasks[0].role = .reviewer
        #expect(receipt().confirmedSpec == nil)
        plan = bound; results.append(results[0])
        #expect(receipt().confirmedSpec == nil)
        results.removeLast()
        results[0].assignment = results[1].assignment
        #expect(receipt().confirmedSpec == nil)
    }

    @Test("A bound failed terminal report permits incomplete reporting, never success or another tool batch")
    func failedTeamEvidence() throws {
        let spec = TurnExecutionSpec.team(.pipeline, [.init(agentID: a, skill: "research"), .init(agentID: b)])
        var plan = try spec.binding(proposed())
        var results = plan.subtasks.map {
            TeamSubtaskReport(id: $0.id, title: $0.title, role: $0.role.rawValue, outcome: .blocked,
                summary: "Not started", error: "Required source unavailable")
        }
        func receipt(_ status: TeamTaskStatus = .failed) -> ArrangedTeamReceipt {
            .init(selection: spec, plan: plan, report: .init(taskID: UUID(), goal: plan.goal, status: status,
                subtasks: results, artifacts: [], usage: .zero, openQuestions: [], errors: ["Source unavailable"],
                startedAt: Date(), finishedAt: Date()))
        }
        let failed = receipt()
        let entry = DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "{}", resultPreview: "Status: failed",
            duration: 0, succeeded: false, evidence: .init(teamRun: failed))
        #expect(failed.confirmedSpec == nil && failed.terminalSpec == spec)
        #expect(!spec.isFulfilled(by: [entry]) && spec.isResolved(by: [entry]))
        #expect(spec.terminalFailure(in: [entry]) != nil)
        let replay = ToolCallRaw(id: "again", name: "team_run", argumentsJSON: "{}")
        #expect(!spec.permits(batch: [replay], fulfilled: false, terminalFailure: true))
        #expect(!spec.permits(batch: [.init(id: "other", name: "files_read", argumentsJSON: "{}")], fulfilled: false, terminalFailure: true))
        let prose = DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "{}", resultPreview: "Status: failed", duration: 0, succeeded: false)
        #expect(!spec.isResolved(by: [prose]))
        #expect(receipt(.interrupted).terminalSpec == nil && receipt(.running).terminalSpec == nil)
        #expect(receipt(.completed).confirmedSpec == nil)
        let reported = results
        results = []
        #expect(receipt(.cancelled).terminalSpec == spec && receipt(.completed).confirmedSpec == nil)
        results = reported
        results[0].assignment = .init(agentID: b, name: "Wrong actor", providerID: nil, model: "fixture", reason: .explicitID)
        #expect(receipt().terminalSpec == nil)
        results[0].assignment = nil
        let original = plan
        plan.subtasks[1].dependsOn = []
        #expect(receipt().terminalSpec == nil)
        plan = original
        results[1] = results[0]
        #expect(receipt().terminalSpec == nil)

        // Missing new optional fields in older receipts never synthesize failure evidence.
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(failed)) as? [String: Any])
        legacy.removeValue(forKey: "terminalSpec"); legacy.removeValue(forKey: "failure")
        let decoded = try JSONDecoder().decode(ArrangedTeamReceipt.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.terminalSpec == nil && decoded.failure == nil)
        let restored = try JSONDecoder().decode(DispatcherTraceEntry.self, from: JSONEncoder().encode(entry))
        #expect(spec.isResolved(by: [restored]) && !spec.isFulfilled(by: [restored]))
    }

    @Test("A whole mixed batch, an indirect substitute or a different skill cannot satisfy an arrangement")
    func gating() {
        let spec = TurnExecutionSpec.skill("research")
        let load = ToolCallRaw(id: "a", name: "skill_load", argumentsJSON: #"{"name":"research"}"#)
        let other = ToolCallRaw(id: "b", name: "skill_load", argumentsJSON: #"{"name":"other"}"#)
        #expect(spec.permits(batch: [load], fulfilled: false))
        #expect(!spec.permits(batch: [load, other], fulfilled: false))
        #expect(!spec.permits(batch: [other], fulfilled: true))
        let wrapped = ToolCallRaw(id: "c", name: "tools_invoke", argumentsJSON: #"{"name":"team_run","arguments_json":"{}"}"#)
        #expect(!spec.permits(batch: [wrapped], fulfilled: true))
        let prose = DispatcherTraceEntry(toolName: "skill_load", argumentsPreview: load.argumentsJSON, resultPreview: "success", duration: 0, succeeded: true)
        #expect(!spec.isFulfilled(by: [prose]))
        let relayed = DispatcherTraceEntry(toolName: "other > skill_load", argumentsPreview: "", resultPreview: "", duration: 0, succeeded: true, evidence: .init(loadedSkill: "research"))
        #expect(!spec.isFulfilled(by: [relayed]))
    }

    @Test("Real skill tool and engine pipeline produce the receipt; recovery cannot use prose as proof")
    func skillExecution() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        try store.save(Skill(name: "research", description: "Research", content: "Use evidence"))
        let engine = DispatcherEngine(tools: [SkillLoadTool(store: store, skillNames: ["research"])], systemPrompt: "Fixture")
        let spec = TurnExecutionSpec.skill("research")
        engine.stateLock.withLock { engine._requestReport.executionSpec = spec }
        let outcome = try await engine.executeCommand(.init(id: "load", name: spec.requiredTool, argumentsJSON: #"{"name":"research"}"#))
        guard case .finished = outcome else { Issue.record("Unexpected suspension"); return }
        #expect(spec.isFulfilled(by: engine.traceEntries))
        let restored = try JSONDecoder().decode(EngineRunSnapshot.self, from: JSONEncoder().encode(engine.takeSnapshot()))
        #expect(restored.contextReport?.executionSpec == spec)
        #expect(spec.isFulfilled(by: restored.trace))

        let missing = DispatcherEngine(tools: [], systemPrompt: "Fixture")
        await #expect(throws: TurnArrangementError.unavailable) {
            try await missing.run(userMessage: "Do not substitute", history: [], executionSpec: spec)
        }
        #expect(missing.traceEntries.isEmpty)
    }

    @Test("A legacy pinned choice survives a one-turn override, persistence and a late callback")
    func sessionDefault() throws {
        let pinned = ComposerArrangement(spec: .agent(.init(agentID: a)), names: [:], pinned: true)
        let override = ComposerArrangement(spec: .agent(.init(agentID: b)), names: [:], pinned: false)
        let encode = JSONEncoder(), decode = JSONDecoder()
        var slot = try decode.decode(SessionArrangementDraft.self, from: encode.encode(pinned))
        #expect(slot.selection == pinned && slot.next == nil)
        slot.select(override)
        slot = try decode.decode(SessionArrangementDraft.self, from: encode.encode(slot))
        #expect(slot.selection == override && slot.sessionDefault == pinned)
        slot.consume(UUID()); #expect(slot.selection == override)
        slot.consume(override.id); #expect(slot.selection == pinned)
        slot.select(nil); #expect(slot.selection == nil)
        #expect(try decode.decode(SessionArrangementDraft.self, from: encode.encode(slot)) == slot)
    }

    @Test("Removing a selected trailing token preserves the body, not paths, emails or stale edits")
    func suffixSelection() throws {
        let body = "检查这份说明📎\n保留原有空格　"
        let text = body + "@调研助手"
        let shortcut = try #require(ArrangementShortcut.trailing(in: text))
        #expect(shortcut.agents && shortcut.query == "调研助手")
        #expect(shortcut.removingFromEnd(of: text) == body)
        #expect(shortcut.removingFromEnd(of: text + "二") == nil)
        #expect(ArrangementShortcut.trailing(in: "发给 user@host.test") == nil)
        #expect(ArrangementShortcut.trailing(in: "查看 /tmp/a") == nil)
        #expect(ArrangementShortcut.trailing(in: "/" + String(repeating: "a", count: 200)) == nil)
    }

    @Test("Workflow terms inside names are data; skills bind only to unambiguous mounted stages") @MainActor
    func stageSkillsInText() throws {
        let members = [Agent(id: a, name: "调研助手"), Agent(id: b, name: "评审助手")]
        let skills = ["fact-check", "review"].map { Skill(name: $0, description: "Fixture", content: "Fixture") }
        func preview(_ text: String, _ agents: [Agent]) throws -> TurnExecutionSpec? {
            try ArrangementDraft.preview(text, agents: agents, skills: skills, pinned: false).spec
        }
        #expect(try preview("@评审助手 帮我阅读文件", members) == .agent(.init(agentID: b)))
        #expect(try preview("/review 阅读文件", members) == .skill("review"))
        let paired = "先让 @调研助手 /fact-check，再让 @评审助手 /review 核验。"
        #expect(try preview(paired, members) == .team(.pipeline, [.init(agentID: a, skill: "fact-check"), .init(agentID: b, skill: "review")]))
        var restricted = members; restricted[1].skillAccessMode = .noSkills
        #expect(throws: TurnArrangementError.unavailable) { try preview(paired, restricted) }
        #expect(throws: TurnArrangementError.mismatch) { try preview("让 @调研助手 与 @评审助手 并行，使用 /review", members) }
        #expect(throws: TurnArrangementError.mismatch) { try preview("让 @调研助手 使用 /not-installed", members) }
        #expect(!TurnExecutionSpec.team(.review, [.init(agentID: a), .init(agentID: b, role: .analyst), .init(agentID: a)]).isValid)
        #expect(!TurnExecutionSpec.team(.parallel, [.init(agentID: a, role: TeamRole("arbitrary")), .init(agentID: b)]).isValid)
    }

    @Test("Natural-language suggestions preserve member order, reject ambiguity and require explicit confirmation") @MainActor
    func preview() throws {
        let researcher = Agent(id: a, name: "调研助手"), reviewer = Agent(id: b, name: "审查助手")
        let text = "先让审查助手列出问题，再让调研助手核实。"
        #expect(ArrangementDraft.requestsPreview(text))
        let draft = try ArrangementDraft.preview(text, agents: [researcher, reviewer], skills: [], pinned: false)
        #expect(draft.spec == .team(.pipeline, [.init(agentID: b), .init(agentID: a)]))
        #expect(throws: TurnArrangementError.mismatch) {
            try ArrangementDraft.preview("让调研助手分析", agents: [researcher, Agent(name: "调研助手")], skills: [], pinned: false)
        }
        #expect(!ArrangementDraft.requestsPreview("解释什么是并行协作"))
        #expect(ArrangementShortcut("a@b.example") == nil && ArrangementShortcut("/tmp/a") == nil)
        var custom = ArrangementDraft(ComposerArrangement(spec: .team(.custom, [.init(agentID: a), .init(agentID: b, predecessors: [0])]), names: [:], pinned: false))
        custom.removeStage(0)
        #expect(custom.stages == [.init(agentID: b)])
        #expect(!HubNavItem.team.isVisibleInSidebar && !HubNavSection.abilities.items.contains(.team))
    }

    @Test("A text preview yields a one-shot that neither replaces nor loses a pinned default") @MainActor
    func previewKeepsPinnedDefault() throws {
        let researcher = Agent(id: a, name: "调研助手")
        let pinned = ComposerArrangement(spec: .agent(.init(agentID: a)), names: [a: "调研助手"], pinned: true)
        var slot = SessionArrangementDraft()
        slot.select(pinned)
        let draft = try ArrangementDraft.preview("@调研助手 分析这份记录", agents: [researcher], skills: [], pinned: false)
        let spec = try #require(draft.spec)
        #expect(spec == .agent(.init(agentID: a)) && !draft.pinned)
        let once = ComposerArrangement(spec: spec, names: [a: "调研助手"], pinned: draft.pinned)
        slot.select(once)
        #expect(slot.sessionDefault == pinned)
        #expect(slot.selection == once)
        slot.consume(UUID())
        #expect(slot.selection == once)
        slot.consume(once.id)
        #expect(slot.selection == pinned)
    }

    @Test("Truncated arranged tool call retries instead of immediately throwing missingReceipt")
    func truncatedArrangedToolCallAllowsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        try store.save(Skill(name: "research", description: "Research", content: "Use evidence"))

        let id = UUID().uuidString
        let truncated = "data: " + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"cut1","type":"function","function":{"name":"skill_load","arguments":"{\"name\":\"res"}}]},"finish_reason":"length"}]}"# + "\n\ndata: [DONE]\n\n"
        let valid = "data: " + #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"ok1","type":"function","function":{"name":"skill_load","arguments":"{\"name\":\"research\"}"}}]},"finish_reason":"tool_calls"}]}"# + "\n\ndata: [DONE]\n\n"
        let answer = "data: " + #"{"choices":[{"delta":{"content":"Done with skill."},"finish_reason":"stop"}]}"# + "\n\ndata: [DONE]\n\n"
        CompatibilityProtocol.register(id, replies: [.init(body: truncated), .init(body: valid), .init(body: answer)])
        defer { CompatibilityProtocol.remove(id) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CompatibilityProtocol.self]
        cfg.httpAdditionalHeaders = ["X-AgRoom-Test-Fixture": id]
        let provider = CloudProvider(config: .init(name: "fixture", endpoint: "https://arrange.invalid/v1", model: "fixture"),
                                     apiKey: "fixture", session: URLSession(configuration: cfg))
        let engine = DispatcherEngine(provider: provider, tools: [SkillLoadTool(store: store, skillNames: ["research"])], systemPrompt: "Fixture")
        let spec = TurnExecutionSpec.skill("research")
        let outcome = try await engine.run(userMessage: "Run research", history: [], executionSpec: spec)
        guard case .finished(let text, _, let trace, _, _, _, _) = outcome else {
            Issue.record("Expected finished outcome after truncated tool retry")
            return
        }
        #expect(text == "Done with skill.")
        #expect(spec.isFulfilled(by: trace))
        #expect(CompatibilityProtocol.requests(id).count == 3)
    }

    @Test("Arranged preparation and execution failures finish incomplete at the last step and restore without replay", arguments: [true, false])
    func failedTeamFinishesAndRestores(preparationFailure: Bool) async throws {
        let id = UUID().uuidString
        let payload = #"{"goal":"Review source","subtasks":[{"title":"Read","objective":"Read source"},{"title":"Check","objective":"Check source"}]}"#
        let event: [String: Any] = ["choices": [["delta": ["tool_calls": [["index": 0, "id": "team1", "type": "function",
            "function": ["name": "team_run", "arguments": payload]]]], "finish_reason": "tool_calls"]]]
        let body = "data: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\ndata: [DONE]\n\n"
        CompatibilityProtocol.register(id, replies: [.init(body: body)])
        defer { CompatibilityProtocol.remove(id) }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [CompatibilityProtocol.self]
        cfg.httpAdditionalHeaders = ["X-AgRoom-Test-Fixture": id]
        let provider = CloudProvider(config: .init(name: "fixture", endpoint: "https://arrange.invalid/v1", model: "fixture"),
            apiKey: "fixture", session: URLSession(configuration: cfg))
        let counter = ArrangedFailureCounter()
        let tool = TeamRunTool(factory: ArrangedFailureFactory(failPreparation: preparationFailure, counter: counter))
        let engine = DispatcherEngine(provider: provider, tools: [tool], systemPrompt: "Fixture", maxSteps: 1)
        let spec = TurnExecutionSpec.team(.pipeline, [.init(agentID: a), .init(agentID: b)])
        let outcome = try await engine.run(userMessage: "Review the source", history: [], executionSpec: spec)
        guard case .finished(let text, _, let trace, _, _, _, let completion) = outcome else {
            Issue.record("Expected an incomplete finished result, not a receipt exception"); return
        }
        #expect(completion.status == .incomplete && completion.code == .arrangedTeamFailed)
        #expect(text.contains("fixture source unavailable"))
        #expect(trace.last?.succeeded == false && !spec.isFulfilled(by: trace) && spec.isResolved(by: trace))
        #expect(trace.last?.evidence?.teamRun?.failure?.phase == (preparationFailure ? .preparation : .execution))
        #expect(CompatibilityProtocol.requests(id).count == 1)
        let starts = await counter.starts
        #expect(preparationFailure ? starts == 0 : starts == 1)
        #expect(await counter.preparations == 1)
        let snapshot = try JSONDecoder().decode(EngineRunSnapshot.self, from: JSONEncoder().encode(engine.takeSnapshot()))
        // A terminal result can be reported after restart even if team_run is no longer registered.
        let restored = DispatcherEngine(tools: [], systemPrompt: "Fixture", maxSteps: 1)
        let resumed = try await restored.run(fromSnapshot: snapshot)
        guard case .finished(let restoredText, _, _, _, _, _, let restoredCompletion) = resumed else {
            Issue.record("Expected restored terminal failure"); return
        }
        #expect(restoredText == text && restoredCompletion == completion)
        #expect(await counter.starts == starts)
        #expect(CompatibilityProtocol.requests(id).count == 1)
    }

    @Test("Automatic team preparation failure remains a failed tool call without an arrangement")
    func automaticPreparationIsNotToolSuccess() async throws {
        let counter = ArrangedFailureCounter()
        let tool = TeamRunTool(factory: ArrangedFailureFactory(failPreparation: true, counter: counter))
        let payload = #"{"goal":"Read","subtasks":[{"title":"Read","objective":"Read source"}]}"#
        await #expect(throws: ToolExecutionFailure.self) { try await tool.execute(argumentsJSON: payload) }
        #expect(await counter.starts == 0)
        #expect(await counter.preparations == 1)
    }

    @Test("SSE stream error classification marks transient empty-output/rate-limit/overload retryable and keeps client errors non-retryable")
    func streamErrorClassification() {
        #expect(CloudProvider.streamErrorStatusCode(
            errorObject: ["message": "model output error: model output must contain either output text or tool calls, these cannot both be empty, please try again"],
            message: "model output error: model output must contain either output text or tool calls, these cannot both be empty, please try again"
        ) == 500)
        #expect(CloudProvider.streamErrorStatusCode(errorObject: ["type": "overloaded_error"], message: "Overloaded") == 503)
        #expect(CloudProvider.streamErrorStatusCode(errorObject: ["type": "rate_limit_error"], message: "Rate limited") == 429)
        #expect(CloudProvider.streamErrorStatusCode(errorObject: ["type": "invalid_request_error"], message: "bad parameter") == -1)
        #expect(CloudProvider.streamErrorStatusCode(errorObject: ["type": "authentication_error"], message: "invalid api key") == -1)
    }

    @Test("Arrangement failure detail extracts concise root cause from team_run digest") @MainActor
    func arrangementFailureDetailExtraction() {
        let spec = TurnExecutionSpec.team(.review, [.init(agentID: a), .init(agentID: b), .init(agentID: a)])
        let digest = """
        Team task: Product audit
        Status: failed
        Errors:
        - Draft stage: Worker reached its step limit (40) without submitting a structured result via team_submit_result.
        - Critique stage: Skipped because an upstream subtask did not succeed.
        """
        let trace = [DispatcherTraceEntry(toolName: "team_run", argumentsPreview: "{}", resultPreview: digest, duration: 10, succeeded: false)]
        let detail = ChatViewModel.arrangementFailureDetail(spec: spec, trace: trace)
        #expect(detail == "Draft stage: Worker reached its step limit (40) without submitting a structured result via team_submit_result.")
    }
}
