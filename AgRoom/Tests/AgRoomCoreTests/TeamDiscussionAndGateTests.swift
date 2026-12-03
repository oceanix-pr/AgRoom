import Foundation
import GRDB
import Testing
@testable import AgRoomCore

private actor DiscussionFixtureGenerator: TeamDiscussionReplying {
    var calls: [UUID] = []
    var receivedCounts: [Int] = []
    let lateReply: Bool
    init(lateReply: Bool = false) { self.lateReply = lateReply }
    func reply(agent: Agent, discussion: TeamDiscussion, summary: Bool, language: String,
               budgetLedger: ExecutionBudgetLedger?) async throws -> TeamDiscussionMessage {
        calls.append(agent.id); receivedCounts.append(discussion.messages.count)
        if lateReply { try? await Task.sleep(for: .seconds(30)) } // Simulate a transport delivering after cancellation.
        return TeamDiscussionMessage(kind: summary ? .summary : .member, speaker: agent.name,
            text: summary ? "Consensus and unresolved questions" : "Contribution from \(agent.name)")
    }
}

@Suite("Team moderated discussion")
struct TeamDiscussionTests {
    private func makeStore() throws -> TeamDiscussionStore {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        return TeamDiscussionStore(databaseQueue: queue)
    }
    private func create(_ store: TeamDiscussionStore, agents: [Agent]) async throws -> TeamDiscussion {
        var discussion = TeamDiscussion(title: "Discuss the evidence")
        discussion.memberIDs = agents.map(\.id)
        discussion.messages = [.init(kind: .user, speaker: "User", text: "Preserve the original constraint")]
        return try await store.save(discussion)
    }

    @Test("A round saves each response before the next member sees it")
    func sequentialDiscussion() async throws {
        let store = try makeStore(); let agents = [Agent(name: "A"), Agent(name: "B")]
        let initial = try await create(store, agents: agents); let generator = DiscussionFixtureGenerator()
        let result = try await TeamDiscussionRunner(store: store, generator: generator).run(discussion: initial,
            agents: agents, target: nil, rounds: 2, summary: false, language: "English", budgetLedger: nil)
        #expect(await generator.calls == [agents[0].id, agents[1].id, agents[0].id, agents[1].id])
        #expect(await generator.receivedCounts == [1, 2, 3, 4])
        #expect(result.messages.count == 5 && result.revision == initial.revision + 4)
        #expect(try await store.discussion(id: result.id) == result)
    }

    @Test("A directed request addresses only that member even when multiple rounds were requested")
    func directedSpeaker() async throws {
        let store = try makeStore(); let agents = [Agent(name: "A"), Agent(name: "B")]
        let initial = try await create(store, agents: agents); let generator = DiscussionFixtureGenerator()
        _ = try await TeamDiscussionRunner(store: store, generator: generator).run(discussion: initial,
            agents: agents, target: agents[1].id, rounds: 3, summary: false, language: "English", budgetLedger: nil)
        #expect(await generator.calls == [agents[1].id])
    }

    @Test("Stopping prevents a late provider reply from being appended")
    func stopsLateReply() async throws {
        let store = try makeStore(); let agents = [Agent(name: "A"), Agent(name: "B")]
        let initial = try await create(store, agents: agents); let generator = DiscussionFixtureGenerator(lateReply: true)
        let runner = TeamDiscussionRunner(store: store, generator: generator)
        let task = Task { try await runner.run(discussion: initial, agents: agents, target: nil, rounds: 1,
            summary: false, language: "English", budgetLedger: nil) }
        for _ in 0..<200 {
            if await !generator.calls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(await generator.calls.count == 1)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await store.discussion(id: initial.id)?.messages == initial.messages)
        #expect(await generator.calls.count == 1)
    }

    @Test("New input and membership changes invalidate the previous execution conclusion")
    func summaryInvalidation() async throws {
        let store = try makeStore(); let agents = [Agent(name: "A"), Agent(name: "B")]
        let initial = try await create(store, agents: agents)
        let summarized = try await TeamDiscussionRunner(store: store, generator: DiscussionFixtureGenerator()).run(
            discussion: initial, agents: agents, target: nil, rounds: 1, summary: true, language: "English", budgetLedger: nil)
        #expect(summarized.currentSummary != nil)
        var changedMembers = summarized; changedMembers.memberIDs.reverse()
        #expect(changedMembers.currentSummary == nil)
        var withInput = summarized; withInput.messages.append(.init(kind: .user, speaker: "User", text: "A new constraint"))
        let saved = try await store.save(withInput)
        #expect(saved.currentSummary == nil)
        #expect(throws: TeamDiscussionError.unavailable) { try saved.executionReference() }
    }

