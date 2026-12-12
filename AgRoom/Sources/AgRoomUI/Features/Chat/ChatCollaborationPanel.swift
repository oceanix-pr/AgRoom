import SwiftUI
import Combine
import AgRoomCore

/// An inspector for one displayed answer, not another task list or a second execution controller.
struct ChatCollaborationPanel: View {
    let model: ChatViewModel
    let editNext: () -> Void
    @State private var change = 0
    @State private var record: TeamTaskRecord?
    @State private var failedID: UUID?

    private var messageID: UUID? { model.activeSessionId.flatMap { model.tracePanelBySession[$0]?.messageID } }
    private var report: RequestContextReport? {
        if let run = model.activeRun, run.messageID == messageID, let live = run.engine?.requestReport, live.teamTaskID != nil { return live }
        return model.liveContextReport
    }
    private var taskID: UUID? {
        if let messageID, let liveID = model.liveTeamTaskIDByMessage[messageID] { return liveID }
        return report?.teamTaskID ?? model.liveTrace.last(where: { $0.evidence?.teamRun != nil })?.evidence?.teamRun?.taskID
    }
    private struct RefreshKey: Equatable { let id: UUID?; let revision: Int }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox(L.string("chat.arrange.next")) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(model.composerArrangement?.summary ?? L.string("team.workflow.auto"))
                        Button(L.string("chat.arrange.configure"), action: editNext)
                            .disabled(model.isComposingGoal || model.activeSkillGenerationOffer != nil)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if let spec = report?.executionSpec {
                    GroupBox(L.string("chat.arrange.sent")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(spec.summary { model.agentDisplayName(forToolName: Agent.toolName(for: $0)) })
                            let fulfilled = spec.isFulfilled(by: model.liveTrace)
                            let failed = spec.terminalFailure(in: model.liveTrace) != nil
                            Label(L.string(failed ? "chat.arrange.failedReceipt" : (fulfilled ? "chat.arrange.received" : "chat.arrange.noReceipt")), systemImage: failed ? "exclamationmark.circle" : (fulfilled ? "checkmark.circle" : "circle.dashed"))
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let id = taskID {
                    if let record, record.id == id {
                        CompactTeamRun(record: record, space: model.space)
                        TeamWriteChangesInlineCard(spaceScope: model.spaceScope, space: model.space, taskID: id, showOpenBoardButton: false)
                    }
                    else if failedID == id { Text(L.string("error.database")).foregroundStyle(.secondary) }
                    Button(L.string("team.writes.inline.open_board")) { ProductRoute.open(space: model.space, page: "team", taskID: id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button(L.string("chat.arrange.history")) { ProductRoute.open(space: model.space, page: "team") }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onReceive(NotificationCenter.default.publisher(for: TeamTaskStore.didChange)) { notice in
            // The notification is only an invalidation. Never read another run or another space by its payload.
            if let id = notice.object as? UUID, id == taskID { change &+= 1 }
        }
        .task(id: RefreshKey(id: taskID, revision: change)) {
            guard let id = taskID, let store = model.spaceScope.makeTeamTaskStore() else { record = nil; return }
            do {
                let updated = try await store.task(id: id)
                guard !Task.isCancelled, id == taskID, model.spaceScope.isCurrent, model.spaceScope.space == model.space else { return }
                record = updated; failedID = updated == nil ? id : nil
            } catch {
                guard !Task.isCancelled, id == taskID else { return }
                failedID = id; record = nil
            }
        }
    }
}

private struct CompactTeamRun: View {
    let record: TeamTaskRecord
    let space: AppSpace
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(record.plan.effectiveWorkflow.displayName, systemImage: record.plan.effectiveWorkflow.symbol).font(.headline)
            Text(L.string("team.status." + record.status.rawValue)).font(.caption)
            if !record.status.isTerminal { TeamLiveProgressSection(run: .init(space: space, taskID: record.id)) }
            ForEach(Array(record.plan.subtasks.enumerated()), id: \.element.id) { i, stage in
                let result = record.report?.subtasks.first { $0.id == stage.id }
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(i + 1). \(stage.title)").bold()
                    Text(stage.role.displayName).foregroundStyle(.secondary)
                    if let name = result?.assignment?.name { Text(verbatim: "@" + name) }
                    if !stage.dependsOn.isEmpty {
                        let positions = stage.dependsOn.compactMap { id in record.plan.subtasks.firstIndex { $0.id == id }.map { String($0 + 1) } }
                        Text(L.string("chat.arrange.dependencies") + ": " + positions.joined(separator: ", "))
                    }
                    if let slug = stage.requiredSkill { Text(verbatim: "/" + slug) }
                    Text(result.map { L.string("team.outcome." + $0.outcome.rawValue) } ?? L.string("team.status.pending"))
                    if let summary = result?.summary, !summary.isEmpty { Text(verbatim: summary).lineLimit(3).textSelection(.enabled) }
                }.font(.caption)
            }
            if let verification = record.report?.verification {
                Divider()
                Label(L.string(verification.passed ? "team.verification.passed" : "team.verification.failed"), systemImage: "checkmark.shield")
                Text(L.teamMessage(verification.summary)).lineLimit(3).font(.caption)
            }
            if let report = record.report {
                Text("\(L.string("team.artifacts")): \(report.artifacts.count) · \(L.format("team.discussion.usage", report.usage.tokens))").font(.caption)
                if let reason = report.errors.first { Text(L.teamMessage(reason)).font(.caption).foregroundStyle(.red) }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 对话内与右侧协作面板共用的团队文件变更与回滚卡：
/// 仅读取当前空间 `TeamWriteStore`，复用 `TeamWriteRevertService` 的租约与内容摘要校验，不绕过任何回滚边界。
struct TeamWriteChangesInlineCard: View {
    let spaceScope: SpaceScope
    let space: AppSpace
    let taskID: UUID
    var showOpenBoardButton: Bool = true

    @State private var records: [TeamWriteRecord] = []
    @State private var revertingID: UUID?
    @State private var isRevertingAll = false
    @State private var revertPrompt: RevertPrompt?
    @State private var errorMessage: String?

    private enum RevertPrompt {
        case single(TeamWriteRecord)
        case all(count: Int)
    }

    private var activeRecords: [TeamWriteRecord] {
        records.filter { !$0.isReverted }
    }

    static func displayPath(for path: String, allPaths: [String]) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return path }
        if allPaths.count > 1 {
            let splitAll = allPaths.map { $0.split(separator: "/", omittingEmptySubsequences: true).map(String.init) }
            var common = 0
            let minLen = splitAll.map(\.count).min() ?? 0
            while common < minLen - 1 {
                let candidate = splitAll[0][common]
                if splitAll.allSatisfy({ $0[common] == candidate }) {
                    common += 1
                } else {
                    break
                }
            }
            if common > 0 {
                return components.dropFirst(common).joined(separator: "/")
            }
        }
        return components.suffix(3).joined(separator: "/")
    }

    private func styledPathText(_ path: String) -> Text {
        let nameStart = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
        var directory = AttributedString(path[..<nameStart])
        directory.foregroundColor = .secondary
        var name = AttributedString(path[nameStart...])
        name.foregroundColor = .primary
        return Text(directory + name)
    }

    private func previewDiff(for record: TeamWriteRecord, summary: FileChangePreviewBuilder.TextDiffSummary) -> String? {
        if let diff = summary.diff, !diff.isEmpty { return diff }
        guard record.oldContent == nil, !record.newContent.isEmpty else { return nil }
        let lines = record.newContent.components(separatedBy: "\n")
        let shown = lines.prefix(40).map { "+\($0)" }
        let suffix = lines.count > 40 ? ["… (\(lines.count - 40) more lines)"] : []
        return (["@@ -0,0 +1,\(lines.count) @@"] + shown + suffix).joined(separator: "\n")
    }

    var body: some View {
        Group {
            if !records.isEmpty {
                let allPaths = records.map(\.path)
                let summaries: [UUID: FileChangePreviewBuilder.TextDiffSummary] = Dictionary(
                    uniqueKeysWithValues: records.map { ($0.id, FileChangePreviewBuilder.textDiffSummary(old: $0.oldContent, new: $0.newContent)) }
                )
                let totalAdded = summaries.values.compactMap(\.added).reduce(0, +)
                let totalRemoved = summaries.values.compactMap(\.removed).reduce(0, +)
                let hasAnyCounts = summaries.values.contains { $0.added != nil || $0.removed != nil }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Label(
                            L.format("team.writes.inline.title", records.count),
                            systemImage: "doc.badge.gearshape"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        if hasAnyCounts {
                            HStack(spacing: 4) {
                                Text(verbatim: "+\(totalAdded)").foregroundStyle(.green)
                                Text(verbatim: "−\(totalRemoved)").foregroundStyle(.red)
                            }
                            .font(.caption2.monospacedDigit())
                        }
                        Spacer(minLength: 4)
                        if activeRecords.count > 1 {
                            Button(L.string("team.writes.revert_all")) {
                                revertPrompt = .all(count: activeRecords.count)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .disabled(revertingID != nil || isRevertingAll)
                        }
                        if showOpenBoardButton {
                            Button(L.string("team.writes.inline.open_board")) {
                                ProductRoute.open(space: space, page: "team", taskID: taskID)
                            }
                            .buttonStyle(.link)
                            .font(.caption2)
                        }
                    }

                    ForEach(records) { record in
                        let summary = summaries[record.id] ?? FileChangePreviewBuilder.textDiffSummary(old: record.oldContent, new: record.newContent)
                        let diffText = previewDiff(for: record, summary: summary)
                        let shortPath = Self.displayPath(for: record.path, allPaths: allPaths)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                styledPathText(shortPath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                    .help(record.path)
                                Spacer(minLength: 4)
                                if let added = summary.added, let removed = summary.removed {
                                    HStack(spacing: 3) {
                                        Text(verbatim: "+\(added)").foregroundStyle(.green)
                                        Text(verbatim: "−\(removed)").foregroundStyle(.red)
                                    }
                                    .font(.caption2.monospacedDigit())
                                    .fixedSize()
                                }
                                StatusBadge(
                                    text: L.string(record.isReverted ? "team.writes.reverted" : "team.writes.available"),
                                    color: record.isReverted ? .secondary : .orange
                                )
                                if !record.isReverted {
                                    Button(revertingID == record.id ? L.string("team.writes.reverting") : L.string("team.writes.revert")) {
                                        revertPrompt = .single(record)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(revertingID != nil || isRevertingAll)
                                }
                            }
                            if let diffText, !diffText.isEmpty {
                                DisclosureGroup(L.string("team.writes.preview")) {
                                    ScrollView {
                                        DiffTextView(diff: diffText)
                                    }
                                    .frame(maxHeight: 160)
                                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                                }
                                .font(.caption2)
                            }
                        }
                        .padding(8)
                        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .meetCard()
            }
        }
        .task(id: taskID) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: TeamTaskStore.didChange)) { notice in
            if let id = notice.object as? UUID, id == taskID { Task { await load() } }
        }
        .confirmationDialog(
            revertDialogTitle,
            isPresented: Binding(get: { revertPrompt != nil }, set: { if !$0 { revertPrompt = nil } }),
            titleVisibility: .visible
        ) {
            switch revertPrompt {
            case .single(let record):
                Button(L.string("team.writes.revert"), role: .destructive) {
                    revertPrompt = nil
                    revertSingle(record)
                }
            case .all:
                Button(L.string("team.writes.revert_all"), role: .destructive) {
                    revertPrompt = nil
                    revertAll()
                }
            case nil:
                EmptyView()
            }
            Button(L.string("common.cancel"), role: .cancel) { revertPrompt = nil }
        } message: {
            switch revertPrompt {
            case .single(let record):
                Text(record.oldContent == nil
                    ? L.format("team.writes.revert_confirm.message_new", record.path)
                    : L.format("team.writes.revert_confirm.message", record.path))
            case .all(let count):
                Text(L.format("team.writes.revert_all_confirm.message", count))
            case nil:
                EmptyView()
            }
        }
    }

    private var revertDialogTitle: String {
        switch revertPrompt {
        case .all: L.string("team.writes.revert_all_confirm.title")
        default: L.string("team.writes.revert_confirm.title")
        }
    }

    private func load() async {
        guard spaceScope.isCurrent, spaceScope.space == space,
              let store = spaceScope.makeTeamWriteStore() else {
            records = []
            return
        }
        do {
            let loaded = try await store.records(taskID: taskID)
            guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == space else { return }
            records = Array(loaded.reversed())
        } catch {
            guard !Task.isCancelled else { return }
            records = []
        }
    }

    private func revertSingle(_ record: TeamWriteRecord) {
        guard spaceScope.isCurrent, spaceScope.space == space,
              let store = spaceScope.makeTeamWriteStore() else { return }
        revertingID = record.id
        errorMessage = nil
        Task {
            defer { revertingID = nil }
            do {
                _ = try await TeamWriteRevertService(store: store).revert(record)
                await load()
            } catch {
                await load()
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.team")
            }
        }
    }

    private func revertAll() {
        guard spaceScope.isCurrent, spaceScope.space == space,
              let store = spaceScope.makeTeamWriteStore() else { return }
        isRevertingAll = true
        errorMessage = nil
        Task {
            defer { isRevertingAll = false }
            do {
                _ = try await TeamWriteRevertService(store: store).revertAll(taskID: taskID)
                await load()
            } catch {
                await load()
                errorMessage = L.actionableError(error, fallbackKey: "error.actionable.team")
            }
        }
    }
}
