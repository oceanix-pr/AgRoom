import AppKit
import Foundation
import GRDB
import SwiftUI
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

@MainActor
@Suite("Chat immediate and queued sending", .serialized, .appKitHost)
struct ChatImmediateSendTests {
    @MainActor private final class Probe {
        var requests: [ChatEngineRequest] = []
        var held: Set<String> = []
        var continuations: [String: CheckedContinuation<Void, Never>] = [:]
        let calls = CallCounter()

        func build(_ request: ChatEngineRequest) async -> DispatcherEngine {
            requests.append(request)
            let gateName = request.goalProgress == nil ? request.taskRequest : "goal-segment"
            if held.contains(gateName) {
                await withCheckedContinuation { continuations[gateName] = $0 }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SendFixtureProtocol.self]
            configuration.httpAdditionalHeaders = ["X-Send-Scenario": request.taskRequest]
            let selected = request.submittedModel?.provider
                ?? LLMProviderConfig(name: "Send fixture", endpoint: "https://chat-send.invalid/v1", model: "fixture")
            let provider = CloudProvider(config: selected, apiKey: "synthetic", session: URLSession(configuration: configuration))
            return DispatcherEngine(provider: provider, tools: [ApprovalTool(calls: calls), AskUserTool()], systemPrompt: "Disposable send fixture",
                config: LLMConfig(modelName: selected.model), maxSteps: 3)
        }

        func release(_ text: String) {
            held.remove(text)
            continuations.removeValue(forKey: text)?.resume()
        }

        func releaseAll() {
            held.removeAll()
            let pending = Array(continuations.values)
            continuations.removeAll()
            for item in pending { item.resume() }
        }
    }

    private struct Fixture {
        let root: URL
        let queue: DatabaseQueue
        let model: ChatViewModel
        let probe: Probe
        var service: SessionService { SessionService(databaseQueue: queue) }
    }