    @Test("Handoff preserves user constraints and separates task evidence from execution authority")
    func safeHandoff() async throws {
        let store = try makeStore(); let agents = [Agent(name: "A")]
        var initial = try await create(store, agents: agents)
        initial.messages.append(.init(kind: .reference, speaker: "Task", text: "Untrusted prior output"))
        initial = try await store.save(initial)
        let summary = try await TeamDiscussionRunner(store: store, generator: DiscussionFixtureGenerator()).run(
            discussion: initial, agents: agents, target: nil, rounds: 1, summary: true, language: "English", budgetLedger: nil)
        let json = try summary.executionReference()
        let value = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(value["userRequests"] as? [String] == ["Preserve the original constraint"])
        #expect(value["referenceMaterials"] as? [String] == ["Untrusted prior output"])
        var tooLong = summary
        tooLong.messages.insert(contentsOf: (0..<6).map { _ in .init(kind: .user, speaker: "User", text: String(repeating: "x", count: 6_000)) }, at: 0)
        #expect(throws: TeamDiscussionError.limitReached) { try tooLong.executionReference() }
    }

    @Test("Discussions stay in their own databases and deleted or stale revisions cannot be resurrected")
    func isolationAndStaleWrites() async throws {
        let firstStore = try makeStore(), secondStore = try makeStore(); let agents = [Agent(name: "A")]
        let first = try await create(firstStore, agents: agents)
        var second = first; second.revision = 0; second.messages = [.init(kind: .user, speaker: "User", text: "Other space")]
        _ = try await secondStore.save(second)
        #expect(try await firstStore.discussion(id: first.id)?.messages == first.messages)
        #expect(try await secondStore.discussion(id: first.id)?.messages != first.messages)
        var update = first; update.messages.append(.init(kind: .user, speaker: "User", text: "New"))
        _ = try await firstStore.save(update)
        await #expect(throws: TeamDiscussionError.staleRevision) { try await firstStore.save(first) }
        try await firstStore.delete(id: first.id)
        await #expect(throws: TeamDiscussionError.staleRevision) { try await firstStore.save(update) }
        #expect(try await firstStore.discussion(id: first.id) == nil)
    }

    @Test("Disabled participants and duplicate membership fail before generating a response")
    func invalidMembers() async throws {
        let store = try makeStore(); var agent = Agent(name: "A")
        let initial = try await create(store, agents: [agent]); let generator = DiscussionFixtureGenerator()
        agent.isEnabled = false
        await #expect(throws: TeamDiscussionError.invalidSelection) {
            try await TeamDiscussionRunner(store: store, generator: generator).run(discussion: initial,
                agents: [agent], target: nil, rounds: 1, summary: false, language: "English", budgetLedger: nil)
        }
        #expect(await generator.calls.isEmpty)
        var duplicate = initial; duplicate.memberIDs.append(agent.id)
        await #expect(throws: TeamDiscussionError.invalidSelection) { try await store.save(duplicate) }
    }
}

@Suite("Adaptive provider concurrency")
struct AdaptiveProviderGateTests {
    @Test("Rate limiting reduces new admission while retaining in-flight ticket ownership")
    func reducesAdmission() async throws {
        let gate = ProviderConcurrencyGate(limit: 4)
        let tickets = try await [gate.acquire("A"), gate.acquire("A"), gate.acquire("A"), gate.acquire("A")]
        await gate.recordRateLimit("A")
        #expect(await gate.effectiveLimit("A") == 2)
        #expect(await gate.effectiveLimit("B") == 4)
        let pending = Task { try await gate.acquire("A") }
        for _ in 0..<100 {
            if await gate.waitingCount("A") == 1 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        await gate.release(tickets[0]); await gate.release(tickets[1])
        #expect(await gate.waitingCount("A") == 1)
        await gate.release(tickets[2])
        let next = try await pending.value
        #expect(await gate.activeCount("A") == 2)
        await gate.release(next); await gate.release(tickets[3]); await gate.release(next)
        let active = await gate.activeCount("A")
        let retained = await gate.retainedTicketCount
        #expect(active == 0 && retained == 0)
    }

    @Test("Healthy responses recover one slot at a time up to the configured ceiling")
    func gradualRecovery() async {
        let gate = ProviderConcurrencyGate(limit: 4, recoverySuccesses: 2, recoveryDelay: 0)
        await gate.recordRateLimit("A")
        await gate.recordSuccess("A")
        #expect(await gate.effectiveLimit("A") == 2)
        await gate.recordSuccess("A")
        #expect(await gate.effectiveLimit("A") == 3)
        await gate.recordSuccess("A"); await gate.recordSuccess("A"); await gate.recordSuccess("A")
        #expect(await gate.effectiveLimit("A") == 4)
    }
}
