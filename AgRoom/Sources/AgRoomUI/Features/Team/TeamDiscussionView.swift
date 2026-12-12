import SwiftUI
import AgRoomCore

/// 协作主视图：直接展示统一协作任务板（讨论已作为第五种协作模式融入协作流程）。
struct TeamWorkspaceView: View {
    let spaceScope: SpaceScope
    let source: ProductRoute?
    private var validSource: ProductRoute? { source?.space == spaceScope.selectedSpace ? source : nil }

    var body: some View {
        TeamTasksView(spaceScope: spaceScope, source: validSource)
    }
}

struct TeamDiscussionView: View {
    let spaceScope: SpaceScope
    let space: AppSpace
    let requestedID: UUID?
    let seed: DiscussionComposerSeed?
    @State private var pendingSeed: DiscussionComposerSeed?
    @State private var model: TeamDiscussionModel
    @Environment(\.globalSearchText) private var search
    @State private var showSetup = false
    @State private var creating = true
    @State private var deleteID: UUID?
    @State private var target: UUID?
    @State private var rounds = 1
    @State private var workspaceID: UUID?
    @State private var workspaces: [ChatWorkspace] = []

    init(spaceScope: SpaceScope, space: AppSpace, requestedID: UUID? = nil, seed: DiscussionComposerSeed? = nil) {
        self.seed = seed
        self.spaceScope = spaceScope; self.space = space; self.requestedID = requestedID
        _model = State(initialValue: TeamDiscussionModel(spaceScope: spaceScope, space: space))
    }

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    Text(L.string("team.section.discussions")).font(.headline)
                    Spacer()
                    Button { creating = true; showSetup = true } label: { Image(systemName: "plus") }
                        .help(L.string("team.discussion.new")).accessibilityLabel(L.string("team.discussion.new")).disabled(model.isRunning)
                }.padding(12)
                List(selection: Binding(get: { model.selectedID }, set: { model.select($0) })) {
                    ForEach(model.discussions.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { discussion in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(discussion.title).lineLimit(2)
                            Text(discussion.updatedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }.tag(discussion.id)
                    }
                }.disabled(model.isRunning)
            }.frame(width: 270)
            Divider()
            if let discussion = model.selected {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(discussion.title).font(.title3.weight(.semibold))
                        Spacer()
                        Button(L.string("team.discussion.members")) { creating = false; showSetup = true }.disabled(model.isRunning)
                        Button(L.string("common.delete"), role: .destructive) { deleteID = discussion.id }.disabled(model.isRunning)
                    }
                    Text(L.string("team.discussion.advisory")).font(.caption).foregroundStyle(.secondary)
                    transcript(discussion)
                    if let speaker = model.activeSpeaker {
                        HStack { ProgressView().controlSize(.small); Text(L.format("team.discussion.speaking", speaker)).font(.caption) }
                    }
                    if let error = model.error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
                    HStack {
                        Picker(L.string("team.discussion.target"), selection: $target) {
                            Text(L.string("team.discussion.all")).tag(Optional<UUID>.none)
                            ForEach(model.agents.filter { discussion.memberIDs.contains($0.id) }) { agent in
                                Text(agent.displayName).tag(Optional(agent.id))
                            }
                        }
                        Stepper(L.format("team.discussion.rounds", rounds), value: $rounds, in: 1...TeamDiscussionPolicy.maxRounds)
                            .disabled(target != nil)
                    }.disabled(model.isRunning)
                    TextEditor(text: $model.input).frame(minHeight: 65, maxHeight: 110)
                        .accessibilityLabel(L.string("team.discussion.input")).disabled(model.isRunning)
                    HStack {
                        Text(L.format("team.create.limit", model.input.count, TeamDiscussionPolicy.maxInputCharacters))
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if model.isRunning {
                            Button(L.string(model.isStopping ? "team.discussion.stopping" : "team.discussion.stop")) { model.stop() }
                                .disabled(model.isStopping)
                        } else {
                            Button(L.string("team.discussion.continue")) { model.start(target: target, rounds: rounds, summary: false, includeInput: false) }
                                .disabled(discussion.memberIDs.isEmpty)
                            Button(L.string("team.discussion.summarize")) { model.start(target: target, rounds: 1, summary: true, includeInput: false) }
                                .disabled(discussion.messages.isEmpty || discussion.memberIDs.isEmpty)
                            Button(L.string("team.discussion.send")) { model.start(target: target, rounds: rounds, summary: false, includeInput: true) }
                                .buttonStyle(.borderedProminent)
                                .disabled(model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || model.input.count > TeamDiscussionPolicy.maxInputCharacters || discussion.memberIDs.isEmpty)
                        }
                    }
                    Divider()
                    HStack {
                        Picker(L.string("team.create.workspace"), selection: $workspaceID) {
                            ForEach(workspaces) { workspace in
                                Text(workspace.name.isEmpty ? L.string("workspace.default.name") : workspace.name).tag(Optional(workspace.id))
                            }
                        }
                        Button(L.string("team.discussion.prepare")) { prepare(discussion) }
                            .disabled(model.isRunning || discussion.currentSummary == nil || workspaceID == nil)
                    }
                }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label(L.string("team.discussion.empty"), systemImage: "bubble.left.and.bubble.right")
                } description: { Text(L.string("team.discussion.advisory")) }
                actions: { Button(L.string("team.discussion.new")) { creating = true; showSetup = true } }
            }
        }
        .task(id: seed?.id ?? requestedID) {
            await model.load(requestedID: requestedID)
            guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == space else { return }
            if let seed, !model.isRunning { pendingSeed = seed; creating = true; showSetup = true }
            workspaces = WorkspaceRegistry.shared.workspaces(for: space)
            workspaceID = workspaces.first(where: \.isDefault)?.id ?? workspaces.first?.id
        }
        .onChange(of: model.selectedID) { _, _ in target = nil }
        .onChange(of: model.selected?.memberIDs) { _, members in
            if let target, members?.contains(target) != true { self.target = nil }
        }
        .onDisappear { model.stop() }
        .sheet(isPresented: $showSetup, onDismiss: { pendingSeed = nil }) {
            TeamDiscussionSetupView(model: model, creating: creating, seed: pendingSeed)
        }
        .confirmationDialog(L.string("team.discussion.delete_confirm"), isPresented: Binding(
            get: { deleteID != nil }, set: { if !$0 { deleteID = nil } })) {
            Button(L.string("common.delete"), role: .destructive) { if let deleteID { Task { await model.delete(deleteID) } }; deleteID = nil }
            Button(L.string("common.cancel"), role: .cancel) { deleteID = nil }
        }
    }

    private func transcript(_ discussion: TeamDiscussion) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(discussion.messages) { message in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text(message.kind == .user ? L.string("team.discussion.you")
                                    : message.kind == .reference ? L.string("team.discussion.reference") : message.speaker).font(.headline)
                                if message.kind == .summary { Text(L.string("team.discussion.conclusion")).font(.caption).foregroundStyle(.secondary) }
                                Spacer()
                                if let usage = message.usage { Text(L.format(message.usageEstimated == true
                                    ? "team.discussion.estimated_usage" : "team.discussion.usage", usage.tokens)).font(.caption).foregroundStyle(.secondary) }
                            }
                            if let model = message.model { Text(model).font(.caption2).foregroundStyle(.secondary) }
                            MarkdownView(text: message.text, documentID: "\(space.rawValue)/\(discussion.id)/\(message.id)", sourceContext: .scoped(to: space))
                        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).meetCard().id(message.id)
                    }
                }.padding(2)
            }.onChange(of: discussion.messages.count) { _, _ in
                if let last = discussion.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }.frame(maxHeight: .infinity)
    }

    private func prepare(_ discussion: TeamDiscussion) {
        do {
            guard spaceScope.isCurrent && spaceScope.space == space, let workspaceID,
                  let original = workspaces.first(where: { $0.id == workspaceID }),
                  WorkspaceRegistry.shared.workspaces(for: space).contains(original) else { throw TeamDiscussionError.unavailable }
            let referenceText = try discussion.executionReference()
            let truncated = referenceText.count > 16_000
            let excerpt = truncated ? String(referenceText.prefix(16_000)) : referenceText
            let reference = ChatMessageReference(
                kind: "discussion",
                title: discussion.title.isEmpty ? L.string("team.section.discussions") : discussion.title,
                content: excerpt,
                truncated: truncated,
                sourceID: discussion.id.uuidString
            )
            ProductRoute.open(
                space: space,
                page: "chat",
                draft: L.string("team.discussion.execution_prompt"),
                workspaceID: workspaceID,
                references: [reference]
            )
        } catch { model.error = L.actionableError(error, fallbackKey: "team.discussion.error") }
    }
}

