import SwiftUI
import AgRoomCore

/// On-demand metadata for one visible picker. Never scan the skill directory per keystroke.
struct ArrangementCatalog: Sendable {
    var agents: [Agent] = []
    var skills: [Skill] = []

    @MainActor static func load(scope: SpaceScope, space: AppSpace) async throws -> Self {
        guard scope.isCurrent, scope.space == space, let service = scope.makeAgentService(), let store = scope.makeSkillStore() else { throw TurnArrangementError.unavailable }
        async let agents = service.getAll()
        async let skills = store.metadataSnapshot()
        let (members, library) = try await (agents, skills)
        try Task.checkCancellation()
        guard scope.isCurrent, scope.space == space else { throw CancellationError() }
        return Self(agents: members.filter(\.isEnabled), skills: library.filter(\.isEnabled))
    }
    static func matches(_ query: String, name: String, alias: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query) || alias.localizedStandardContains(query)
    }
    static func agentLabel(_ agent: Agent) -> String { "\(agent.displayName) · \(agent.id.uuidString.prefix(8))" }
    static func agentDisplayLabel(_ agent: Agent, among agents: [Agent]) -> String {
        let isDuplicate = agents.filter { $0.displayName == agent.displayName }.count > 1
        return isDuplicate ? agentLabel(agent) : agent.displayName
    }
    static func skillLabel(_ skill: Skill) -> String { skill.alias.isEmpty ? skill.name : "\(skill.alias) /\(skill.name)" }
}

/// Bounded, literal matching for a user-requested preview. Nothing found here can authorize a run.
/// All offsets are UTF-16 offsets into the same NSString; masking names avoids treating a skill
/// called “review” or an agent called “评审助手” as a collaboration mode.
struct ArrangementTextIndex {
    private let text: NSString
    init(_ input: String) { text = input as NSString }

    private func wordUnit(_ offset: Int) -> Bool {
        guard (0..<text.length).contains(offset) else { return false }
        let c = text.character(at: offset)
        return (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) || c == 95 || c == 45
    }

    private func next(_ term: String, from start: Int) -> NSRange? {
        guard !term.isEmpty else { return nil }
        var offset = start
        while offset < text.length {
            let range = text.range(of: term, options: [.caseInsensitive], range: NSRange(location: offset, length: text.length - offset))
            guard range.location != NSNotFound, range.length > 0 else { return nil }
            offset = NSMaxRange(range)
            if !(wordUnit(range.location - 1) && wordUnit(range.location)) && !(wordUnit(offset - 1) && wordUnit(offset)) { return range }
        }
        return nil
    }

    func containsWord(_ term: String) -> Bool { next(term, from: 0) != nil }

    func mentions<ID>(_ choices: [(ID, [String])], excluding otherMarker: unichar) throws -> [(id: ID, range: NSRange)] {
        var found: [(id: ID, range: NSRange)] = []
        for (id, aliases) in choices {
            var ranges: [Int: NSRange] = [:]
            for alias in Set(aliases) {
                var offset = 0
                while let r = next(alias, from: offset) {
                    offset = NSMaxRange(r)
                    if r.location > 0, text.character(at: r.location - 1) == otherMarker { continue }
                    // The @ separator inside an email address does not introduce an agent.
                    if r.location > 1, text.character(at: r.location - 1) == 64, wordUnit(r.location - 2) { continue }
                    if (ranges[r.location]?.length ?? 0) < r.length { ranges[r.location] = r }
                    guard ranges.count + found.count <= TurnExecutionSpec.maxStages else { throw TurnArrangementError.mismatch }
                }
            }
            found.append(contentsOf: ranges.values.map { (id, $0) })
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    func wording(memberRanges: [NSRange], skillRanges: [NSRange]) throws -> Self {
        let memberStarts = Set(memberRanges.map(\.location)), skillStarts = Set(skillRanges.map(\.location))
        for i in 0..<text.length {
            let marker = text.character(at: i)
            if marker == 64, !wordUnit(i - 1), !memberStarts.contains(i + 1) { throw TurnArrangementError.mismatch }
            if marker == 47, (i == 0 || text.rangeOfCharacter(from: .whitespacesAndNewlines, options: [], range: NSRange(location: i - 1, length: 1)).location != NSNotFound),
               !skillStarts.contains(i + 1) { throw TurnArrangementError.mismatch }
        }
        var rest = "", end = 0
        for r in (memberRanges + skillRanges).sorted(by: { $0.location < $1.location }) {
            guard r.location >= end else { throw TurnArrangementError.mismatch } // ambiguous overlapping aliases
            rest += text.substring(with: NSRange(location: end, length: r.location - end)) + " "
            end = NSMaxRange(r)
        }
        return Self(rest + text.substring(from: end))
    }

    func bindsSkill(after member: NSRange, before skill: NSRange) -> Bool {
        let start = NSMaxRange(member)
        let link = text.substring(with: NSRange(location: start, length: skill.location - start))
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/“‘\""))).lowercased()
        return ["", "使用", "用", "use", "uses", "using"].contains(link)
    }
}

