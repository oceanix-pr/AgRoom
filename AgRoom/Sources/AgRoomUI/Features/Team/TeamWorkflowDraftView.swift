import SwiftUI
import AgRoomCore

extension TeamRole {
    @MainActor var displayName: String {
        Self.selectable.contains(self) ? L.string("chat.arrange.role." + rawValue) : rawValue
    }
}

extension TeamWorkflow {
    var symbol: String {
        switch self {
        case .parallel: "arrow.triangle.branch"
        case .pipeline: "arrow.right"
        case .review: "checkmark.bubble"
        case .discussion: "bubble.left.and.bubble.right"
        case .custom: "point.3.connected.trianglepath.dotted"
        }
    }

    @MainActor var displayName: String { L.string("team.workflow.\(rawValue)") }
    @MainActor var explanation: String { L.string("team.workflow.\(rawValue).desc") }
}

/// Prepares an editable chat draft. Sending it uses the normal conversation's
/// workspace, budget and approval policy; opening this sheet starts no execution.
struct TeamWorkflowDraftView: View {
    let spaceScope: SpaceScope
    let space: AppSpace
    @Environment(\.dismiss) private var dismiss
    @AppStorage(DispatcherSettings.teamTasksEnabledKey) private var teamEnabled = false
    @State private var workflow: TeamWorkflow?
    @State private var revisionRounds = 0
    @State private var statistics: [TeamExecutionStatistic] = []
    @State private var statisticsUnavailable = false
    @AppStorage(DispatcherSettings.teamWritesEnabledKey) private var teamWrites = true
    @State private var goal = ""
    @State private var acceptance = ""
    @State private var workspaceID: UUID?
    @State private var workspaces: [ChatWorkspace] = []
    @State private var enabledAgentCount: Int?
    @State private var error: String?

    private var canPrepare: Bool {
        teamEnabled && (enabledAgentCount ?? 0) > 0 && workspaceID != nil
            && !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && goal.count <= 6_000 && acceptance.count <= 4_000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L.string("team.create")).font(.title2.weight(.semibold))
            if !teamEnabled {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(L.string("team.disabled.desc"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button(L.string("team.disabled.enable")) { teamEnabled = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Picker(L.string("team.workflow"), selection: $workflow) {
                        Text(L.string("team.workflow.auto")).tag(Optional<TeamWorkflow>.none)
                        ForEach(TeamWorkflow.allCases, id: \.self) { mode in
                            Label(mode.displayName, systemImage: mode.symbol).tag(Optional(mode))
                        }
                    }
                    Text(workflow?.explanation ?? L.string("team.workflow.auto.desc")).font(.callout).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(L.string("settings.dispatcher.teamWrites"), isOn: $teamWrites)
                        Stepper(L.format("team.auto.max_rounds", revisionRounds), value: $revisionRounds, in: 0...2).disabled(teamWrites)
                        if teamWrites { Text(L.string("team.auto.readonly")).font(.caption).foregroundStyle(.secondary) }
                    }
                    if !statistics.isEmpty {
                        DisclosureGroup(L.string("team.stats.title")) {
                            VStack(alignment: .leading, spacing: 5) {
                                ForEach(statistics) { item in
                                    Text(L.format("team.stats.row", item.workflow.displayName, item.completed, item.attempts,
                                        item.medianTokens, Int(item.medianSeconds.rounded())))
                                }
                                Text(L.string("team.stats.note")).foregroundStyle(.secondary)
                            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if statisticsUnavailable { Text(L.string("team.stats.unavailable")).font(.caption).foregroundStyle(.secondary) }
                    Picker(L.string("team.create.workspace"), selection: $workspaceID) {
                        ForEach(workspaces) { workspace in
                            Text(workspace.name.isEmpty ? L.string("workspace.default.name") : workspace.name)
                                .tag(Optional(workspace.id))
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L.string("team.create.goal")).font(.headline)
                        TextEditor(text: $goal).font(.body).frame(minHeight: 100)
                            .accessibilityLabel(L.string("team.create.goal"))
                        Text(L.format("team.create.limit", goal.count, 6_000)).font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L.string("team.acceptance")).font(.headline)
                        TextEditor(text: $acceptance).font(.body).frame(minHeight: 70)
                            .accessibilityLabel(L.string("team.acceptance"))
                        Text(L.format("team.create.limit", acceptance.count, 4_000)).font(.caption).foregroundStyle(.secondary)
                    }
                    if enabledAgentCount == 0 {
                        Text(L.string("team.create.no_agents")).font(.callout).foregroundStyle(.secondary)
                        Button(L.string("nav.agents")) {
                            dismiss()
                            ProductRoute.open(space: space, page: "agents")
                        }
                    } else if enabledAgentCount == nil {
                        ProgressView().controlSize(.small)
                    }
                    if let error { Text(error).font(.callout).foregroundStyle(.red) }
                    Text(L.string("team.create.handoff")).font(.caption).foregroundStyle(.secondary)
                }
                .padding(2)
            }
            HStack {
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.string("team.create.prepare"), action: prepare)
                    .buttonStyle(.borderedProminent).disabled(!canPrepare)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).resizableSheet(minWidth: 540, idealWidth: 640, minHeight: 500, idealHeight: 660)
        .task {
            workspaces = WorkspaceRegistry.shared.workspaces(for: space)
            workspaceID = workspaces.first(where: \.isDefault)?.id ?? workspaces.first?.id
            do {
                guard let service = spaceScope.makeAgentService() else { throw LLMError.providerUnavailable }
                let agents = try await service.getAll()
                guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space else { return }
                enabledAgentCount = agents.filter(\.isEnabled).count
            } catch {
                guard !Task.isCancelled else { return }
                self.error = L.actionableError(error, fallbackKey: "error.actionable.agents_load")
            }
            do { statistics = try await spaceScope.makeTeamTaskStore()?.executionStatistics() ?? [] }
            catch { statisticsUnavailable = true }
        }
        .onChange(of: teamWrites) { _, enabled in if enabled { revisionRounds = 0 } }
    }

    private func prepare() {
        guard canPrepare, spaceScope.isCurrent && spaceScope.space == space, let workspaceID,
              let original = workspaces.first(where: { $0.id == workspaceID }),
              WorkspaceRegistry.shared.workspaces(for: space).contains(original) else {
            error = L.string("team.create.workspace_changed")
            return
        }
        var draft: String
        if let workflow {
            draft = L.format("team.create.prompt", workflow.displayName, goal.trimmingCharacters(in: .whitespacesAndNewlines))
            draft += "\n\n" + workflow.explanation
        } else { draft = L.string("team.workflow.auto.prompt") + "\n\n" + goal.trimmingCharacters(in: .whitespacesAndNewlines) }
        if revisionRounds > 0, !teamWrites { draft += "\n\n" + L.format("team.auto.request", revisionRounds) }
        let criteria = acceptance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !criteria.isEmpty { draft += "\n\n" + L.string("team.acceptance") + ":\n" + criteria }
        dismiss()
        // Advanced automatic revisions remain an automatic-planning request. A fixed team has no extra rounds.
        ProductRoute.post(.init(space: space, page: "chat", draft: draft, workspaceID: workspaceID,
                                suggestedWorkflow: revisionRounds == 0 ? workflow : nil))
    }
}