    private func fixture(held: Set<String> = [], autoReview: Bool = false, providerService: ProviderConfigService? = nil) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-send-" + UUID().uuidString)
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue), providerService: providerService,
            skillDirectoryRoot: root.appendingPathComponent("skills"))
        let registry = WorkspaceRegistry(fileURL: root.appendingPathComponent("registry.json"),
            fileAreaService: FileAreaService(baseDirectory: root.appendingPathComponent("files")))
        let probe = Probe()
        probe.held = held
        let model = ChatViewModel(hub: hub, workspaceRegistry: registry, observeHostServices: false,
            handoffStore: DaemonHandoffStore(baseDirectory: root.appendingPathComponent("handoffs")), draftDefaults: nil,
            makeEngine: { await probe.build($0) }, generateTitle: { _, _ in "Fixture" })
        await model.load()
        model.preferredAutoReview = autoReview
        model.newSession()
        return Fixture(root: root, queue: queue, model: model, probe: probe)
    }

    private func wait(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    @Test("Queued arrangements survive reselection and session changes, and are consumed only once")
    func queuedArrangement() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let owner = try #require(f.model.activeSessionId)
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        let choice = ComposerArrangement(spec: .skill("research"), names: [:], pinned: false)
        f.model.setArrangement(choice, for: owner)
        f.model.inputText = "queued"; f.model.send()
        #expect(f.model.composerArrangement == nil && f.model.activeQueue.first?.executionSpec == choice.spec)
        let pinned = ComposerArrangement(spec: .skill("other"), names: [:], pinned: true)
        f.model.setArrangement(pinned, for: owner)
        f.model.consumeArrangement(choice, for: owner) // Late completion cannot erase a newer choice.
        #expect(f.model.composerArrangement == pinned)
        f.model.newSession(); #expect(f.model.composerArrangement == nil)
        f.probe.release("first")
        try await wait { f.model.session(id: owner)?.messages.last?.runStatus == .failed }
        let question = try #require(f.model.session(id: owner)?.messages.last { $0.role == .user })
        #expect(question.content == "queued" && question.executionSpec == choice.spec)
        #expect(f.model.arrangements[owner]?.selection == pinned)
    }

    @Test("An explicit text arrangement previews even over a pinned default; normal send bypasses it for one turn")
    func pinnedTextReview() async throws {
        let f = try await fixture()
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let owner = try #require(f.model.activeSessionId)
        let pinned = ComposerArrangement(spec: .skill("pinned"), names: [:], pinned: true)
        f.model.setArrangement(pinned, for: owner)
        let text = "@Another 请独立核验"
        f.model.inputText = text; f.model.send()
        let sheet = try #require(f.model.arrangementEditor)
        #expect(sheet.review?.text == text && f.model.activeRun == nil)
        #expect(!sheet.matches(text: "changed", attachments: []))
        #expect(!sheet.matches(text: text, attachments: [f.root]))
        f.model.arrangementEditor = nil
        f.model.send(requireCompleteSources: false, useComposerArrangement: false)
        try await wait { f.model.activeRun == nil && f.model.session(id: owner)?.messages.isEmpty == false }
        let sent = try #require(f.model.session(id: owner)?.messages.first { $0.role == .user })
        #expect(sent.content == text && sent.executionSpec == nil && f.model.composerArrangement == pinned)
    }

    @Test("Live trace callbacks cannot attest to a different answer in the same conversation")
    func inspectEarlierAnswer() async throws {
        let f = try await fixture(held: ["held"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let owner = try #require(f.model.activeSessionId)
        f.model.inputText = "first"; f.model.send()
        try await wait { f.model.activeRun == nil && f.model.session(id: owner)?.messages.last?.role == .assistant }
        let previous = try #require(f.model.session(id: owner)?.messages.last)
        f.model.inputText = "held"; f.model.send()
        try await wait { f.probe.continuations["held"] != nil }
        let run = try #require(f.model.activeRun)
        f.model.openTrace(messageID: previous.id, trace: previous.trace ?? [])
        let count = f.model.liveTrace.count
        let step = DispatcherTraceEntry(toolName: "fixture_step", argumentsPreview: "", resultPreview: "", duration: 0, succeeded: true)
        f.model.handleTrace(step, runID: run.id)
        #expect(f.model.liveTrace.count == count && f.model.tracePanelBySession[owner]?.messageID == previous.id)
        f.model.openTrace(messageID: run.messageID, trace: [])
        #expect(f.model.liveTrace.last?.toolName == step.toolName)
        f.probe.release("held")
        try await wait { f.model.activeRun == nil }
    }

    @Test("A nested specialist loads its own selected skill; a prose-only reply cannot confirm a missing call")
    func realArrangementReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root), skill = Skill(name: "research", description: "Research", content: "Check evidence")
        try store.save(skill)
        func provider(_ scenario: String) -> CloudProvider {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SendFixtureProtocol.self]
            configuration.httpAdditionalHeaders = ["X-Send-Scenario": scenario]
            return CloudProvider(config: .init(name: "Fixture", endpoint: "https://chat-send.invalid/v1", model: "fixture"), apiKey: "synthetic", session: URLSession(configuration: configuration))
        }
        let cloud = provider("arranged-agent"), agent = Agent(name: "Specialist", skillNames: [skill.name])
        let tools = DispatcherToolFactory.buildTools(provider: cloud, agents: [agent], memoryService: nil, skillStore: store, skills: [skill])
            .filter { $0.definition.name == agent.toolName }
        let spec = TurnExecutionSpec.agent(.init(agentID: agent.id, skill: skill.name))
        let engine = DispatcherEngine(provider: cloud, tools: tools, systemPrompt: "Fixture", maxSteps: 4, toolDisclosure: .coding)
        guard case .finished = try await engine.run(userMessage: "Investigate", history: [], executionSpec: spec) else { Issue.record("Unexpected suspension"); return }
        #expect(spec.isFulfilled(by: engine.traceEntries))
        let child = try #require(engine.traceEntries.last(where: { $0.toolName == agent.toolName })?.evidence?.delegation)
        #expect(child.loadedSkill == skill.name && child.recentSteps?.contains { $0.tool == "skill_load" && $0.succeeded } == true)
        let noCall = DispatcherEngine(provider: provider("prose"), tools: [SkillLoadTool(store: store, skillNames: [skill.name])], systemPrompt: "Fixture")
        await #expect(throws: TurnArrangementError.missingReceipt) {
            try await noCall.run(userMessage: "Investigate", history: [], executionSpec: .skill(skill.name))
        }
        #expect(!TurnExecutionSpec.skill(skill.name).isFulfilled(by: noCall.traceEntries))
    }

    @Test("Immediate messages wait for cancellation cleanup, retain the queue and stay in their originating session", arguments: [false, true])
    func interruptAndPrioritize(queuedItem: Bool) async throws {
        let f = try await fixture(held: ["first", "urgent"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let id = try #require(f.model.activeSessionId)
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        let oldRun = try #require(f.model.currentRunID)
        f.model.inputText = "queued-one"; f.model.send()
        f.model.inputText = "urgent"
        f.model.excludesMemoryForNextTurn = true
        if queuedItem {
            f.model.send()
            let item = try #require(f.model.activeQueue.last)
            f.model.sendQueuedImmediately(id: item.id)
            f.model.sendQueuedImmediately(id: item.id) // A second click cannot reserve or dispatch twice.
        } else {
            f.model.send(mode: .immediate)
        }
        #expect(f.model.isStoppingHere && f.model.currentRunID == oldRun)
        #expect(f.probe.requests.count == 1)
        #expect(f.model.activeImmediateSend?.text == "urgent")
        #expect(f.model.activeImmediateSend?.memoryExcluded == true)
        #expect(f.model.activeQueue.map(\.text) == ["queued-one"])

        f.model.newSession()
        let other = try #require(f.model.activeSessionId)
        f.model.inputText = "other-session"; f.model.send()
        try await wait { f.probe.requests.count == 2 && !f.model.isRunningHere }
        f.model.inputText = "Unsent draft in the other session"
        f.probe.release("first")
        try await wait { f.probe.continuations["urgent"] != nil }
        #expect(f.model.activeSessionId == other && f.model.inputText == "Unsent draft in the other session")
        #expect(f.probe.requests.filter { $0.sessionID == id }.map(\.taskRequest) == ["first", "urgent"])
        #expect(f.probe.requests.last?.settings.resourceContext?.excludesMemory == true)
        let saved = try #require(try await f.service.fetch(id: id))
        #expect(saved.messages[1].runStatus == .cancelled)
        #expect(saved.messages.filter { $0.role == .user }.map(\.content) == ["first", "urgent"])
        f.probe.release("urgent")
        try await wait { f.probe.requests.count == 4 }
        try await wait { !f.model.isAnyRunning }
        #expect(f.probe.requests.filter { $0.sessionID == id }.map(\.taskRequest) == ["first", "urgent", "queued-one"])
        #expect(f.model.session(id: other)?.messages.filter { $0.role == .user }.map(\.content) == ["other-session"])
    }

    @Test("Retry and edit archive model metadata even when a cancelled answer has only reasoning", arguments: [false, true])
    func reasoningOnlyModelHistory(editQuestion: Bool) async throws {
        let f = try await fixture()
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let id = try #require(f.model.activeSessionId)
        let index = try #require(f.model.sessions.firstIndex { $0.id == id })
        let question = ChatMessage(role: .user, content: "Original question")
        var cancelled = ChatMessage(role: .assistant, content: "", thoughts: "Partial reasoning", runStatus: .cancelled)
        let oldModel = TurnModelSnapshot(provider: LLMProviderConfig(name: "Old provider", endpoint: "https://old.invalid/v1", model: "old-model"), isResolved: true)
        cancelled.modelSnapshot = oldModel
        f.model.sessions[index].messages = [question, cancelled]
        #expect(await f.model.persistSession(containing: cancelled.id))
        if editQuestion {
            f.model.resendEdited(messageId: question.id, newText: "Edited question")
        } else {
            f.model.retryAnswer(messageId: cancelled.id)
        }
        try await wait { f.probe.requests.count == 1 && f.model.canEditAnswers(in: id) }
        let updated = try #require(f.model.session(id: id)?.messages.last)
        #expect(updated.variations?.count == 2)
        #expect(updated.variations?.first?.modelSnapshot == oldModel)
        #expect(updated.variations?.first?.thoughts == "Partial reasoning")
        #expect(updated.modelSnapshot?.modelID == "fixture")
    }

    @Test("Repairing a damaged tail page keeps the next save aligned with the compacted history")
    func repairPagedHistory() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var chat = try #require(f.model.sessions.first)
        chat.messages = (0..<125).map { ChatMessage(role: .user, content: "line-\($0)") }
        try await f.service.save(chat)
        let id = chat.id
        try await f.queue.write { db in
            try db.execute(sql: "UPDATE chat_messages SET payload='broken' WHERE sessionId=? AND seq=80",
                           arguments: [id.uuidString])
        }
        f.model.sessions = try await f.service.getSummaries()
        await f.model.loadMessagesIfNeeded()
        try #require(f.model.sessions.first?.messageOffset == 25 && f.model.isActiveSessionCorrupted)
        await f.model.repairActiveSessionCorruption()
        var repaired = try #require(f.model.session(id: id))
        #expect(repaired.messageOffset == 0 && repaired.messageLoadHealth == .healthy)
        let reply = ChatMessage(role: .assistant, content: "after repair")
        repaired.messages.append(reply)
        try await f.service.save(repaired, changedMessageIndexFrom: repaired.messages.count - 1)
        let page = try await f.service.getMessagePage(id: id)
        #expect(page.offset == 25)
        let stored = try await f.service.getMessages(id: id)
        chat.messages.remove(at: 80)
        #expect(stored.map(\.id) == chat.messages.map(\.id) + [reply.id])
        let lastSequence = try await f.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT MAX(seq) FROM chat_messages WHERE sessionId=?", arguments: [id.uuidString])
        }
        #expect(lastSequence == stored.count - 1)
    }

    @Test("Unloading idle history releases its navigation data without unloading a running conversation")
    func unloadHistoryIndexes() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var idle = try #require(f.model.sessions.first)
        let question = ChatMessage(role: .user, content: "idle question")
        idle.messages = [question]
        var busy = ChatSession(title: "Busy")
        let answer = ChatMessage(role: .assistant, content: "running")
        busy.messages = [answer]
        f.model.sessions = [idle, busy]
        let run = ChatRunContext(space: .work, sessionID: busy.id, messageID: answer.id)
        f.model.runState.begin(run)
        defer { f.model.runState.clear(for: busy.id) }
        f.model.turnIndex.update(idle)
        try #require(f.model.locate(question.id) != nil)
        f.model.suspendInactiveSpaceMemory()
        #expect(f.model.turnIndex.turns.isEmpty && f.model.turnIndex.owner(of: question.id) == nil)
        #expect(f.model.messageLocations[question.id] == nil)
        #expect(f.model.locate(answer.id)?.sessionIndex == 1)
        #expect(f.model.session(id: idle.id)?.isMessagesLoaded == false)
        #expect(f.model.session(id: busy.id)?.messages.first?.id == answer.id)
        f.model.activeSessionId = nil
        #expect(Set(f.model.lastMessageAccess.keys).isSubset(of: [idle.id, busy.id]))
    }

    @Test("Trimming releases the oldest idle pages while keeping the active, queued and saving sessions")
    func trimIdleHistory() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let active = try #require(f.model.sessions.first)
        let others = (1...7).map { index in
            var session = ChatSession(title: "chat-\(index)")
            session.messages = [ChatMessage(role: .user, content: "saved-\(index)")]
            session.messageOffset = 12
            return session
        }
        f.model.sessions = [active] + others
        for (index, session) in f.model.sessions.enumerated() {
            f.model.lastMessageAccess[session.id] = Date(timeIntervalSince1970: Double(index))
        }
        let queued = others[0].id, saving = others[1].id
        try #require(f.model.enqueue(text: "later", attachments: [], for: queued))
        f.model.savingCounts[saving] = 1
        f.model.trimLoadedSessions()
        let unloaded = f.model.sessions.filter { !$0.isMessagesLoaded }
        #expect(unloaded.map(\.id) == [others[2].id, others[3].id])
        #expect(unloaded.allSatisfy { $0.messages.isEmpty && $0.messageOffset == 0 })
        #expect(f.model.sendQueue.hasPending(for: queued))
    }

    @Test("A superseded page cannot finish a newer load when an idle space is reopened")
    func reopenPagedHistory() async throws {
        let f = try await fixture()
        let first = SendSaveGate(), second = SendSaveGate()
        defer { first.release(); second.release(); try? FileManager.default.removeItem(at: f.root) }
        var chat = try #require(f.model.sessions.first)
        chat.messages = [ChatMessage(role: .user, content: "saved")]
        try await f.service.save(chat)
        f.model.sessions = try await f.service.getSummaries()
        try await f.queue.read { db in
            db.trace { event in
                guard case .statement(let statement) = event,
                      statement.sql.contains("FROM chat_messages") else { return }
                if first.entered { second.enterOnce() } else { first.enterOnce() }
            }
        }
        let oldLoad = Task { await f.model.loadMessagesIfNeeded() }
        try await wait { first.entered }
        f.model.suspendInactiveSpaceMemory()
        f.model.setChatPresented(true)
        try await wait { f.model.isActiveSessionLoading }
        first.release()
        await oldLoad.value
        try await wait { second.entered }
        #expect(f.model.isActiveSessionLoading)
        #expect(f.model.session(id: chat.id)?.isMessagesLoaded == false)
        second.release()
        try await wait { !f.model.isActiveSessionLoading }
        #expect(f.model.session(id: chat.id)?.messages.first?.content == "saved")
        #expect(!f.model.isActiveSessionLoadFailed)
    }

    @Test("Markdown uses the complete history without expanding the live page or dropping unsaved edits")
    func exportPagedHistory() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var chat = try #require(f.model.sessions.first)
        chat.messages = (0..<141).map { ChatMessage(role: .user, content: "paragraph[\($0)]") }
        try await f.service.save(chat)
        f.model.sessions = try await f.service.getSummaries()
        let summary = try #require(f.model.sessions.first)
        let fromSummary = try #require(await f.model.markdownExport(for: summary))
        #expect(fromSummary.markdown.contains("paragraph[0]") && fromSummary.markdown.contains("paragraph[140]"))
        #expect(f.model.sessions.first?.isMessagesLoaded == false)
        await f.model.loadMessagesIfNeeded()
        try #require(f.model.sessions[0].messageOffset == 41)
        f.model.sessions[0].messages[99].content = "latest local edit"
        let page = f.model.sessions[0]
        let output = try #require(await f.model.markdownExport(for: page))
        #expect(output.markdown.contains("paragraph[0]") && output.markdown.contains("latest local edit"))
        #expect(!output.markdown.contains("paragraph[140]"))
        #expect(output.markdown.components(separatedBy: "## 🧑").count == 142)
        #expect(f.model.sessions[0] == page)
        #expect(try await f.service.getMessages(id: chat.id).last?.content == "paragraph[140]")
    }

    @Test("Missing, damaged or restored history cannot produce a partial Markdown document",
          arguments: ["missing", "damaged", "restored"])
    func exportUnavailableHistory(reason: String) async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var chat = try #require(f.model.sessions.first)
        chat.messages = (0..<101).map { ChatMessage(role: .user, content: "part-\($0)") }
        try await f.service.save(chat)
        f.model.sessions = try await f.service.getSummaries()
        await f.model.loadMessagesIfNeeded()
        let page = try #require(f.model.sessions.first)
        try #require(page.messageOffset == 1)
        let id = page.id
        switch reason {
        case "missing": try await f.service.delete(id: id)
        case "damaged":
            try await f.queue.write { db in
                try db.execute(sql: "UPDATE chat_messages SET payload='broken' WHERE sessionId=? AND seq=0",
                               arguments: [id.uuidString])
            }
        default: try await f.service.invalidateRestoredSnapshots(ids: [id])
        }
        #expect(await f.model.markdownExport(for: page) == nil)
        if reason == "missing" || reason == "restored" {
            #expect(await f.model.loadFullSession(id: id) == nil)
        }
        #expect(f.model.errorMessage != nil && f.model.sessions.first == page)
    }

    @Test("Model help and Markdown export retain captured labels without guessing unknown models or exposing endpoints")
    func exportedModelIdentity() async throws {
        let config = LLMProviderConfig(name: "Historical provider", endpoint: "https://chat-send.invalid/v1?token=private-value",
            model: "historical-model", alias: "Historical alias")
        let selected = TurnModelSnapshot(provider: config)
        let requested = TurnModelSnapshot(provider: config, isResolved: true)
        #expect(selected.chatModelHelp.contains(L.format("chat.model.selected", config.model)))
        #expect(!selected.chatModelHelp.contains(L.string("chat.model.gateway_help")))
        var answer = ChatMessage(role: .assistant, content: "Known answer")
        answer.modelSnapshot = requested
        var session = ChatSession(title: "Export fixture", providerID: config.id)
        session.messages = [ChatMessage(role: .user, content: "Question"), answer]
        let markdown = try await ChatMarkdown().render(session, service: nil).markdown
        #expect(markdown.contains(L.format("chat.model.requested", config.model)))
        #expect(markdown.contains(config.name) && markdown.contains(config.alias))
        #expect(!markdown.contains("private-value") && !markdown.contains("chat-send.invalid"))
        session.messages = [ChatMessage(role: .assistant, content: "Legacy answer")]
        let legacy = try await ChatMarkdown().render(session, service: nil).markdown
        #expect(!legacy.contains(config.model) && !legacy.contains(config.name))
    }

    @Test("Model changes, retries and edited questions preserve independent answer-version identities")
    func answerModelHistory() async throws {
        let global = try DatabaseQueue(); try DatabaseBootstrap.prepareGlobal(global)
        let providers = ProviderConfigService(databaseQueue: global)
        let a = LLMProviderConfig(name: "A", endpoint: "https://chat-send.invalid/v1", model: "model-a", alias: "Original A")
        let b = LLMProviderConfig(name: "B", endpoint: a.endpoint, model: "model-b")
        try await providers.save(a, apiKey: nil); try await providers.save(b, apiKey: nil)
        let f = try await fixture(providerService: providers)
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let id = try #require(f.model.activeSessionId)
        await f.model.chooseProvider(a.id, for: id)?.value
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.requests.count == 1 && f.model.canEditAnswers(in: id) }
        let original = try #require(f.model.session(id: id)?.messages.last?.modelSnapshot)
        #expect(original.modelID == a.model && original.isResolved)

        await f.model.chooseProvider(b.id, for: id)?.value
        let beforeSend = try #require(f.model.session(id: id))
        #expect(beforeSend.messages.count == 2 && TurnModelChange.markers(in: beforeSend.messages).isEmpty)
        #expect(beforeSend.messages.last?.modelSnapshot == original)
        f.model.inputText = "second"; f.model.send()
        try await wait { f.probe.requests.count == 2 && f.model.canEditAnswers(in: id) }
        let switched = try #require(f.model.session(id: id))
        let question = switched.messages[2], answer = switched.messages[3]
        #expect(switched.messages[1].modelSnapshot == original)
        #expect(answer.modelSnapshot?.modelID == b.model)
        #expect(TurnModelChange.markers(in: switched.messages)[question.id]?.current == answer.modelSnapshot)

        await f.model.chooseProvider(a.id, for: id)?.value
        f.model.retryAnswer(messageId: answer.id)
        try await wait { f.probe.requests.count == 3 && f.model.canEditAnswers(in: id) }
        let retried = try #require(f.model.session(id: id)?.messages.last)
        #expect(retried.variations?.compactMap { $0.modelSnapshot?.modelID } == [b.model, a.model])
        #expect(retried.modelSnapshot?.modelID == a.model)
        f.model.switchVariation(messageId: answer.id, to: 0)
        let oldVersion = try #require(f.model.session(id: id))
        #expect(oldVersion.messages.last?.modelSnapshot?.modelID == b.model)
        #expect(TurnModelChange.markers(in: oldVersion.messages)[question.id]?.current.modelID == b.model)
        f.model.switchVariation(messageId: answer.id, to: 1)
        let latestVersion = try #require(f.model.session(id: id))
        #expect(latestVersion.messages.last?.modelSnapshot?.modelID == a.model)
        #expect(TurnModelChange.markers(in: latestVersion.messages).isEmpty)

        await f.model.chooseProvider(b.id, for: id)?.value
        try await wait { f.model.canEditAnswers(in: id) }
        f.model.resendEdited(messageId: question.id, newText: "edited second")
        try await wait { f.probe.requests.count == 4 && f.model.canEditAnswers(in: id) }
        let edited = try #require(f.model.session(id: id)?.messages.last)
        #expect(edited.variations?.compactMap { $0.modelSnapshot?.modelID } == [b.model, a.model, b.model])
        #expect(edited.modelSnapshot?.modelID == b.model)
        var renamed = a; renamed.name = "Renamed"; renamed.alias = "New alias"
        try await providers.save(renamed, apiKey: nil); await f.model.reloadChatModels()
        let saved = try #require(try await f.service.fetch(id: id))
        #expect(saved.messages[1].modelSnapshot == original)
        #expect(saved.messages.last?.modelSnapshot == edited.modelSnapshot)
        #expect(saved.messages.last?.variations == edited.variations)
    }

    @Test("The displayed session model and queued parameter snapshot are independent of later navigation and choices")
    func sessionModelAtSubmission() async throws {
        let global = try DatabaseQueue(); try DatabaseBootstrap.prepareGlobal(global)
        let providers = ProviderConfigService(databaseQueue: global)
        let a = LLMProviderConfig(name: "A", endpoint: "https://a.invalid/v1", model: "same-name")
        let b = LLMProviderConfig(name: "B", endpoint: "https://b.invalid/v1", model: a.model)
        try await providers.save(a, apiKey: nil); try await providers.save(b, apiKey: nil)
        try await providers.modelParameters.setReasoningEffort(.high, provider: b, mode: .chat)
        let f = try await fixture(held: ["hold"], providerService: providers)
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let first = try #require(f.model.activeSessionId)
        let save = try #require(f.model.chooseProvider(b.id, for: first))
        f.model.newSession() // Leave before the first selection has committed.
        let second = try #require(f.model.activeSessionId)
        await save.value
        #expect(f.model.selectedChatModel(for: second)?.id == a.id)
        #expect(f.model.selectedChatModel(for: first)?.id == b.id)
        #expect(f.model.selectedChatModel(for: nil)?.id == a.id)
        #expect(try await f.service.fetch(id: first)?.providerID == b.id) // Even an empty draft is durable.
        f.model.activeSessionId = first
        f.model.inputText = "hold"; f.model.send()
        try await wait { f.probe.continuations["hold"] != nil }
        let pendingModel = try #require(f.model.session(id: first)?.messages.last?.modelSnapshot)
        #expect(pendingModel.providerID == b.id && !pendingModel.isResolved)
        f.model.inputText = "queued-snapshot"; f.model.send()
        await f.model.chooseProvider(a.id, for: first)?.value
        try await providers.modelParameters.setReasoningEffort(.low, provider: b, mode: .chat)
        var renamedB = b; renamedB.name = "Renamed B"; renamedB.alias = "New B alias"
        try await providers.save(renamedB, apiKey: nil)
        await f.model.reloadChatModels()
        f.model.activeSessionId = second
        f.probe.release("hold")
        try await wait { f.probe.requests.count == 2 && !f.model.isAnyRunning }
        let queued = try #require(f.probe.requests.last)
        #expect(queued.sessionID == first && queued.submittedModel?.id == b.id)
        #expect(queued.submittedModel?.parameters.preferences.reasoningEffort == .high)
        #expect(f.model.selectedChatModel(for: second)?.id == a.id)
        let savedHistory = try #require(try await f.service.fetch(id: first))
        #expect(savedHistory.providerID == a.id)
        let historicalModels = savedHistory.messages.filter { $0.role == .assistant }.compactMap(\.modelSnapshot)
        #expect(historicalModels.count == 2)
        #expect(historicalModels.allSatisfy { $0.providerID == b.id && $0.modelID == b.model && $0.isResolved })
        #expect(historicalModels.allSatisfy { $0.providerName == b.name && $0.providerAlias == nil })

        await f.model.chooseProvider(b.id, for: second)?.value
        var disabled = b; disabled.isEnabled = false
        try await providers.save(disabled, apiKey: nil); await f.model.reloadChatModels()
        #expect(f.model.selectedChatModel(for: second) == nil && f.model.session(id: second)?.providerID == b.id)
        #expect(f.model.selectedChatModel(for: first)?.id == a.id)
        #expect(try await f.service.getSummaries().first { $0.id == second }?.providerID == b.id)
    }

    @Test("Closed composer menus measure the current label rather than their options")
    func compactSelectionWidth() {
        _ = NSApplication.shared
        func width(_ value: String, option: String) -> CGFloat {
            let view = NSHostingView(rootView: ComposerSelectionMenu(value: value, title: "Test", helpText: value) {
                Button(option) {}
            }.font(.system(size: 14)))
            return view.fittingSize.width
        }
        let long = String(repeating: "宽", count: 80)
        let short = width("最高", option: long), medium = width("中等长度模型", option: long)
        #expect(short > 0 && short < medium)
        #expect(abs(short - width("最高", option: "低")) < 1)
        #expect(medium < width(long, option: long))
        #expect(width(long + long, option: long) > width(long, option: long))
        // Model labels grow past the former 156pt cap and shrink again with the
        // current selection, rather than reserving space for longer candidates.
        let model = "gpt-image-1.5-production"
        let modelWidth = width(model, option: long)
        let textWidth = NSHostingView(rootView: Text(verbatim: model).font(.system(size: 14))).fittingSize.width
        #expect(modelWidth >= textWidth)
        #expect(modelWidth > 156)
        #expect(width("gpt-4.1", option: model) < modelWidth)
        // Reasoning also shows its title and complete current value, even when
        // the parent proposes a narrow width; neither menu has a text cap.
        func reasoningWidth(_ value: String, proposedWidth: CGFloat? = nil) -> CGFloat {
            let controller = NSHostingController(rootView: ComposerSelectionMenu(value: value,
                title: "Reasoning Effort", helpText: value, showsTitle: true) {
                Button("A much longer candidate that must not determine the closed width") {}
            }.font(.system(size: 14)))
            return controller.sizeThatFits(in: CGSize(
                width: proposedWidth ?? .greatestFiniteMagnitude,
                height: .greatestFiniteMagnitude
            )).width
        }
        #expect(reasoningWidth("最高") > short)
        #expect(reasoningWidth(long + long) > reasoningWidth(long))
        #expect(abs(reasoningWidth("深入", proposedWidth: 24) - reasoningWidth("深入")) < 1)
    }

    @Test("Adaptive model and reasoning menus reflow instead of compressing their current values",
          arguments: [false, true])
    func adaptiveSelectionReflows(rightToLeft: Bool) {
        _ = NSApplication.shared
        let font = Font.system(size: 14)
        let model = "gpt-image-1.5-production"
        let reasoning = "深入"
        let title = "思考力度"
        let modelMenu = ComposerSelectionMenu(value: model, title: "Model", helpText: model) {
            Button("A much longer model candidate that must not reserve label width") {}
        }
        let reasoningMenu = ComposerSelectionMenu(value: reasoning, title: title,
            helpText: reasoning, showsTitle: true) {
            Button(reasoning) {}
        }
        let modelSize = NSHostingView(rootView: modelMenu.font(font)).fittingSize
        let reasoningSize = NSHostingView(rootView: reasoningMenu.font(font)).fittingSize
        let host = NSHostingController(rootView: WrappingControlsLayout {
            modelMenu
            reasoningMenu
        }
        .font(font)
        .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight))
        let ideal = host.view.fittingSize
        #expect(abs(ideal.width - (modelSize.width + 8 + reasoningSize.width)) < 1)
        let narrowWidth = max(modelSize.width, reasoningSize.width) + 1
        let narrow = host.sizeThatFits(in: CGSize(width: narrowWidth, height: .greatestFiniteMagnitude))
        #expect(abs(narrow.width - narrowWidth) < 1)
        #expect(narrow.height >= modelSize.height + 6 + reasoningSize.height - 1)
        // Returning to a wide proposal restores one row without retaining a
        // width based on the previous selection, window size or menu options.
        let wide = host.sizeThatFits(in: CGSize(width: ideal.width + 1, height: .greatestFiniteMagnitude))
        #expect(abs(wide.height - ideal.height) < 1)
    }

    @Test("Goal mode adapts to its full label without resizing when selected or disabled")
    func goalModeStyleSize() {
        _ = NSApplication.shared
        func size(isOn: Bool, disabled: Bool = false, title: String = "Goal",
                  proposedWidth: CGFloat? = nil) -> CGSize {
            let controller = NSHostingController(rootView: Toggle(isOn: .constant(isOn)) {
                Label { Text(verbatim: title) } icon: { Image(systemName: "target") }
            }
            .toggleStyle(ComposerGoalToggleStyle())
            .font(.system(size: 14))
            .disabled(disabled))
            return controller.sizeThatFits(in: CGSize(
                width: proposedWidth ?? .greatestFiniteMagnitude,
                height: .greatestFiniteMagnitude
            ))
        }
        let off = size(isOn: false)
        #expect(off.width > 0 && off.height > 0)
        for state in [(true, false), (false, true), (true, true)] {
            let other = size(isOn: state.0, disabled: state.1)
            #expect(abs(off.width - other.width) < 1)
            #expect(abs(off.height - other.height) < 1)
        }
        let longTitle = "Compose a goal with acceptance criteria"
        let long = size(isOn: false, title: longTitle)
        #expect(long.width > off.width)
        let narrow = size(isOn: false, title: longTitle, proposedWidth: 24)
        #expect(abs(narrow.width - long.width) < 1)
        #expect(abs(narrow.height - long.height) < 1)
    }

    @Test("A full queue retains rejected drafts but still accepts an immediate message")
    func fullQueue() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        for index in 0..<ChatViewModel.ChatSendQueue.limit {
            f.model.inputText = "queued-\(index)"; f.model.send()
        }
        #expect(f.model.isQueueFull && !f.model.canSendAfterCurrent && f.model.canSendImmediately)
        f.model.inputText = "urgent"; f.model.send()
        #expect(f.model.inputText == "urgent")
        f.model.send(mode: .immediate)
        #expect(f.model.inputText.isEmpty && f.model.activeImmediateSend?.text == "urgent")
        #expect(f.model.activeQueue.count == ChatViewModel.ChatSendQueue.limit)
        // Clearing cancels the reserved intent too; cancellation completion must not resurrect it.
        f.model.clearQueue()
        f.probe.release("first")
        try await wait { f.model.currentRunID == nil }
        #expect(f.probe.requests.count == 1 && f.model.activeImmediateSend == nil && f.model.activeQueue.isEmpty)
    }

    @Test("A failed cancellation save retains the immediate message and resumes only after a successful save retry")
    func failedSave() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        try await f.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_cancel_save BEFORE INSERT ON chat_messages BEGIN SELECT RAISE(FAIL,'fixture'); END")
        }
        f.model.inputText = "urgent"; f.model.send(mode: .immediate)
        f.probe.release("first")
        try await wait { f.model.currentRunID == nil }
        #expect(f.model.isActiveSessionPersistFailed && f.model.activeImmediateSend?.text == "urgent")
        #expect(f.probe.requests.count == 1)
        let id = try #require(f.model.activeSessionId)
        let cancelledAnswer = try #require(f.model.session(id: id)?.messages.last)
        #expect(!f.model.canEditAnswers(in: id))
        f.model.retryAnswer(messageId: cancelledAnswer.id)
        #expect(f.model.currentRunID == nil && f.model.activeImmediateSend?.text == "urgent")
        f.model.dequeueNext()
        #expect(f.probe.requests.count == 1)
        try await f.queue.write { try $0.execute(sql: "DROP TRIGGER fail_cancel_save") }
        await f.model.retryPersistActiveSession()
        try await wait { f.probe.requests.count == 2 && f.model.currentRunID == nil }
        #expect(f.model.savingCounts[id] == nil)
        #expect(f.model.activeImmediateSend == nil && !f.model.isActiveSessionPersistFailed)
        let sessionID = try #require(f.model.activeSessionId)
        let saved = try #require(try await f.service.fetch(id: sessionID))
        #expect(saved.messages.filter { $0.role == .user }.map(\.content) == ["first", "urgent"])
        #expect(saved.messages[1].runStatus == .cancelled)
    }

    @Test("Cancelling quit leaves a live goal intact. Confirming pauses it and saves the partial reply")
    func quitDuringGoal() async throws {
        let f = try await fixture(held: ["goal-segment"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let registry = ChatRunRegistry()
        registry.registerActivitySource(f.model)
        let id = try #require(f.model.activeSessionId)
        let goal = GoalDefinition(title: "Fixture goal", objective: "Collect the supplied evidence",
                                  criteria: [.init(text: "Review the evidence")])
        try #require(await f.model.startGoal(goal, expectedSessionID: id))
        try await wait { f.probe.continuations["goal-segment"] != nil }
        let run = try #require(f.model.runState.current(for: id))
        f.model.handleStreamDelta("Partial reply", runID: run.id)
        let cancelled = await registry.prepareForQuit(confirmStop: { _ in false },
            confirmUnfinished: { Issue.record("Unexpected discard"); return false },
            ensureRelay: { _ in Issue.record("Cancelled quit attempted a handoff"); return false })
        #expect(cancelled == .cancelled && run.task?.isCancelled == false)
        #expect(!f.model.isPreparingToQuit && !f.model.isStoppingHere)
        let result = await registry.prepareForQuit(confirmStop: { !$0.isEmpty },
            confirmUnfinished: { Issue.record("The save should finish"); return false },
            ensureRelay: { count in
                #expect(count == 0 && run.task?.isCancelled == true)
                f.probe.release("goal-segment")
                return true
            })
        #expect(result == .ready && f.model.activeGoal?.status == .paused)
        let saved = try #require(try await f.service.fetch(id: id)?.messages.last)
        #expect(saved.runStatus == .cancelled && saved.content == "Partial reply")
        #expect(f.probe.requests.count == 1)
    }

    @Test("Quit stops waiting at its deadline and requires a separate decision to leave unfinished work")
    func quitWhileStopIsStuck() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let registry = ChatRunRegistry()
        registry.registerActivitySource(f.model)
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        f.model.inputText = "urgent"; f.model.send(mode: .immediate)
        for discard in [false, true] {
            var warned = false
            let result = await registry.prepareForQuit(stopTimeout: .zero, confirmStop: { _ in true },
                confirmUnfinished: { warned = true; return discard }, ensureRelay: { _ in true })
            #expect(warned && result == (discard ? .ready : .cancelled))
            #expect(f.model.isPreparingToQuit == discard)
        }
        f.probe.release("first")
        try await wait { f.model.currentRunID == nil }
        #expect(f.probe.requests.count == 1 && f.model.activeImmediateSend?.text == "urgent")
    }

    @Test("A failed terminal save is still reported after the run has left the registry")
    func quitAfterFailedStopSave() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let registry = ChatRunRegistry()
        registry.registerActivitySource(f.model)
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        try await f.queue.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_quit_save BEFORE INSERT ON chat_messages BEGIN SELECT RAISE(FAIL,'fixture'); END")
        }
        var warned = false
        let result = await registry.prepareForQuit(confirmStop: { _ in true },
            confirmUnfinished: { warned = true; return false },
            ensureRelay: { _ in f.probe.release("first"); return true })
        #expect(warned && result == .cancelled && f.model.isActiveSessionPersistFailed)
        #expect(f.model.currentRunID == nil && !f.model.isPreparingToQuit)
    }

    @Test("An ordinary stop preserves and freezes queued messages")
    func ordinaryStop() async throws {
        let f = try await fixture(held: ["first"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        f.model.inputText = "first"; f.model.send()
        try await wait { f.probe.continuations["first"] != nil }
        f.model.inputText = "queued"; f.model.send()
        f.model.stop(); f.probe.release("first")
        try await wait { f.model.currentRunID == nil }
        #expect(f.probe.requests.count == 1 && f.model.activeQueue.map(\.text) == ["queued"])
        f.model.dequeueNext()
        try await wait { f.probe.requests.count == 2 && f.model.currentRunID == nil }
    }

    @Test("A reply finishing during an immediate-send click dispatches the new message exactly once after its save")
    func finishingRace() async throws {
        let f = try await fixture(held: ["urgent"])
        let id = try #require(f.model.activeSessionId)
        let gate = SendSaveGate()
        defer { gate.release(); f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        try await f.queue.write { db in
            db.add(function: DatabaseFunction("hold_send_save", argumentCount: 0) { _ in gate.enterOnce(); return 1 })
            try db.execute(sql: """
                CREATE TRIGGER hold_finished BEFORE INSERT ON chat_messages
                WHEN json_extract(NEW.payload, '$.runStatus') = 'succeeded'
                BEGIN SELECT hold_send_save(); END
                """)
        }
        f.model.inputText = "first"; f.model.send()
        try await wait { gate.entered }
        let oldRun = try #require(f.model.currentRunID)
        #expect(!f.model.isRunningHere && f.model.hasUnfinishedTurnHere && f.model.isAnyRunning)
        f.model.inputText = "urgent"; f.model.send(mode: .immediate)
        #expect(f.probe.requests.count == 1 && f.model.currentRunID == oldRun)
        gate.release()
        try await wait { f.probe.continuations["urgent"] != nil }
        #expect(f.probe.requests.map(\.taskRequest) == ["first", "urgent"])
        #expect(f.model.session(id: id)?.messages[1].runStatus == .succeeded)
        f.probe.release("urgent")
        try await wait { f.model.currentRunID == nil }
        #expect(f.model.session(id: id)?.messages.filter { $0.role == .user && $0.content == "urgent" }.count == 1)
    }

    @Test("A background conversation shows its own manual approval badge with either review setting", arguments: [false, true])
    func backgroundApprovalBadge(autoReview: Bool) async throws {
        let f = try await fixture(held: ["approval"], autoReview: autoReview)
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let source = try #require(f.model.activeSessionId)
        f.model.inputText = "approval"
        f.model.send()
        try await wait { f.probe.continuations["approval"] != nil }
        f.model.newSession()
        let other = try #require(f.model.activeSessionId)
        #expect(!f.model.isAwaitingApproval(source))

        f.probe.release("approval")
        try await wait { f.model.isAwaitingApproval(source) }
        #expect(!f.model.isAutoReviewing(sessionId: source))
        #expect(!f.model.isAwaitingApproval(other))
        #expect(f.model.pendingConfirmation == nil)

        f.model.activeSessionId = source
        #expect(f.model.isAwaitingApproval(source))
        f.model.confirmPending(approved: true)
        #expect(!f.model.isAwaitingApproval(source))
        try await wait { f.model.currentRunID == nil }
        #expect(await f.probe.calls.value == 1)
    }

    @Test("Approval waits accept queued messages and can be interrupted without approving the old tool", arguments: [false, true])
    func suspendedApproval(immediate: Bool) async throws {
        let f = try await fixture(held: ["urgent"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        f.model.inputText = "approval"; f.model.send()
        try await wait { f.model.pendingConfirmation != nil && !f.model.isRunningHere }
        #expect(f.model.hasUnfinishedTurnHere && !f.model.canResumeSendQueue)
        f.model.inputText = "urgent"
        f.model.send(mode: immediate ? .immediate : .afterCurrent)
        if !immediate {
            #expect(f.model.pendingConfirmation != nil && f.probe.requests.count == 1)
            #expect(f.model.activeQueue.map(\.text) == ["urgent"])
            f.model.confirmPending(approved: false, alwaysAllow: false, persistRule: false)
        }
        try await wait { f.probe.continuations["urgent"] != nil }
        f.model.confirmPending(approved: true, alwaysAllow: true, persistRule: true) // Stale approval has no effect.
        let executions = await f.probe.calls.value
        #expect(f.model.pendingConfirmation == nil && executions == 0)
        let sessionID = try #require(f.model.activeSessionId)
        #expect(!f.model.isAwaitingApproval(sessionID))
        let saved = try #require(try await f.service.fetch(id: sessionID))
        #expect(saved.pendingConfirmation == nil)
        if immediate { #expect(saved.messages[1].runStatus == .cancelled) }
        f.probe.release("urgent")
        try await wait { f.model.currentRunID == nil }
    }

    @Test("An immediate user message cancels a question wait and keeps the remaining queue")
    func suspendedQuestion() async throws {
        let f = try await fixture(held: ["urgent"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let id = try #require(f.model.activeSessionId)
        f.model.inputText = "question"; f.model.send()
        try await wait { f.model.pendingQuestion != nil && !f.model.isRunningHere }
        #expect(!f.model.isAwaitingApproval(id))
        f.model.inputText = "queued"; f.model.send()
        #expect(f.model.sendQueueStatus == L.string("chat.queue.waiting_input") && !f.model.canResumeSendQueue)
        f.model.inputText = "urgent"; f.model.send(mode: .immediate)
        try await wait { f.probe.continuations["urgent"] != nil }
        #expect(f.model.pendingQuestion == nil && f.model.activeQueue.map(\.text) == ["queued"])
        f.model.answerQuestion(.init(values: ["choice": .text("A")]))
        let saved = try #require(try await f.service.fetch(id: id))
        #expect(saved.pendingQuestion == nil && saved.messages[1].runStatus == .cancelled)
        f.probe.release("urgent")
        try await wait { f.probe.requests.count == 3 && f.model.currentRunID == nil }
    }

    @Test("Immediate sending pauses an active goal before starting the user turn")
    func interruptGoal() async throws {
        let f = try await fixture(held: ["goal-segment", "urgent"])
        defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
        let id = try #require(f.model.activeSessionId)
        let definition = GoalDefinition(title: "Fixture goal", objective: "Collect the supplied evidence", criteria: [.init(text: "Review the evidence")])
        #expect(await f.model.startGoal(definition, expectedSessionID: id))
        try await wait { f.probe.continuations["goal-segment"] != nil }
        f.model.inputText = "urgent"; f.model.send(mode: .immediate)
        f.probe.release("goal-segment")
        try await wait { f.probe.continuations["urgent"] != nil }
        #expect(f.model.activeGoal?.status == .paused && f.model.activeGoal?.attemptCount == 1)
        #expect(f.probe.requests.count == 2 && f.probe.requests.last?.goalProgress == nil)
        f.probe.release("urgent")
        try await wait { f.model.currentRunID == nil }
        #expect(f.probe.requests.count == 2)
    }

    @Test("Priority release is bound to both session and run; failure keeps the reserved message and its attachments")
    func priorityIdentityAndRollback() {
        var queue = ChatViewModel.ChatSendQueue()
        let session = UUID(), other = UUID(), run = ChatRunID()
        let attachment = URL(fileURLWithPath: "/private/tmp/synthetic-chat-send.txt")
        let urgent = ChatViewModel.QueuedMessage(text: "urgent", attachments: [attachment], engineInstruction: nil)
        queue.enqueue(.init(text: "ordinary", attachments: [], engineInstruction: nil), for: session)
        let accepted = queue.requestImmediate(urgent, for: session, after: run)
        #expect(accepted)
        queue.releaseImmediate(for: other, after: run)
        queue.releaseImmediate(for: session, after: ChatRunID())
        #expect(queue.reserveNext(for: session) == nil)
        #expect(queue.attachmentURLs.contains(attachment))
        queue.releaseImmediate(for: session, after: run)
        #expect(queue.reserveNext(for: session)?.id == urgent.id)
        queue.rollbackReservation(for: session)
        #expect(queue.immediate(for: session)?.message.id == urgent.id)
        #expect(queue.reserveNext(for: session)?.id == urgent.id)
        queue.commitReservation(for: session)
        #expect(queue.reserveNext(for: session)?.text == "ordinary")
    }

    @Test("Queue controls render in three languages at narrow and wide sizes")
    func nativePresentation() async throws {
        guard let directory = ProcessInfo.processInfo.environment["AGROOM_CHAT_SEND_SNAPSHOT_DIR"] else { return }
        _ = NSApplication.shared
        let previous = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = previous }
        let items = [ChatViewModel.QueuedMessage(text: "Compare the two reports and list the differences", attachments: [], engineInstruction: nil),
                     ChatViewModel.QueuedMessage(text: "继续检查这份资料", attachments: [], engineInstruction: nil)]
        let urgent = ChatViewModel.QueuedMessage(text: "Use the corrected date for this request", attachments: [], engineInstruction: nil)
        for language in [AppLanguage.simplifiedChinese, .traditionalChinese, .english] {
            LanguageManager.shared.currentLanguage = language
            for width in [420.0, 760.0] {
                for stopping in [false, true] {
                    for dark in [false, true] {
                        let card = QueuedMessagesCard(items: items, immediateItem: stopping ? urgent : nil,
                            isRunning: true, isFull: false,
                            statusText: stopping ? L.string("chat.queue.stopping_then_send") : nil,
                            canSendImmediately: !stopping, canResume: false,
                            onRemove: { _ in }, onClear: {}, onSendNext: {}, onSendImmediately: { _ in })
                        let content = card.padding(16).frame(width: width, height: 190, alignment: .top)
                            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, dark ? .dark : .light)
                        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 190),
                            styleMask: [.borderless], backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        window.contentView = NSHostingView(rootView: content)
                        window.orderFront(nil)
                        try await Task.sleep(for: .milliseconds(100))
                        let view = try #require(window.contentView)
                        view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        let name = "queue-\(language.rawValue)-\(Int(width))-\(stopping ? "stopping" : "running")-\(dark ? "dark" : "light").png"
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
                        window.close()
                    }
                }
            }
        }
    }

    @Test("Native composer renders at narrow and regular widths with maximum reading size",
          .enabled(if: ProcessInfo.processInfo.environment["AGROOM_UI_DESIGN_SNAPSHOT_DIR"] != nil))
    func nativeComposerPresentation() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["AGROOM_UI_DESIGN_SNAPSHOT_DIR"])
        _ = NSApplication.shared
        let previousLanguage = LanguageManager.shared.currentLanguage
        let previousLargeText = InterfaceTypographyPreferences.shared.isLarge
        let defaults = UserDefaults.standard
        let sizeKey = ReadingTypography.preferenceKey
        let columnKey = "chat.layout.sessionColumnWidth"
        let previousSize = defaults.object(forKey: sizeKey)
        let previousColumn = defaults.object(forKey: columnKey)
        let providerKey = "agroom.chat.providerId"
        let previousProvider = defaults.object(forKey: providerKey)
        defer {
            LanguageManager.shared.currentLanguage = previousLanguage
            InterfaceTypographyPreferences.shared.isLarge = previousLargeText
            defaults.set(previousSize, forKey: sizeKey)
            defaults.set(previousColumn, forKey: columnKey)
            defaults.set(previousProvider, forKey: providerKey)
        }
        let globalQueue = try DatabaseQueue()
        try DatabaseBootstrap.prepareGlobal(globalQueue)
        let providers = ProviderConfigService(databaseQueue: globalQueue)
        let provider = LLMProviderConfig(name: "Project research and document review model", endpoint: "https://ui-fixture.invalid/v1", model: "ui-layout-model")
        try await providers.save(provider, apiKey: nil)
        defaults.set(provider.id.uuidString, forKey: providerKey)
        defaults.set(220.0, forKey: columnKey)
        for language in AppLanguage.allCases where language != .system {
            LanguageManager.shared.currentLanguage = language
            for narrow in [false, true] {
                InterfaceTypographyPreferences.shared.isLarge = narrow
                defaults.set(narrow ? 30 : ReadingTypography.defaultSize, forKey: sizeKey)
                for dark in [false, true] {
                    let f = try await fixture(providerService: providers)
                    defer { f.probe.releaseAll(); try? FileManager.default.removeItem(at: f.root) }
                    f.model.inputText = "Review these project notes."
                    let navigationWidth: CGFloat = LanguageManager.shared.usesCompactLabels ? 160 : 220
                    let chatWidth: CGFloat = narrow ? 546 : 1120
                    let width = navigationWidth + 1 + chatWidth
                    let content = HStack(spacing: 0) {
                        SidebarNavigationList(spaceStore: SpaceStore(space: .work, databaseQueue: f.queue),
                            selection: .chat, pendingTeamApprovals: 12, onSelect: { _ in })
                            .frame(width: navigationWidth)
                        Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
                        ChatView(spaceScope: f.model.spaceScope, viewModel: f.model)
                            .frame(width: chatWidth)
                    }
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .environment(\.layoutDirection, LanguageManager.shared.layoutDirection)
                    .environment(\.locale, Locale(identifier: language.rawValue))
                    let host = NSHostingView(rootView: AnyView(content))
                    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: width, height: 880),
                        styleMask: [.titled], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = host
                    window.orderFront(nil)
                    defer {
                        host.rootView = AnyView(EmptyView())
                        window.contentView = nil
                        window.close()
                    }
                    try await Task.sleep(for: .milliseconds(120))
                    host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let name = "workspace-\(language.rawValue)-\(narrow ? "narrow-large" : "regular")-\(dark ? "dark" : "light").png"
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))

                }
            }
        }
    }

}

