import Foundation
import Observation
import AgRoomCore

extension ChatViewModel {
    func reloadChatModels() async {
        let ticket = UUID()
        chatModelsLoadID = ticket
        do {
            let choices = try await spaceScope.providerService?.chatModelChoices() ?? []
            guard !Task.isCancelled, spaceScope.isCurrent, chatModelsLoadID == ticket else { return }
            if chatModels != choices { chatModels = choices }
        } catch {
            guard !Task.isCancelled, spaceScope.isCurrent, chatModelsLoadID == ticket else { return }
            errorMessage = L.string("model.parameters.load_failed")
        }
    }

    /// Pure lookup on the composer snapshot; looking at a session never writes a preference.
    func selectedChatModel(for sessionID: UUID?) -> ChatModelChoice? {
        let bound: UUID?
        if let sessionID {
            guard let owner = session(id: sessionID) else { return nil }
            bound = pendingProviderIDs[sessionID] ?? owner.providerID
        } else { bound = nil }
        let chosen: ChatModelChoice?
        if let bound {
            chosen = chatModels.first { $0.id == bound } // Disabled/deleted is deliberately not a fallback.
        } else {
            let preferred = ProviderConfigService.defaultProviderID
            chosen = chatModels.first { $0.id == preferred } ?? chatModels.first
        }
        guard var chosen else { return nil }
        if let pending = pendingReasoning[chosen.id], pending.provider == chosen.provider {
            chosen.parameters.preferences.reasoningEffort = pending.effort
        }
        return chosen
    }

    func chooseReasoning(_ effort: ReasoningEffort, for choice: ChatModelChoice) {
        guard spaceScope.isCurrent, let service = spaceScope.providerService?.modelParameters,
              pendingReasoning[choice.id] == nil, chatModels.contains(where: { $0.provider == choice.provider }) else { return }
        pendingReasoning[choice.id] = (choice.provider, effort)
        Task {
            defer { pendingReasoning[choice.id] = nil }
            do {
                try await service.setReasoningEffort(effort, provider: choice.provider, mode: .chat)
                if let index = chatModels.firstIndex(where: { $0.provider == choice.provider }) {
                    chatModels[index].parameters.preferences.reasoningEffort = effort
                }
            } catch { errorMessage = L.string("model.parameters.save_failed") }
        }
    }
}

struct ChatComposerPreferencesSnapshot: Equatable, Sendable {
    var quickPrompts: [String] = []
    var promptSnippets: [ChatPromptSnippet] = []
    var taskBudget = ProductTaskBudget()
    var modelPrices: [ProductModelPrice] = []
}

/// One chat view owns its snapshot. Leaving the page invalidates both successful
/// replies and failures, even when the same cached chat model is opened again.
@MainActor @Observable
final class ChatComposerPreferencesModel {
    private(set) var snapshot = ChatComposerPreferencesSnapshot()
    @ObservationIgnored private var loadID: UUID?

    func reload(from service: ProductPreferencesService, space: AppSpace? = nil, isCurrent: () -> Bool) async -> String? {
        await reload(isCurrent: isCurrent) {
            let prompts = try await service.quickPrompts()
            let budget = try await service.load(ProductTaskBudget.self, key: "task-budget") ?? ProductTaskBudget()
            let prices = try await service.load([ProductModelPrice].self, key: "model-prices") ?? []
            var snippets = try await service.load([ChatPromptSnippet].self, key: ChatPromptSnippetStore.preferencesKey)
            if snippets == nil, let space {
                let legacy = ChatPromptSnippetStore.loadLegacy(space: space)
                if !legacy.isEmpty {
                    try? await service.save(legacy, key: ChatPromptSnippetStore.preferencesKey)
                    snippets = legacy
                }
            }
            return ChatComposerPreferencesSnapshot(
                quickPrompts: prompts,
                promptSnippets: snippets ?? [],
                taskBudget: budget,
                modelPrices: prices
            )
        }
    }

    func reload(isCurrent: () -> Bool, read: @MainActor () async throws -> ChatComposerPreferencesSnapshot) async -> String? {
        guard !Task.isCancelled, isCurrent() else { return nil }
        let ticket = UUID()
        loadID = ticket
        do {
            let value = try await read()
            guard !Task.isCancelled, loadID == ticket, isCurrent() else { return nil }
            if snapshot != value { snapshot = value }
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            guard !Task.isCancelled, loadID == ticket, isCurrent() else { return nil }
            HubLogger.shared.warning("Chat preferences load failed: \(HubLogger.safeErrorSummary(error))")
            return L.actionableError(error, fallbackKey: "product.chat.preferences.load.failed")
        }
    }

    func updateTaskBudget(_ value: ProductTaskBudget) {
        invalidate()
        snapshot.taskBudget = value
    }

    func invalidate() {
        loadID = nil
    }
}