enum ArrangementSuggestion {
    case agent(UUID), skill(String), workflow(TeamWorkflow)
}

struct ChatArrangementSuggestions: View {
    let model: ChatViewModel
    let shortcut: ArrangementShortcut
    let sourceText: String
    let owner: UUID?
    @State private var catalog = ArrangementCatalog()
    @State private var error: String?

    private var matchedAgents: [Agent] {
        Array(catalog.agents.filter { ArrangementCatalog.matches(shortcut.query, name: $0.name, alias: $0.displayName) }.prefix(6))
    }

    private var matchedSkills: [Skill] {
        Array(catalog.skills.filter { ArrangementCatalog.matches(shortcut.query, name: $0.name, alias: $0.alias) }.prefix(5))
    }

    private var matchedModes: [TeamWorkflow] {
        TeamWorkflow.allCases.filter { ArrangementCatalog.matches(shortcut.query, name: $0.rawValue, alias: $0.displayName) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L.string(shortcut.agents ? "nav.agents" : "chat.arrange.skillsModes"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L.string("chat.arrange.configure")) { choose(nil) }
                    .buttonStyle(.link)
                    .font(.caption2)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)

            if shortcut.agents {
                if matchedAgents.isEmpty && error == nil {
                    HStack(spacing: 8) {
                        Text(L.string("team.create.no_agents"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button(L.string("settings.capabilities.manageAgents")) {
                            ProductRoute.open(space: model.space, page: "agents")
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                } else {
                    ForEach(matchedAgents) { agent in
                        Button { choose(.agent(agent.id)) } label: {
                            HStack(spacing: 8) {
                                Text(agent.icon.isEmpty ? "🤖" : agent.icon)
                                    .frame(width: 18)
                                Text(ArrangementCatalog.agentDisplayLabel(agent, among: catalog.agents))
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.05)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                ForEach(matchedSkills, id: \.name) { skill in
                    Button { choose(.skill(skill.name)) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "wand.and.stars")
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 16)
                            Text(ArrangementCatalog.skillLabel(skill))
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.05)))
                    }
                    .buttonStyle(.plain)
                }
                if !matchedModes.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(matchedModes, id: \.self) { mode in
                            Button { choose(.workflow(mode)) } label: {
                                Label(mode.displayName, systemImage: mode.symbol)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.secondary.opacity(0.10)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 4)
            }
        }
        .padding(6)
        .frame(maxWidth: 420, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: owner) {
            catalog = ArrangementCatalog(); error = nil
            do { catalog = try await ArrangementCatalog.load(scope: model.spaceScope, space: model.space) }
            catch is CancellationError { return }
            catch { if !Task.isCancelled { self.error = L.actionableError(error, fallbackKey: "error.actionable.agents_load") } }
        }
    }
    private func choose(_ value: ArrangementSuggestion?) {
        guard model.activeSessionId == owner, model.inputText == sourceText, model.spaceScope.isCurrent,
              model.spaceScope.space == model.space, !model.isComposingGoal, model.activeSkillGenerationOffer == nil,
              let remainingText = shortcut.removingFromEnd(of: sourceText) else { return }
        // A single unambiguous click is already confirmation. Combinations need stage/owner review.
        if model.composerArrangement?.pinned != false { // no one-shot selection to combine with
            let choice: ComposerArrangement?
            switch value {
            case .agent(let id): choice = catalog.agents.first { $0.id == id }.map { ComposerArrangement(spec: .agent(.init(agentID: id)), names: [id: String($0.displayName.prefix(120))], pinned: false) }
            case .skill(let slug): choice = ComposerArrangement(spec: .skill(slug), names: [:], pinned: false)
            default: choice = nil
            }
            if let choice {
                model.inputText = remainingText
                model.setArrangement(choice, for: owner)
                model.saveDraftForActive()
                return
            }
        }
        model.arrangementEditor = ArrangementPresentation(owner: owner, shortcutText: sourceText, suggestion: value)
    }
}