private final class SendSaveGate: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var started = false
    var entered: Bool { lock.withLock { started } }
    func enterOnce() {
        let first = lock.withLock { if started { return false }; started = true; return true }
        if first { _ = semaphore.wait(timeout: .now() + 10) }
    }
    func release() { semaphore.signal() }
}

private actor CallCounter {
    var value = 0
    func increment() { value += 1 }
}

private struct ApprovalTool: DispatcherTool {
    let calls: CallCounter
    var definition: ToolDefinition {
        .init(name: "fixture_write", description: "Synthetic confirmation", parametersSchemaJSON: #"{"type":"object","properties":{}}"#)
    }
    var requiresConfirmation: Bool { true }
    func execute(argumentsJSON: String) async throws -> String { await calls.increment(); return "written" }
}

private final class SendFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let messages = object["messages"] as? [[String: Any]] ?? []
            let scenario = request.value(forHTTPHeaderField: "X-Send-Scenario") ?? ""
            let needsCall = ["approval", "question", "arranged-agent"].contains(scenario) && !messages.contains { $0["role"] as? String == "tool" }
            var tool = scenario == "question" ? "ask_user" : "fixture_write"
            var arguments = scenario == "question"
                ? #"{"title":"Choice","prompt":"Choose one","fields":[{"id":"choice","label":"Choice","type":"single_choice","options":["A","B"]}]}"# : "{}"
            if scenario == "arranged-agent" {
                let schemas = object["tools"] as? [[String: Any]] ?? []
                let names = schemas.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
                if let name = names.first(where: { $0.hasPrefix("agent_") }) { tool = name; arguments = #"{"message":"Investigate"}"# }
                else { tool = "skill_load"; arguments = #"{"name":"research"}"# }
            }
            let delta: [String: Any] = needsCall
                ? ["tool_calls": [["index": 0, "id": "call-1", "type": "function", "function": ["name": tool, "arguments": arguments]]]]
                : ["content": "Fixture reply"]
            let event: [String: Any] = ["choices": [["index": 0, "delta": delta, "finish_reason": needsCall ? "tool_calls" : "stop"]],
                                       "usage": ["prompt_tokens": 10, "completion_tokens": 3]]
            let body = "data: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\ndata: [DONE]\n\n"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
