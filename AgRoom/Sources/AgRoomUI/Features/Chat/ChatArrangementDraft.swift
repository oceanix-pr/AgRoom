import Foundation
import AgRoomCore

/// Display names are presentation snapshots; they never participate in execution or authorization.
struct ComposerArrangement: Codable, Equatable {
    var id = UUID()
    let spec: TurnExecutionSpec
    let names: [UUID: String]
    let pinned: Bool

    @MainActor var summary: String { spec.summary { names[$0] } }
}

/// The next send may override the session default without replacing it. A delayed attachment
/// completion is allowed to consume only the exact one-shot selection it submitted.
struct SessionArrangementDraft: Codable, Equatable {
    private(set) var sessionDefault: ComposerArrangement?
    private(set) var next: ComposerArrangement?
    var selection: ComposerArrangement? { next ?? sessionDefault }

    mutating func select(_ choice: ComposerArrangement?) {
        if let choice {
            if choice.pinned { sessionDefault = choice; next = nil }
            else { next = choice }
        } else if next != nil { next = nil }
        else { sessionDefault = nil }
    }

    mutating func consume(_ id: UUID) {
        if next?.id == id { next = nil }
    }

    init() {}

    private enum CodingKeys: String, CodingKey { case sessionDefault, next }
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(sessionDefault, forKey: .sessionDefault)
        try fields.encode(next, forKey: .next) // A null next also distinguishes an empty slot from a legacy choice.
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if fields.contains(.sessionDefault) || fields.contains(.next) {
            sessionDefault = try fields.decodeIfPresent(ComposerArrangement.self, forKey: .sessionDefault)
            next = try fields.decodeIfPresent(ComposerArrangement.self, forKey: .next)
        } else {
            // Older drafts stored the effective choice directly at each session ID.
            select(try ComposerArrangement(from: decoder))
        }
    }
}

extension TurnExecutionSpec {
    @MainActor func summary(name: (UUID) -> String?) -> String {
        func stageLabel(_ stage: Stage) -> String {
            let agent = name(stage.agentID) ?? String(stage.agentID.uuidString.prefix(8))
            return stage.skill.map { "@\(agent) /\($0)" } ?? "@\(agent)"
        }
        switch self {
        case .skill(let slug): return "/" + slug
        case .agent(let stage): return stageLabel(stage)
        case let .team(workflow, stages):
            let labels = stages.enumerated().map { index, stage in
                let role = workflow.fixedRole(at: index) ?? stage.role
                return stageLabel(stage) + (role.map { " (\($0.displayName))" } ?? "")
            }
            return workflow.displayName + " · " + labels.joined(separator: workflow == .pipeline || workflow == .review ? " → " : " · ")
        }
    }
}

extension ChatViewModel {
    var composerArrangement: ComposerArrangement? { activeSessionId.flatMap { arrangements[$0]?.selection } }

    func setArrangement(_ choice: ComposerArrangement?, for owner: UUID?) {
        guard spaceScope.isCurrent, spaceScope.space == space, owner == activeSessionId else { return }
        if owner == nil, choice != nil {
            let text = inputText
            newSession(); claimUnassignedMemoryChoice(); inputText = text; saveDraftForActive()
        }
        guard let id = activeSessionId else { return }
        var draft = arrangements[id] ?? SessionArrangementDraft()
        draft.select(choice)
        storeArrangementDraft(draft, for: id)
    }

    /// Attachment preparation can finish after the user edited the next draft or switched chats.
    func consumeArrangement(_ choice: ComposerArrangement?, for owner: UUID?) {
        guard let choice, !choice.pinned, let owner, var draft = arrangements[owner], draft.next?.id == choice.id else { return }
        draft.consume(choice.id)
        storeArrangementDraft(draft, for: owner)
    }

    private func storeArrangementDraft(_ draft: SessionArrangementDraft, for id: UUID) {
        let value = draft.selection == nil ? nil : draft
        guard arrangements[id] != value else { return }
        arrangements[id] = value
        persistArrangements()
    }

