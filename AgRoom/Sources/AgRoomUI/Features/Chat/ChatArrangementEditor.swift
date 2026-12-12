import SwiftUI
import AgRoomCore

struct ArrangementPresentation: Identifiable {
    let id = UUID()
    let owner: UUID?
    let shortcutText: String?
    struct Review {
        let text: String
        let attachments: [URL]
        let mode: ChatViewModel.SendMode
    }
    var review: Review? = nil
    var suggestion: ArrangementSuggestion? = nil

    var shortcut: ArrangementShortcut? { shortcutText.flatMap { ArrangementShortcut.trailing(in: $0) } }

    func matches(text: String, attachments: [URL]) -> Bool {
        if let review { return review.text == text && review.attachments == attachments }
        return shortcutText == nil || shortcutText == text
    }

    func bodyText(from text: String) -> String { shortcut?.removingFromEnd(of: text) ?? text }
}

/// The catalog belongs to this sheet, not Hub or the global composer. Filtering performs no I/O.
struct ChatArrangementEditor: View {
    let model: ChatViewModel
    let presentation: ArrangementPresentation
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DispatcherSettings.teamTasksEnabledKey) private var teamEnabled = false
    @AppStorage(DispatcherSettings.teamWritesEnabledKey) private var teamWritesEnabled = true
    @State private var draft: ArrangementDraft
    @State private var query: String
    @State private var agents: [Agent] = []
    @State private var skills: [Skill] = []
    @State private var agentCategoryTree = LogicalCategoryTree()
    @State private var skillCategoryTree = SkillCategoryTree()
    @State private var teamStatistics: [TeamExecutionStatistic] = []
    @State private var importingStarterTeam = false
    @State private var loaded = false
    @State private var error: String?
    @State private var rejectedSelection: TurnExecutionSpec?

    init(model: ChatViewModel, presentation: ArrangementPresentation) {
        self.model = model; self.presentation = presentation
        // A reviewed message starts from its own text, never a previous (possibly pinned) actor.
        let existing = model.composerArrangement
        let freshOverride = existing?.pinned == true && (presentation.shortcutText != nil || presentation.suggestion != nil)
        _draft = State(initialValue: ArrangementDraft(presentation.review == nil && !freshOverride ? existing : nil))
        _query = State(initialValue: presentation.suggestion == nil ? (presentation.shortcut?.query ?? "") : "")
    }

    private var isMultiAgent: Bool { draft.workflow != nil }

    private var modeBinding: Binding<Bool> {
        Binding(
            get: { draft.workflow != nil },
            set: { multi in
                if multi {
                    draft.mainSkill = nil
                    draft.setWorkflow(draft.workflow ?? .parallel)
                } else {
                    draft.setWorkflow(nil)
                    if draft.stages.count > 1 {
                        draft.stages = Array(draft.stages.prefix(1))
                    }
                }
            }
        )
    }

    private var isCurrent: Bool {
        presentation.owner == model.activeSessionId && model.spaceScope.isCurrent && model.spaceScope.space == model.space &&
            !model.isComposingGoal && model.activeSkillGenerationOffer == nil &&
            presentation.matches(text: model.inputText, attachments: model.pendingAttachments)
    }

    private var validatedSpecIgnoringTeamSwitch: TurnExecutionSpec? {
        guard let spec = draft.spec, spec != rejectedSelection, spec.isValid,
              draft.mainSkill.map({ slug in skills.contains { $0.name == slug } }) ?? true,
              draft.stages.allSatisfy({ stage in
                  guard let agent = agents.first(where: { $0.id == stage.agentID }) else { return false }
                  return stage.skill.map { slug in agent.permitsSkill(named: slug) && skills.contains { $0.name == slug } } ?? true
              }) else { return nil }
        return spec
    }

    private var selectedSpec: TurnExecutionSpec? {
        guard draft.workflow == nil || teamEnabled else { return nil }
        return validatedSpecIgnoringTeamSwitch
    }

    private var canEnableTeamAndApply: Bool {
        isMultiAgent && !teamEnabled && validatedSpecIgnoringTeamSwitch != nil
    }

    private func matches(_ name: String, _ alias: String, categoryPath: String? = nil) -> Bool {
        if ArrangementCatalog.matches(query, name: name, alias: alias) { return true }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, let categoryPath, categoryPath.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        return false
    }

    private func agentCategoryPath(_ agent: Agent) -> String? {
        guard let catID = agentCategoryTree.categoryID(for: agent.id) else { return nil }
        let path = agentCategoryTree.breadcrumb(of: catID)
        return path.isEmpty ? nil : path
    }

    private func skillCategoryPath(_ skill: Skill) -> String? {
        guard let catID = skillCategoryTree.categoryID(for: skill.name) else { return nil }
        let path = skillCategoryTree.breadcrumb(of: catID)
        return path.isEmpty ? nil : path
    }

    private var filteredAgents: [Agent] {
        Array(agents.filter { matches($0.name, $0.displayName, categoryPath: agentCategoryPath($0)) }.prefix(60))
    }

    private var filteredSkills: [Skill] {
        Array(skills.filter { matches($0.name, $0.alias, categoryPath: skillCategoryPath($0)) }.prefix(60))
    }

    private var groupedFilteredAgents: [(id: String, title: String?, agents: [Agent])] {
        let items = filteredAgents
        guard !agentCategoryTree.categories.isEmpty else {
            return items.isEmpty ? [] : [("all", nil, items)]
        }
        var byCat: [UUID: [Agent]] = [:]
        var uncategorized: [Agent] = []
        for agent in items {
            if let catID = agentCategoryTree.categoryID(for: agent.id) {
                byCat[catID, default: []].append(agent)
            } else {
                uncategorized.append(agent)
            }
        }
        var result: [(String, String?, [Agent])] = []
        for entry in agentCategoryTree.orderedEntries() {
            if let bucket = byCat[entry.category.id], !bucket.isEmpty {
                result.append((entry.category.id.uuidString, agentCategoryTree.breadcrumb(of: entry.category.id), bucket))
            }
        }
        if !uncategorized.isEmpty {
            result.append(("uncategorized", L.string("skills.category.uncategorized"), uncategorized))
        }
        return result
    }

    private var groupedFilteredSkills: [(id: String, title: String?, skills: [Skill])] {
        let items = filteredSkills
        guard !skillCategoryTree.categories.isEmpty else {
            return items.isEmpty ? [] : [("all", nil, items)]
        }
        var byCat: [UUID: [Skill]] = [:]
        var uncategorized: [Skill] = []
        for skill in items {
            if let catID = skillCategoryTree.categoryID(for: skill.name) {
                byCat[catID, default: []].append(skill)
            } else {
                uncategorized.append(skill)
            }
        }
        var result: [(String, String?, [Skill])] = []
        for entry in skillCategoryTree.orderedEntries() {
            if let bucket = byCat[entry.category.id], !bucket.isEmpty {
                result.append((entry.category.id.uuidString, skillCategoryTree.breadcrumb(of: entry.category.id), bucket))
            }
        }
        if !uncategorized.isEmpty {
            result.append(("uncategorized", L.string("skills.category.uncategorized"), uncategorized))
        }
        return result
    }

    private var duplicateAgentDisplayNames: Set<String> {
        var seen: Set<String> = []
        var duplicates: Set<String> = []
        for agent in agents {
            if !seen.insert(agent.displayName).inserted {
                duplicates.insert(agent.displayName)
            }
        }
        return duplicates
    }

    private func displayName(for agent: Agent) -> String {
        if duplicateAgentDisplayNames.contains(agent.displayName) {
            return ArrangementCatalog.agentLabel(agent)
        }
        return agent.displayName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerRow
            modeSwitcher
            if let workflow = draft.workflow {
                workflowSelector(workflow)
            }
            if isMultiAgent && !teamEnabled {
                teamDisabledBanner
            }
            if isMultiAgent {
                teamAdvancedOptionsSection
            }
            if !draft.stages.isEmpty || draft.mainSkill != nil || draft.workflow == .review {
                selectedPlanSection
            }
            searchField
            catalogList
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            footerSection
        }
        .padding(20)
        .resizableSheet(minWidth: 500, idealWidth: 580, minHeight: 440, idealHeight: 540)
        .task { await load() }
        .onChange(of: draft.spec) { _, spec in
            if spec != rejectedSelection { rejectedSelection = nil; error = nil }
        }
        .onChange(of: model.activeSessionId) { _, _ in dismiss() }
    }

    // MARK: - Header & Mode

    private var headerRow: some View {
        HStack(alignment: .center) {
            Text(L.string("chat.arrange.next"))
                .font(.title3.weight(.semibold))
            Spacer()
            if loaded, !model.inputText.isEmpty, presentation.shortcutText == nil {
                Button {
                    previewFromText()
                } label: {
                    Label(L.string("chat.arrange.recognize"), systemImage: "sparkles")
                        .font(.caption)
                }
                .controlSize(.small)
            }
        }
    }

    private var modeSwitcher: some View {
        Picker("", selection: modeBinding) {
            Text(L.string("chat.arrange.single")).tag(false)
            Text(L.string("nav.team")).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func workflowSelector(_ selected: TeamWorkflow) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(TeamWorkflow.allCases, id: \.self) { mode in
                    let active = selected == mode
                    Button {
                        draft.setWorkflow(mode)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mode.symbol)
                                .meetIcon(.inline)
                            Text(mode.displayName)
                                .font(.caption.weight(active ? .semibold : .regular))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(active ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                        .foregroundStyle(active ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(selected.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var teamDisabledBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Toggle(L.string("settings.dispatcher.team"), isOn: $teamEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
    }

    private var teamAdvancedOptionsSection: some View {
        DisclosureGroup(L.string("team.arrange.advanced")) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L.string("settings.dispatcher.teamWrites"), isOn: $teamWritesEnabled)
                    .font(.caption)
                if !teamStatistics.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L.string("team.stats.title"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(teamStatistics) { item in
                            Text(L.format("team.stats.row", item.workflow.displayName, item.completed, item.attempts,
                                item.medianTokens, Int(item.medianSeconds.rounded())))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }

    // MARK: - Selected Plan / Stages

    @ViewBuilder
    private var selectedPlanSection: some View {
        if let workflow = draft.workflow {
            let showConnector = workflow == .pipeline || workflow == .review
            let targetSlots = workflow == .review ? max(3, draft.stages.count) : draft.stages.count
            ScrollView {
                VStack(alignment: .leading, spacing: showConnector ? 4 : 6) {
                    ForEach(0..<targetSlots, id: \.self) { index in
                        if index > 0 && showConnector {
                            Image(systemName: "arrow.down")
                                .meetIcon(.micro, weight: .regular)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        if index < draft.stages.count {
                            stageRow(index, draft.stages[index])
                        } else {
                            emptyReviewSlot(index: index, workflow: workflow)
                        }
                    }
                }
                .padding(2)
            }
            .frame(maxHeight: 165)
        } else if let stage = draft.stages.first {
            let agent = agents.first { $0.id == stage.agentID }
            let allowedSkills = skills.filter { agent?.permitsSkill(named: $0.name) == true }
            HStack(spacing: 8) {
                Text(agent?.icon ?? "🤖")
                Text(agent.map(displayName) ?? String(stage.agentID.uuidString.prefix(8)))
                    .font(.callout.weight(.medium))
                Spacer()
                if !allowedSkills.isEmpty {
                    skillMenu(stage.skill, allowed: allowedSkills) { slug in
                        guard !draft.stages.isEmpty, draft.stages[0].agentID == stage.agentID else { return }
                        draft.stages[0].skill = slug
                    }
                    .controlSize(.small)
                }
                removeButton { draft.stages = [] }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor.opacity(0.3), lineWidth: 1)
            )
        } else if let slug = draft.mainSkill {
            let skill = skills.first { $0.name == slug }
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .foregroundStyle(Color.accentColor)
                Text("\(L.dispatcherName()) · \(skill?.displayName ?? slug)")
                    .font(.callout.weight(.medium))
                if let skill, !skill.alias.isEmpty {
                    Text("/\(skill.name)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                removeButton { draft.mainSkill = nil }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor.opacity(0.3), lineWidth: 1)
            )
        }
    }

    private func emptyReviewSlot(index: Int, workflow: TeamWorkflow) -> some View {
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background(Color.secondary.opacity(0.12), in: Circle())
            if let fixed = workflow.fixedRole(at: index) {
                Text(fixed.displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("@ " + L.string("nav.agents"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
    }

    private func stageRow(_ index: Int, _ stage: TurnExecutionSpec.Stage) -> some View {
        let agent = agents.first { $0.id == stage.agentID }
        let allowedSkills = skills.filter { agent?.permitsSkill(named: $0.name) == true }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(index + 1)")
                    .font(.caption2.bold().monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Color.accentColor, in: Circle())
                Text(agent?.icon ?? "🤖")
                    .font(.callout)
                Text(agent.map(displayName) ?? String(stage.agentID.uuidString.prefix(8)))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let workflow = draft.workflow, let fixed = workflow.fixedRole(at: index) {
                    Text(fixed.displayName)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
                Button { draft.moveStageUp(index) } label: {
                    Image(systemName: "arrow.up")
                        .meetIcon(.inline)
                }
                .buttonStyle(.borderless)
                .disabled(index == 0 || draft.stages.contains { !$0.predecessors.isEmpty })
                .accessibilityLabel(L.string("chat.arrange.moveUp"))
                removeButton { draft.removeStage(index) }
            }
            HStack(spacing: 8) {
                if let workflow = draft.workflow, workflow.fixedRole(at: index) == nil {
                    rolePicker(index, stage)
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: 130)
                }
                if !allowedSkills.isEmpty {
                    skillMenu(stage.skill, allowed: allowedSkills) { slug in
                        guard draft.stages.indices.contains(index), draft.stages[index].agentID == stage.agentID else { return }
                        draft.stages[index].skill = slug
                    }
                    .controlSize(.small)
                }
                if draft.workflow == .custom, index > 0 {
                    Menu(stage.predecessors.isEmpty
                         ? L.string("chat.arrange.dependencies")
                         : L.format("team.workflow.depends", stage.predecessors.sorted().map { "\($0 + 1)" }.joined(separator: ", "))) {
                        ForEach(0..<index, id: \.self) { upstream in
                            Toggle("\(upstream + 1)", isOn: Binding(get: { stage.predecessors.contains(upstream) }, set: { on in
                                guard draft.stages.indices.contains(index) else { return }
                                draft.stages[index].predecessors.removeAll { $0 == upstream }
                                if on { draft.stages[index].predecessors.append(upstream) }
                            }))
                        }
                    }
                    .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    // MARK: - Search & Live Catalog

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .meetIcon(.control)
            TextField(L.string("search.placeholder"), text: $query)
                .textFieldStyle(.plain)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    private var catalogList: some View {
        Group {
            if !loaded {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        agentsCatalogSection
                        if !isMultiAgent && !filteredSkills.isEmpty {
                            skillsCatalogSection
                        }
                    }
                    .padding(2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var agentsCatalogSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("@ " + L.string("nav.agents"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if agents.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L.string("team.create.no_agents"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button {
                            importStarterTeam(enableAndPopulate: isMultiAgent)
                        } label: {
                            if importingStarterTeam {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label(
                                    L.string(isMultiAgent && !teamEnabled ? "agents.starter.import_and_enable" : "agents.starter.import"),
                                    systemImage: "sparkles"
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(importingStarterTeam)
                        Button(L.string("settings.capabilities.manageAgents")) {
                            dismiss()
                            ProductRoute.open(space: model.space, page: "agents")
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                .padding(.vertical, 4)
            } else if filteredAgents.isEmpty {
                Text("—")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(groupedFilteredAgents, id: \.id) { group in
                        if let title = group.title {
                            Label(title, systemImage: group.id == "uncategorized" ? "tray" : "folder")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        }
                        ForEach(group.agents) { agent in
                            agentCatalogRow(agent)
                        }
                    }
                }
            }
        }
    }

    private func agentCatalogRow(_ agent: Agent) -> some View {
        let count = draft.stages.filter { $0.agentID == agent.id }.count
        let isSelectedSingle = !isMultiAgent && count > 0
        let disabled = isMultiAgent && !draft.canAddStage
        return Button {
            if isMultiAgent {
                draft.add(agent.id)
            } else if isSelectedSingle {
                draft.stages = []
            } else {
                draft.mainSkill = nil
                draft.stages = [.init(agentID: agent.id)]
            }
        } label: {
            HStack(spacing: 8) {
                Text(agent.icon)
                    .font(.body)
                VStack(alignment: .leading, spacing: 1) {
                    Text(displayName(for: agent))
                        .font(.callout.weight(isSelectedSingle ? .semibold : .regular))
                        .lineLimit(1)
                    if !agent.description.isEmpty {
                        Text(agent.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isMultiAgent {
                    if count > 0 {
                        Text("×\(count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    Image(systemName: "plus.circle")
                        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.accentColor)
                } else if isSelectedSingle {
                    Image(systemName: "checkmark")
                        .meetIcon(.inline, weight: .semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelectedSingle ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var skillsCatalogSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("/ " + L.string("nav.skills"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(groupedFilteredSkills, id: \.id) { group in
                    if let title = group.title {
                        Label(title, systemImage: group.id == "uncategorized" ? "tray" : "folder")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                    ForEach(group.skills, id: \.name) { skill in
                        skillCatalogRow(skill)
                    }
                }
            }
        }
    }

    private func skillCatalogRow(_ skill: Skill) -> some View {
        let selectedAgent = draft.stages.count == 1 ? agents.first(where: { $0.id == draft.stages[0].agentID }) : nil
        let isAttachedToAgent = selectedAgent != nil && draft.stages.first?.skill == skill.name
        let isMainSkill = draft.mainSkill == skill.name
        let isSelected = isAttachedToAgent || isMainSkill
        return Button {
            if let agent = selectedAgent, agent.permitsSkill(named: skill.name) {
                draft.stages[0].skill = isAttachedToAgent ? nil : skill.name
            } else {
                draft.stages = []
                draft.mainSkill = isMainSkill ? nil : skill.name
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .meetIcon(.inline)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(skill.displayName)
                            .font(.callout.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                        if !skill.alias.isEmpty {
                            Text("/\(skill.name)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    if !skill.description.isEmpty {
                        Text(skill.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .meetIcon(.inline, weight: .semibold)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(L.string("chat.arrange.pin"), isOn: $draft.pinned)
                .font(.callout)
            HStack {
                if let review = presentation.review {
                    Button(L.string("chat.arrange.autoSend")) {
                        guard isCurrent else { return }
                        dismiss()
                        model.send(requireCompleteSources: false, mode: review.mode, useComposerArrangement: false)
                    }
                    .disabled(!isCurrent)
                } else if model.composerArrangement != nil {
                    Button(L.string("common.delete"), role: .destructive) {
                        model.setArrangement(nil, for: presentation.owner)
                        model.saveDraftForActive()
                        dismiss()
                    }
                    .disabled(!isCurrent)
                }
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L.string(
                    canEnableTeamAndApply ? "chat.arrange.enable_and_apply"
                        : (presentation.review == nil ? "common.done" : "chat.send")
                )) {
                    if canEnableTeamAndApply { teamEnabled = true }
                    apply()
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!loaded || !isCurrent || (selectedSpec == nil && !canEnableTeamAndApply))
            }
        }
    }

    // MARK: - Helpers

    private func rolePicker(_ index: Int, _ stage: TurnExecutionSpec.Stage) -> some View {
        Picker(L.string("chat.arrange.role"), selection: Binding(get: { stage.role }, set: { role in
            guard draft.stages.indices.contains(index), draft.stages[index].agentID == stage.agentID else { return }
            draft.stages[index].role = role
        })) {
            Text(L.string("team.workflow.auto")).tag(Optional<TeamRole>.none)
            ForEach(TeamRole.selectable, id: \.self) { Text($0.displayName).tag(Optional($0)) }
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L.string("common.delete"))
    }

    private func skillMenu(_ selected: String?, allowed: [Skill], select: @escaping (String?) -> Void) -> some View {
        Menu(selected.map { "/" + $0 } ?? ("/ " + L.string("nav.skills"))) {
            Button(L.string("agents.skills.scope.none")) { select(nil) }
            ForEach(allowed.prefix(60), id: \.name) { skill in
                Button(ArrangementCatalog.skillLabel(skill)) { select(skill.name) }
            }
        }
    }

    private func load() async {
        guard isCurrent else { return }
        do {
            let catalog = try await ArrangementCatalog.load(scope: model.spaceScope, space: model.space)
            let prefs = model.spaceScope.makeProductPreferencesService()
            let loadedAgentTree = (try? await prefs?.categoryTree(for: .agents)) ?? LogicalCategoryTree()
            let loadedSkillTree = (try? await prefs?.skillCategoryTree()) ?? SkillCategoryTree()
            let stats = (try? await model.spaceScope.makeTeamTaskStore()?.executionStatistics()) ?? []
            guard isCurrent, !Task.isCancelled else { return }
            agents = catalog.agents; skills = catalog.skills
            agentCategoryTree = loadedAgentTree; skillCategoryTree = loadedSkillTree
            teamStatistics = stats
            loaded = true
            switch presentation.suggestion {
            case .workflow(let mode): draft.setWorkflow(mode)
            case .agent(let id):
                if let skill = draft.mainSkill, agents.first(where: { $0.id == id })?.permitsSkill(named: skill) == true {
                    draft.mainSkill = nil; draft.stages = [.init(agentID: id, skill: skill)]
                } else if draft.canAddStage { draft.add(id) }
                else { requireCorrection("chat.arrange.clarify") }
            case .skill(let slug):
                guard skills.contains(where: { $0.name == slug }) else { requireCorrection("chat.arrange.error.unavailable"); return }
                if draft.stages.count == 1 {
                    guard agents.first(where: { $0.id == draft.stages[0].agentID })?.permitsSkill(named: slug) == true else {
                        requireCorrection("chat.arrange.error.unavailable"); return
                    }
                    draft.stages[0].skill = slug
                }
                else if draft.stages.isEmpty, draft.workflow == nil { draft.mainSkill = slug }
                else { requireCorrection("chat.arrange.clarify") }
            case nil: if presentation.review != nil { previewFromText() }
            }
        } catch {
            guard isCurrent, !Task.isCancelled else { return }
            loaded = true; self.error = L.actionableError(error, fallbackKey: "error.actionable.agents_load")
        }
    }

    private func apply() {
        guard isCurrent, let spec = selectedSpec else { return }
        let ids = Set(draft.stages.map(\.agentID))
        let names = Dictionary(agents.filter { ids.contains($0.id) }.map { ($0.id, String($0.displayName.prefix(120))) }, uniquingKeysWith: { first, _ in first })
        if presentation.shortcut != nil { model.inputText = presentation.bodyText(from: model.inputText) }
        model.setArrangement(ComposerArrangement(spec: spec, names: names, pinned: draft.pinned), for: presentation.owner)
        model.saveDraftForActive()
        dismiss()
        if let review = presentation.review { model.send(requireCompleteSources: false, mode: review.mode) }
    }

    private func requireCorrection(_ key: String) {
        rejectedSelection = draft.spec
        error = L.string(key)
    }

    private func previewFromText() {
        do {
            draft = try ArrangementDraft.preview(model.inputText, agents: agents, skills: skills, pinned: draft.pinned)
            rejectedSelection = nil; error = nil
        } catch TurnArrangementError.unavailable { requireCorrection("chat.arrange.error.unavailable") }
        catch { requireCorrection("chat.arrange.clarify") }
    }

    private func importStarterTeam(enableAndPopulate: Bool = false) {
        guard !importingStarterTeam, isCurrent else { return }
        let originSpace = model.space
        importingStarterTeam = true
        error = nil
        Task {
            defer { importingStarterTeam = false }
            do {
                guard model.spaceScope.isCurrent, model.spaceScope.space == originSpace,
                      let service = model.spaceScope.makeAgentService() else { return }
                let existing = try await service.getAll()
                let existingNames = Set(existing.map(\.name))
                var createdIDs: [UUID] = []
                for template in AgentStarterTemplate.starterTeam {
                    let localizedName = L.string(template.nameKey)
                    if let found = existing.first(where: { $0.name == localizedName }) {
                        createdIDs.append(found.id)
                        continue
                    }
                    guard !existingNames.contains(localizedName) else { continue }
                    let agent = template.makeAgent(
                        localizedName: localizedName,
                        localizedDescription: L.string(template.descriptionKey)
                    )
                    try await service.save(agent)
                    createdIDs.append(agent.id)
                }
                guard !Task.isCancelled, isCurrent, model.spaceScope.space == originSpace else { return }
                let reloaded = try await ArrangementCatalog.load(scope: model.spaceScope, space: originSpace)
                guard !Task.isCancelled, isCurrent, model.spaceScope.space == originSpace else { return }
                agents = reloaded.agents
                skills = reloaded.skills
                if enableAndPopulate {
                    teamEnabled = true
                    if draft.workflow == nil { draft.setWorkflow(.parallel) }
                    if draft.stages.isEmpty {
                        for id in createdIDs where draft.canAddStage && reloaded.agents.contains(where: { $0.id == id }) {
                            draft.add(id)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, isCurrent else { return }
                self.error = L.actionableError(error, fallbackKey: "error.actionable.agents_change")
            }
        }
    }
}
