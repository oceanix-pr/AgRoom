import Foundation
import Observation
import AgRoomCore

@MainActor @Observable
final class TeamDiscussionModel {
    let spaceScope: SpaceScope
    let space: AppSpace
    var discussions: [TeamDiscussion] = []
    var agents: [Agent] = []
    var selectedID: UUID?
    var input = ""
    var error: String?
    private(set) var isRunning = false
    private(set) var isStopping = false
    private(set) var activeSpeaker: String?
    private var turn: Task<Void, Never>?
    private var turnID: UUID?
    private var drafts: [UUID: String] = [:]

    init(spaceScope: SpaceScope, space: AppSpace) { self.spaceScope = spaceScope; self.space = space }
    var selected: TeamDiscussion? { discussions.first { $0.id == selectedID } }
    private var store: TeamDiscussionStore? { spaceScope.makeTeamDiscussionStore() }

    func select(_ id: UUID?) {
        guard !isRunning else { return }
        if let selectedID { drafts[selectedID] = input }
        selectedID = id; input = id.flatMap { drafts[$0] } ?? ""; error = nil
    }

    func load(requestedID: UUID? = nil) async {
        do {
            guard let store, let agentService = spaceScope.makeAgentService() else { throw TeamDiscussionError.unavailable }
            async let records = store.list()
            async let members = agentService.getAll()
            let (loaded, loadedAgents) = try await (records, members)
            guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space, !isRunning else { return }
            discussions = loaded; agents = loadedAgents.filter(\.isEnabled)
            if let requestedID, let record = try await store.discussion(id: requestedID) {
                replace(record); selectedID = record.id
            } else if selectedID == nil || selected == nil { selectedID = discussions.first?.id }
        } catch { present(error) }
    }

    func configure(title: String, members: [UUID], creating: Bool) async -> Bool {
        do {
            guard !isRunning, spaceScope.isCurrent && spaceScope.space == space, let store else { throw TeamDiscussionError.unavailable }
            var draft = creating ? TeamDiscussion(title: title) : (selected ?? TeamDiscussion(title: title))
            draft.title = title; draft.memberIDs = members
            let saved = try await store.save(draft)
            guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space else { return false }
            replace(saved)
            if creating { select(saved.id) }
            else { selectedID = saved.id }
            error = nil
            return true
        } catch { present(error); return false }
    }

    func start(target: UUID?, rounds: Int, summary: Bool, includeInput: Bool) {
        guard !isRunning, let original = selected, !original.memberIDs.isEmpty, spaceScope.isCurrent && spaceScope.space == space else { return }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !includeInput || (!text.isEmpty && text.count <= TeamDiscussionPolicy.maxInputCharacters) else { return }
        let ticket = UUID(); turnID = ticket; isRunning = true; isStopping = false; error = nil
        let language = LanguageManager.shared.activeLanguageName
        turn = Task { [weak self] in
            guard let self else { return }
            defer {
                if turnID == ticket { isRunning = false; isStopping = false; activeSpeaker = nil; turn = nil; turnID = nil }
            }
            do {
                guard let store, let service = spaceScope.makeAgentService() else { throw TeamDiscussionError.unavailable }
                let currentAgents = try await service.getAll()
                guard current(ticket, original.id) else { return }
                let order = try TeamDiscussionPolicy.speakers(members: original.memberIDs, target: target, rounds: rounds)
                guard original.messages.count + (includeInput ? 1 : 0) + (summary ? 1 : order.count) <= TeamDiscussionPolicy.maxMessages else {
                    throw TeamDiscussionError.limitReached
                }
                var discussion = original
                if includeInput {
                    discussion.messages.append(.init(kind: .user, speaker: L.string("team.discussion.you"), text: text))
                    discussion = try await store.save(discussion)
                    guard current(ticket, original.id) else { return }
                    replace(discussion); input = ""
                }
                let first = try requireDiscussionAgent(currentAgents, id: target ?? original.memberIDs.first)
                guard let provider = try await spaceScope.makeConfiguredProvider(configurationID: first.providerID,
                    source: "team-discussion") else { throw LLMError.providerUnavailable }
                let configurations = try await spaceScope.providerService?.getAll() ?? []
                let preferences = try await spaceScope.makeProductPreferencesService()?.load(ProductTaskBudget.self, key: "task-budget")
                let checkpoint = preferences?.checkpoint()
                let ledger = ExecutionBudgetLedger(maxTokens: checkpoint?.maxTokens, maxToolCalls: checkpoint?.maxToolCalls ?? 40,
                    deadline: checkpoint?.deadline ?? Date().addingTimeInterval(300), restoring: checkpoint)
                let runner = TeamDiscussionRunner(store: store, generator: TeamDiscussionGenerator(provider: provider,
                    configurations: configurations))
                _ = try await runner.run(discussion: discussion, agents: currentAgents, target: target, rounds: rounds,
                    summary: summary, language: language, budgetLedger: ledger) { [weak self] record, speaker in
                    await self?.observe(record, speaker: speaker, ticket: ticket)
                }
            } catch is CancellationError {
                // Already committed messages remain available after stopping.
            } catch {
                guard current(ticket, original.id) else { return }
                present(error)
                if let latest = try? await store?.discussion(id: original.id) { replace(latest) }
            }
        }
    }

    func stop() { guard isRunning else { return }; isStopping = true; turn?.cancel() }

    func delete(_ id: UUID) async {
        if selectedID == id, isRunning { stop(); await turn?.value }
        do {
            guard spaceScope.isCurrent && spaceScope.space == space, let store else { throw TeamDiscussionError.unavailable }
            try await store.delete(id: id)
            discussions.removeAll { $0.id == id }
            if selectedID == id { selectedID = discussions.first?.id }
        } catch { present(error) }
    }

    private func observe(_ record: TeamDiscussion, speaker: String?, ticket: UUID) {
        guard current(ticket, record.id) else { return }
        replace(record); activeSpeaker = speaker
    }
    private func current(_ ticket: UUID, _ id: UUID) -> Bool {
        !Task.isCancelled && turnID == ticket && selectedID == id && spaceScope.isCurrent && spaceScope.space == space
    }
    private func replace(_ record: TeamDiscussion) {
        if let index = discussions.firstIndex(where: { $0.id == record.id }) {
            guard discussions[index].revision <= record.revision else { return }
            discussions[index] = record
        } else { discussions.append(record) }
        discussions.sort { $0.updatedAt > $1.updatedAt }
    }
    private func present(_ error: Error) {
        self.error = L.actionableError(error, fallbackKey: "team.discussion.error")
    }
}

private func requireDiscussionAgent(_ agents: [Agent], id: UUID?) throws -> Agent {
    guard let id, let agent = agents.first(where: { $0.id == id && $0.isEnabled }) else { throw TeamDiscussionError.invalidSelection }
    return agent
}
