import Foundation

/// Per-run selection from already space-scoped data. No global cache or filesystem access.
enum PromptContextSelection {
    static func budgetedMemories(_ ranked: [MemoryItem], tokenBudget: Int = 1_200) -> [MemoryItem] {
        var remaining = max(0, tokenBudget)
        var result: [MemoryItem] = []
        for var item in ranked {
            if result.count == 8 { break }
            if item.content.count > 900 {
                item.content = String(item.content.prefix(600))
                    + "\n[Memory excerpt omitted; use memory_search to retrieve the stored entry.]\n"
                    + String(item.content.suffix(200))
            }
            let size = TokenEstimator.estimate(item.content) + 12
            guard size <= remaining else { continue }
            result.append(item); remaining -= size
        }
        return result
    }

    static func skills(_ items: [Skill], query: String, preferred: Set<String>, tokenBudget: Int = 900) -> [Skill] {
        let words = KnowledgeRanker.tokenize(String(query.prefix(8_000)))
        let ranked = items.filter(\.isEnabled).sorted {
            let lhs = score($0.name + " " + $0.alias + " " + $0.description, words: words) + (preferred.contains($0.name) ? 100 : 0)
            let rhs = score($1.name + " " + $1.alias + " " + $1.description, words: words) + (preferred.contains($1.name) ? 100 : 0)
            return lhs != rhs ? lhs > rhs : $0.name < $1.name
        }
        var remaining = max(0, tokenBudget)
        var result: [Skill] = []
        for var skill in ranked.prefix(8) {
            skill.description = String(skill.description.prefix(160))
            let size = TokenEstimator.estimate(skill.name + skill.alias + skill.description) + 12
            guard size <= remaining else { continue }
            result.append(skill); remaining -= size
        }
        return result
    }

    static func agents(_ items: [Agent], query: String, preferred: Set<String> = []) -> [Agent] {
        let words = KnowledgeRanker.tokenize(String(query.prefix(8_000)))
        return items.filter(\.isEnabled).sorted {
            let lhs = score($0.name + " " + $0.nickname + " " + $0.description, words: words)
                + (preferred.contains($0.toolName) ? 10_000 : 0)
            let rhs = score($1.name + " " + $1.nickname + " " + $1.description, words: words)
                + (preferred.contains($1.toolName) ? 10_000 : 0)
            return lhs != rhs ? lhs > rhs : $0.toolName < $1.toolName
        }.prefix(6).map { agent in
            var bounded = agent
            bounded.description = String(agent.description.prefix(240))
            return bounded
        }
    }

    /// Metadata hints only, from the already-authorized current-space roster. Never executes.
    static func explicitlyNames(_ agent: Agent, query: String) -> Bool {
        let request = String(query.prefix(8_000)).lowercased()
        return [agent.toolName, agent.name, agent.nickname].contains {
            let name = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return name.count >= 2 && request.contains(name)
        }
    }

    static func recommendedAgentTools(_ items: [Agent], query: String, domains: Set<LocalIntentDomain>) -> [String] {
        let words = KnowledgeRanker.tokenize(String(query.prefix(8_000)))
        let domainWords = KnowledgeRanker.tokenize(domains.subtracting([.conversation, .unknown, .agents])
            .map(\.description).sorted().joined(separator: " "))
        let ranked = items.filter(\.isEnabled).compactMap { agent -> (String, Int)? in
            let named = explicitlyNames(agent, query: query)
            let metadata = agent.name + " " + agent.nickname + " " + agent.description
            let relevance = 4 * score(metadata, words: words) + score(metadata, words: domainWords)
            guard named || relevance > 0 else { return nil }
            return (agent.toolName, relevance + (named ? 10_000 : 0))
        }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        return ranked.prefix(2).map(\.0)
    }

    private static func score(_ text: String, words: Set<String>) -> Int {
        let text = text.lowercased()
        return words.reduce(0) { $0 + (text.contains($1) ? min(12, $1.count) : 0) }
    }
}