    func persistArrangements() {
        guard let draftDefaults else { return }
        let key = draftsKey + ".arrangements"
        if arrangements.isEmpty { draftDefaults.removeObject(forKey: key); return }
        do { draftDefaults.set(try JSONEncoder().encode(arrangements), forKey: key) }
        catch { errorMessage = L.string("error.database") }
    }

    func restoreArrangements(sessionIDs: Set<UUID>) {
        guard let data = draftDefaults?.data(forKey: draftsKey + ".arrangements") else { return }
        do { arrangements = try JSONDecoder().decode([UUID: SessionArrangementDraft].self, from: data).filter { sessionIDs.contains($0.key) } }
        catch { errorMessage = L.string("chat.arrange.error.mismatch") }
    }
}

/// Only a complete trailing token can be selected. The application-action slash menu still
/// uses its own whole-input grammar. Typing text, including a path or an email, never invokes a tool.
struct ArrangementShortcut: Equatable {
    let agents: Bool
    let query: String
    private static let maxBytes = 160

    /// Inspect at most one bounded UTF-8 suffix even when the composer contains a large paste.
    static func trailing(in input: String) -> Self? {
        let bytes = input.utf8
        let tail = bytes.suffix(maxBytes + 4) // include a full Unicode whitespace delimiter
        let window = String(decoding: tail, as: UTF8.self)
        if let space = window.lastIndex(where: \.isWhitespace) {
            return Self(String(window[window.index(after: space)...]))
        }
        return tail.startIndex == bytes.startIndex ? Self(window) : nil
    }

    func removingFromEnd(of input: String) -> String? {
        guard Self.trailing(in: input) == self else { return nil }
        return String(input.dropLast(query.count + 1))
    }

    init?(_ text: String) {
        guard text.first == "@" || text.first == "/", text.utf8.prefix(Self.maxBytes + 1).count <= Self.maxBytes else { return nil }
        let token = text.dropFirst()
        guard !token.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }) else { return nil }
        agents = text.first == "@"; query = String(token)
    }
}

/// Mutable only while the picker is open. Incomplete plans never replace the confirmed selection.
struct ArrangementDraft {
    var workflow: TeamWorkflow?
    var stages: [TurnExecutionSpec.Stage] = []
    var mainSkill: String?
    var pinned = false

    init(_ choice: ComposerArrangement? = nil) {
        guard let choice else { return }
        pinned = choice.pinned
        switch choice.spec {
        case .skill(let slug): mainSkill = slug
        case .agent(let stage): stages = [stage]
        case let .team(mode, members): workflow = mode; stages = members
        }
    }
    var spec: TurnExecutionSpec? {
        if let workflow { return mainSkill == nil ? .team(workflow, stages) : nil }
        if let first = stages.first, stages.count == 1 { return .agent(first) }
        return stages.isEmpty ? mainSkill.map(TurnExecutionSpec.skill) : nil
    }
    mutating func removeStage(_ index: Int) {
        guard stages.indices.contains(index) else { return }
        stages.remove(at: index)
        for i in stages.indices {
            stages[i].predecessors = stages[i].predecessors.filter { $0 != index }.map { $0 > index ? $0 - 1 : $0 }
        }
        normalizeRoles()
    }

    mutating func moveStageUp(_ index: Int) {
        guard index > 0, stages.indices.contains(index), !stages.contains(where: { !$0.predecessors.isEmpty }) else { return }
        stages.swapAt(index, index - 1)
        normalizeRoles()
    }

    private mutating func normalizeRoles() {
        for i in stages.indices where workflow == nil || workflow?.fixedRole(at: i) != nil { stages[i].role = nil }
    }