private struct TeamDiscussionSetupView: View {
    let model: TeamDiscussionModel
    let creating: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var members: [UUID]
    @State private var saving = false

    let seed: DiscussionComposerSeed?
    init(model: TeamDiscussionModel, creating: Bool, seed: DiscussionComposerSeed? = nil) {
        self.seed = seed
        self.model = model; self.creating = creating
        _title = State(initialValue: creating ? String((seed?.text ?? "").prefix(100)) : (model.selected?.title ?? ""))
        _members = State(initialValue: creating ? (seed?.members ?? []) : (model.selected?.memberIDs ?? []).filter { id in model.agents.contains { $0.id == id } })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L.string(creating ? "team.discussion.new" : "team.discussion.members")).font(.title2)
            TextField(L.string("team.discussion.title"), text: $title)
            Text(L.string("team.discussion.member_hint")).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.agents) { agent in
                        Toggle(agent.displayName, isOn: Binding(get: { members.contains(agent.id) }, set: { selected in
                            if selected, members.count < TeamDiscussionPolicy.maxMembers { members.append(agent.id) }
                            else if !selected { members.removeAll { $0 == agent.id } }
                        })).disabled(!members.contains(agent.id) && members.count >= TeamDiscussionPolicy.maxMembers)
                    }
                }
            }.frame(minHeight: 120, maxHeight: 260)
            if model.agents.isEmpty { Text(L.string("team.create.no_agents")).foregroundStyle(.secondary) }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L.string("common.cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L.string("common.save")) {
                    saving = true
                    Task {
                        if await model.configure(title: title.trimmingCharacters(in: .whitespacesAndNewlines), members: members, creating: creating) {
                            if creating, let seed { model.input = seed.text }; dismiss()
                        }
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).disabled(saving || members.isEmpty || !Set(members).isSubset(of: Set(model.agents.map(\.id))) || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || title.count > 200)
            }
        }.padding(22).frame(width: 480)
    }
}