    mutating func setWorkflow(_ next: TeamWorkflow?) {
        if workflow != next { for i in stages.indices { stages[i].predecessors = [] } }
        workflow = next
        if next == .review, stages.count == 2 { stages.append(stages[0]) }
        normalizeRoles()
    }
    /// Deliberately narrow: ask for confirmation, never turn incidental name mentions into routing authority.
    static func requestsPreview(_ text: String) -> Bool {
        let lead = String(text.prefix(180)).lowercased()
        if lead.hasPrefix("@") { return lead.contains(where: \.isWhitespace) }
        if lead.hasPrefix("/"), let token = lead.split(whereSeparator: \.isWhitespace).first,
           token.count < lead.count, ArrangementShortcut(String(token)) != nil { return true }
        guard ["让", "請讓", "请让", "先让", "先讓", "讓", "请用", "使用", "use ", "have ", "ask "].contains(where: lead.hasPrefix) else { return false }
        return ["并行", "並行", "串行", "接力", "再让", "再讓", "评审", "評審", "讨论", "討論", "辩论", "辯論", "助手", "智体", "智體", "技能", "parallel", "pipeline", "review", "discussion", "discuss", "debate", "agent", "skill"].contains(where: lead.contains)
    }

    @MainActor static func preview(_ input: String, agents: [Agent], skills: [Skill], pinned: Bool) throws -> Self {
        guard input.utf8.prefix(16_001).count <= 16_000 else { throw TurnArrangementError.mismatch }
        let index = ArrangementTextIndex(input)
        let enabled = agents.filter(\.isEnabled)
        let members = try index.mentions(enabled.map { ($0.id, [$0.name, $0.nickname]) }, excluding: 47) // /skill
        let slugs = try index.mentions(skills.filter(\.isEnabled).map { ($0.name, [$0.name, $0.alias]) }, excluding: 64) // @agent
        let wording = try index.wording(memberRanges: members.map(\.range), skillRanges: slugs.map(\.range))
        let modeHints: [(TeamWorkflow, [String])] = [(.parallel, ["并行", "並行", "parallel"]),
            (.pipeline, ["串行", "接力", "再让", "再讓", "pipeline", "then"]), (.review, ["评审", "評審", "review"]),
            (.discussion, ["讨论", "討論", "辩论", "辯論", "商量", "discussion", "discuss", "debate"])]
        let modes = modeHints.filter { mode, hints in ([mode.displayName] + hints).contains { wording.containsWord($0) } }
        guard modes.count <= 1, (members.count > 1) == !modes.isEmpty else { throw TurnArrangementError.mismatch }
        var result = Self(); result.pinned = pinned
        result.stages = members.map { .init(agentID: $0.id) }
        for skill in slugs {
            if members.isEmpty {
                guard result.mainSkill == nil else { throw TurnArrangementError.mismatch }
                result.mainSkill = skill.id
                continue
            }
            let owner: Int
            if members.count == 1 { owner = 0 }
            else {
                // Bind only explicit adjacent pairs: '@A /skill' or 'A 使用 X'. A trailing
                // unowned skill after a list of members must be assigned in the editor.
                guard let i = members.lastIndex(where: { NSMaxRange($0.range) <= skill.range.location }),
                      index.bindsSkill(after: members[i].range, before: skill.range) else { throw TurnArrangementError.mismatch }
                owner = i
            }
            guard result.stages[owner].skill == nil else { throw TurnArrangementError.mismatch }
            guard enabled.first(where: { $0.id == members[owner].id })?.permitsSkill(named: skill.id) == true else { throw TurnArrangementError.unavailable }
            result.stages[owner].skill = skill.id
        }
        if let mode = modes.first?.0 { result.setWorkflow(mode) }
        guard result.spec?.isValid == true else { throw TurnArrangementError.mismatch }
        return result
    }

    var canAddStage: Bool { mainSkill == nil && stages.count < (workflow == .review ? 3 : TurnExecutionSpec.maxStages) }

    mutating func add(_ id: UUID) {
        guard canAddStage else { return }
        stages.append(.init(agentID: id))
        if stages.count == 2 {
            if workflow == nil { workflow = .parallel }
            if workflow == .review { stages.append(stages[0]); normalizeRoles() }
        }
    }
}
