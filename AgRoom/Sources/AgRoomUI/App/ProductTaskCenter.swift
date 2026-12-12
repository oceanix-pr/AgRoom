import AppKit
import Combine
import SwiftUI
import AgRoomCore

typealias TaskCenterDaemonSnapshot = (Set<UUID>, [LocatedDaemonRecord], [UUID: [OperationJournal.Entry]])

private struct TaskHistoryClearRequest {
    let space: AppSpace
    let item: ProductTaskCenterItem?
}

struct TaskCenterPanel: View {
    private var spaceScope: SpaceScope { model.spaceScope }
    @Bindable var model: ChatViewModel
    var jobCenter: JobCenter = .shared
    var initialJobID: UUID? = nil
    var initialTab: CenterTab = .tasks
    var initialGroup: ProductTaskGroup? = nil
    var initialTeamTaskID: UUID? = nil
    var openDiscussions: Bool = false
    var initialDiscussionSeed: DiscussionComposerSeed? = nil
    var isWindowHosted: Bool = false
    var onClose: (() -> Void)? = nil
    var handoffStore: DaemonHandoffStore = .standard
    var daemonSnapshot: @Sendable (AppSpace) async -> TaskCenterDaemonSnapshot = { space in
        await Task.detached {
            let store = DaemonHandoffStore.standard
            let all = store.records(in: space)
            let activeIDs = store.isDaemonAlive() ? Set(all.filter { $0.record.state.isActionable }.compactMap { $0.record.settings.taskAuthorization?.runID }) : []
            let recovery = all.filter { if case .recoveryRequired = $0.record.state { return true }; return false }
            var unresolved: [UUID: [OperationJournal.Entry]] = [:]
            for located in recovery where unresolved[located.record.id] == nil {
                unresolved[located.record.id] = OperationJournal(
                    directory: store.runDirectory(id: located.record.id, origin: located.origin))
                    .unresolvedEntries()
            }
            let pending = all.filter { $0.record.state == .committing }
            return (activeIDs, pending + recovery, unresolved)
        }.value
    }
    @Environment(\.dismiss) private var dismiss
    @State private var items: [ProductTaskCenterItem] = []
    @State private var jobs: [BackgroundJob] = []
    @State private var group: ProductTaskGroup?
    @State private var source: ProductTaskSource?
    @State private var search = ""
    @State private var selected: ProductTaskCenterItem?
    @State private var previewedItem: ProductTaskCenterItem?
    @State private var hasMore = false
    @State private var loading = false
    @State private var generation = UUID()
    @State private var recoveries: [LocatedDaemonRecord] = []
    @State private var quarantinedEvidence: [DaemonHandoffStore.QuarantinedEvidence] = []
    @State private var scopedUnknownEvidence: [DaemonHandoffStore.QuarantinedEvidence] = []
    @State private var hasUnattributedEvidence = false
    @State private var duplicateRecordIDs: [UUID] = []
    @State private var unresolved: [UUID: [OperationJournal.Entry]] = [:]
    @State private var abandoning: LocatedDaemonRecord?
    @State private var abandoningEvidence: DaemonHandoffStore.QuarantinedEvidence?
    @State private var inspectingScopedEvidence: DaemonHandoffStore.QuarantinedEvidence?
    @State private var abandoningScopedEvidence: DaemonHandoffStore.QuarantinedEvidence?
    @State private var historyClearRequest: TaskHistoryClearRequest?
    @State private var clearingHistory = false
    @State private var clearFeedback: String?
    @State private var archivedLegacyJobs = false
    @State private var errorText: String?
    @State private var pendingTeamApprovals = 0
    @State private var pendingReviewGoals = 0
    @State private var requestedCollaborationTaskID: UUID? = nil
    enum CenterTab: String, CaseIterable {
        case tasks, collaboration, artifacts, goals
        /// 任务中心顶部保留「任务 / 协作 / 目标」；成果库已收敛至非模态「文件 → 成果库」。
        static let panelTabs: [CenterTab] = [.tasks, .collaboration, .goals]
    }
    @State private var activeTab: CenterTab = .tasks
    @State private var didApplyInitialTab = false
    private let pageSize = 40

    private func closePanel() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func bringMainWindowForwardIfNeeded() {
        if isWindowHosted {
            NSApp.windows.first(where: { $0.identifier == AgRoomWindowIdentifier.main })?.makeKeyAndOrderFront(nil)
        } else {
            dismiss()
        }
    }

    private var hasActiveTasksOrJobs: Bool {
        items.contains { $0.status.taskGroup == .active } || jobs.contains(where: \.isActive)
    }

    private func tabTitle(_ tab: CenterTab) -> String {
        switch tab {
        case .tasks:
            return L.string("product.tasks")
        case .collaboration:
            return pendingTeamApprovals > 0
                ? "\(L.string("nav.team")) (\(pendingTeamApprovals))"
                : L.string("nav.team")
        case .artifacts:
            return L.string("product.artifact.library")
        case .goals:
            return pendingReviewGoals > 0
                ? "\(L.string("goal.library")) (\(pendingReviewGoals))"
                : L.string("goal.library")
        }
    }

    private var filterKey: String { "\(model.space.rawValue):\(group?.rawValue ?? "all"):\(source?.rawValue ?? "all"):\(search):\(model.showHiddenSessions)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text(L.string("product.tasks")).font(.title2.bold())
                SpaceIdentityTag(space: model.space, compact: true)
                Picker("", selection: $activeTab) {
                    ForEach(CenterTab.panelTabs, id: \.self) { tab in
                        Text(tabTitle(tab)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)
                Spacer()
                if activeTab == .tasks {
                    Button(L.string("common.refresh")) { Task { await load(reset: true) } }.disabled(loading)
                }
                Button(L.string("common.close")) { closePanel() }.keyboardShortcut(.cancelAction)
            }
            if activeTab == .collaboration {
                TeamTasksView(
                    spaceScope: spaceScope,
                    source: nil,
                    embedded: true,
                    externalSelectedTaskID: requestedCollaborationTaskID,
                    initialShowDiscussions: openDiscussions,
                    initialDiscussionSeed: initialDiscussionSeed,
                    onDismissParent: { bringMainWindowForwardIfNeeded() }
                )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1))
            } else if activeTab == .artifacts {
                artifactsSheet
            } else if activeTab == .goals {
                goalsEmbeddedView
            } else {
                Picker(L.string("product.tasks.group"), selection: $group) {
                    Text(L.string("product.tasks.all")).tag(Optional<ProductTaskGroup>.none)
                    ForEach(ProductTaskGroup.allCases, id: \.self) { value in
                        Text(L.string("product.tasks.group." + value.rawValue)).tag(Optional(value))
                    }
                }.pickerStyle(.segmented)
                HStack {
                    TextField(L.string("product.tasks.search"), text: $search)
                        .accessibilityIdentifier("product.tasks.search")
                    Picker(L.string("product.tasks.source"), selection: $source) {
                        Text(L.string("product.tasks.all_sources")).tag(Optional<ProductTaskSource>.none)
                        ForEach(ProductTaskSource.allCases, id: \.self) { value in
                            Text(L.string("product.tasks.source." + value.rawValue)).tag(Optional(value))
                        }
                    }.frame(width: 220)
                }
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            if (group == nil || group == .attention) && (source == nil || source == .team) && search.isEmpty && pendingTeamApprovals > 0 {
                                HStack(spacing: 10) {
                                    Label(L.format("team.approval.chat.pending_count", pendingTeamApprovals), systemImage: "checkmark.shield")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.orange)
                                    Spacer()
                                    Button(L.string("team.approval.view_all")) {
                                        activeTab = .collaboration
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                            }
                            if (group == nil || group == .attention) && (source == nil || source == .chat) && search.isEmpty {
                                ForEach(recoveries, id: \.record.id) { record in recoveryRow(record) }
                                ForEach(quarantinedEvidence) { evidence in quarantinedRow(evidence) }
                                ForEach(scopedUnknownEvidence) { evidence in scopedEvidenceRow(evidence) }
                                ForEach(duplicateRecordIDs, id: \.self) { id in duplicateEvidenceRow(id) }
                                if hasUnattributedEvidence {
                                    Label(L.string("product.recovery.global.settings_hint"), systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.orange).padding(12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            ForEach(items) { item in taskRow(item); Divider() }
                            if items.isEmpty && recoveries.isEmpty && quarantinedEvidence.isEmpty &&
                                scopedUnknownEvidence.isEmpty && duplicateRecordIDs.isEmpty &&
                                !hasUnattributedEvidence && pendingTeamApprovals == 0 && !loading {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(L.string("product.tasks.empty")).foregroundStyle(.secondary)
                                    if group != nil || source != nil || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Button(L.string("filter.reset")) {
                                            group = nil
                                            source = nil
                                            search = ""
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(.vertical, 30)
                            }
                            if hasMore {
                                Button(L.string("product.tasks.more")) { Task { await load(reset: false) } }.disabled(loading)
                            }
                        }
                        .padding(.trailing, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minWidth: 340, maxWidth: previewedItem == nil ? .infinity : 430)

                    if let preview = previewedItem {
                        Divider()
                        ProductTaskDetailView(
                            model: model,
                            item: preview,
                            job: preview.source == .job ? jobs.first { $0.id == preview.sourceID } : nil,
                            jobCenter: jobCenter,
                            embedded: true,
                            onJobUpdated: { job in
                                guard let index = items.firstIndex(where: { $0.id == preview.id }) else { return }
                                let updated = ProductTaskCenterItem.job(job)
                                if let group, group != updated.status.taskGroup {
                                    items.remove(at: index)
                                    previewedItem = items.first
                                } else {
                                    items[index] = updated
                                    previewedItem = updated
                                }
                            },
                            onOpenIndexSettings: {
                                let space = model.space
                                guard spaceScope.selectedSpace == space else { return }
                                ProductRoute.post(.init(space: space, page: HubNavItem.settings.rawValue, settingsTab: .knowledge))
                                dismiss()
                            }
                        ) {
                            openSource(preview)
                        } onReuse: { run in
                            let workspace = model.taskWorkspace(id: run.workspaceID)
                            ProductRoute.open(space: model.space, page: "chat", draft: run.prompt, workspaceID: workspace?.id, draftMode: run.mode)
                            dismiss()
                        } onContinue: { artifact, run in
                            continueArtifact(artifact, run: run)
                        } onContinueSnapshot: { artifact, run, url in
                            continueArtifact(artifact, run: run, snapshot: url)
                        } onFollowUp: { draft in
                            let workspace = model.taskWorkspace(id: preview.workspaceID)
                            ProductRoute.open(space: model.space, page: "chat", draft: draft, workspaceID: workspace?.id, draftMode: preview.mode)
                            dismiss()
                        } onFollowUpReference: { draft, reference in
                            let workspace = model.taskWorkspace(id: preview.workspaceID)
                            ProductRoute.open(space: model.space, page: "chat", draft: draft, workspaceID: workspace?.id, draftMode: preview.mode, references: [reference])
                            dismiss()
                        }
                        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                HStack {
                    if loading || clearingHistory { ProgressView().controlSize(.small) }
                    Text(L.string("product.tasks.history.help")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(L.string("product.tasks.clear_finished")) {
                        historyClearRequest = .init(space: model.space, item: nil)
                    }
                    .controlSize(.small).disabled(loading || clearingHistory)
                }
                if let clearFeedback { Text(clearFeedback).foregroundStyle(.secondary).font(.caption) }
                if let errorText { Text(errorText).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            }
        }.padding(20).resizableSheet(enabled: !isWindowHosted, minWidth: 820, idealWidth: 1020, minHeight: 540, idealHeight: 700)
        .onAppear {
            if !didApplyInitialTab {
                didApplyInitialTab = true
                activeTab = initialTab == .artifacts ? .tasks : initialTab
                if let initialGroup {
                    group = initialGroup
                }
                if let initialTeamTaskID {
                    requestedCollaborationTaskID = initialTeamTaskID
                }
            }
        }
        .task(id: filterKey) {
            items = []; previewedItem = nil; recoveries = []; quarantinedEvidence = []; scopedUnknownEvidence = []
            duplicateRecordIDs = []
            hasUnattributedEvidence = false
            unresolved = [:]; hasMore = false
            do { try await Task.sleep(for: .milliseconds(180)); await load(reset: true) } catch {}
        }
        .task(id: model.space) {
            await refreshGoalBadgeCount()
        }
        .task(id: initialJobID) {
            guard let initialJobID else { return }
            do {
                guard let store = spaceScope.makeJobRunStore() else { throw SpaceSearchError.unavailable }
                let saved = try await store.run(id: initialJobID)
                let live = jobCenter.snapshot(space: model.space).first { $0.id == initialJobID && $0.state != .interrupted }
                guard !Task.isCancelled, spaceScope.selectedSpace == model.space else { return }
                guard let job = live ?? saved else { throw SpaceSearchError.missing }
                selected = .job(job)
            } catch { if !Task.isCancelled { errorText = L.errorDescription(error) } }
        }
        .task(id: model.space) {
            let space = model.space
            for await values in jobCenter.stream(space: space) {
                guard !Task.isCancelled, model.space == space else { break }
                jobs = values
                if !loading && !clearingHistory && items.count <= pageSize { await load(reset: true) }
            }
        }
        .task(id: model.space) {
            let space = model.space
            pendingTeamApprovals = 0
            for await count in await TeamApprovalCenter.shared.counts(space: space.rawValue) {
                guard !Task.isCancelled, model.space == space else { break }
                pendingTeamApprovals = count
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
                if activeTab == .tasks && hasActiveTasksOrJobs && !loading && !clearingHistory && items.count <= pageSize {
                    await load(reset: true)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductTaskRunStore.didChange)
            .merge(with: NotificationCenter.default.publisher(for: ProductTaskCenterStore.didChange))
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)) { _ in
            if !loading && !clearingHistory && items.count <= pageSize { Task { await load(reset: true) } }
        }
        .sheet(item: $selected) { item in
            ProductTaskDetailView(model: model, item: item, job: item.source == .job ? jobs.first { $0.id == item.sourceID } : nil, jobCenter: jobCenter,
                onJobUpdated: { job in
                    guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
                    let updated = ProductTaskCenterItem.job(job)
                    if let group, group != updated.status.taskGroup { items.remove(at: index) }
                    else { items[index] = updated }
                }, onOpenIndexSettings: {
                    let space = model.space
                    guard spaceScope.selectedSpace == space else { return }
                    ProductRoute.post(.init(space: space, page: HubNavItem.settings.rawValue, settingsTab: .knowledge))
                    dismiss()
                }) {
                openSource(item)
            } onReuse: { run in
                let workspace = model.taskWorkspace(id: run.workspaceID)
                ProductRoute.open(space: model.space, page: "chat", draft: run.prompt, workspaceID: workspace?.id, draftMode: run.mode)
                dismiss()
            } onContinue: { artifact, run in
                continueArtifact(artifact, run: run)
            } onContinueSnapshot: { artifact, run, url in
                continueArtifact(artifact, run: run, snapshot: url)
            } onFollowUp: { draft in
                let workspace = model.taskWorkspace(id: item.workspaceID)
                ProductRoute.open(space: model.space, page: "chat", draft: draft, workspaceID: workspace?.id, draftMode: item.mode)
                dismiss()
            } onFollowUpReference: { draft, reference in
                let workspace = model.taskWorkspace(id: item.workspaceID)
                ProductRoute.open(space: model.space, page: "chat", draft: draft, workspaceID: workspace?.id, draftMode: item.mode, references: [reference])
                dismiss()
            }
        }

        .confirmationDialog(L.string(historyClearRequest?.item == nil ? "product.tasks.clear_finished" : "product.tasks.clear_one"),
            isPresented: Binding(get: { historyClearRequest != nil }, set: { if !$0 { historyClearRequest = nil } }),
            titleVisibility: .visible, presenting: historyClearRequest) { request in
            Button(L.string(request.item == nil ? "product.tasks.clear_finished" : "product.tasks.clear_one"), role: .destructive) {
                Task { await clearHistory(request) }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { request in
            if let item = request.item {
                Text(L.format("product.tasks.clear_one.help", item.title.isEmpty ? L.string("chat.new") : item.title))
            } else {
                Text(L.string("product.tasks.clear_finished.help"))
            }
        }
        .confirmationDialog(L.string("product.recovery.abandon"), isPresented: Binding(get: { abandoning != nil }, set: { if !$0 { abandoning = nil } })) {
            Button(L.string("product.recovery.abandon"), role: .destructive) {
                guard let located = abandoning else { return }
                let record = located.record
                abandoning = nil
                let originalSpace = model.space
                Task {
                    do {
                        guard record.space == originalSpace, spaceScope.selectedSpace == originalSpace,
                              let service = spaceScope.makeSessionService() else { throw ProductTaskHistoryError.invalidRecord }
                        let before = try await service.getMessagesDetailed(id: record.sessionId)
                        guard before.health == .healthy,
                              let original = before.messages.first(where: { $0.id == record.assistantMessageId }),
                              record.settings.taskAuthorization?.runID == nil ||
                                original.taskRun?.id == record.settings.taskAuthorization?.runID,
                              spaceScope.selectedSpace == originalSpace else { throw ProductTaskHistoryError.invalidRecord }
                        try await service.updateMessage(sessionId: record.sessionId, messageId: record.assistantMessageId,
                            expectedTaskRunID: original.taskRun?.id, clearPendingForMessage: true) { $0.runStatus = .cancelled }
                        let after = try await service.getMessagesDetailed(id: record.sessionId)
                        guard after.health == .healthy,
                              after.messages.first(where: { $0.id == record.assistantMessageId })?.runStatus == .cancelled,
                              after.pendingConfirmation == nil, after.pendingQuestion == nil,
                              spaceScope.selectedSpace == originalSpace else { throw ProductTaskHistoryError.invalidRecord }
                        let handoffStore = handoffStore
                        let resolved = await Task.detached { handoffStore.abandonRecovery(id: record.id, space: record.space) }.value
                        guard resolved else { throw ProductTaskHistoryError.invalidRecord }
                        guard model.space == originalSpace, spaceScope.selectedSpace == originalSpace else { return }
                        await model.refreshFromDatabase()
                        await load(reset: true)
                    } catch {
                        if model.space == originalSpace, spaceScope.selectedSpace == originalSpace {
                            errorText = L.string("product.recovery.failed")
                        }
                    }
                }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.recovery.abandon.help")) }
        .confirmationDialog(L.string("product.recovery.abandon"), isPresented: Binding(get: { abandoningEvidence != nil }, set: { if !$0 { abandoningEvidence = nil } })) {
            Button(L.string("product.recovery.abandon"), role: .destructive) {
                guard let evidence = abandoningEvidence else { return }
                abandoningEvidence = nil
                let originalSpace = model.space
                let store = handoffStore
                let service = evidence.space == originalSpace ? spaceScope.makeSessionService() : nil
                Task {
                    let resolved = await store.abandonQuarantinedEvidence(evidence,
                        space: originalSpace, sessionService: service)
                    guard !Task.isCancelled, model.space == originalSpace, spaceScope.selectedSpace == originalSpace else { return }
                    if resolved {
                        await model.refreshFromDatabase()
                        await load(reset: true)
                    } else { errorText = L.string("product.recovery.failed") }
                }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.recovery.quarantined.abandon_help")) }
        .confirmationDialog(L.string("product.recovery.global.title"), isPresented: Binding(get: { inspectingScopedEvidence != nil }, set: { if !$0 { inspectingScopedEvidence = nil } })) {
            Button(L.string("product.recovery.global.open")) {
                guard let evidence = inspectingScopedEvidence else { return }
                inspectingScopedEvidence = nil
                let currentSpace = model.space
                guard spaceScope.selectedSpace == currentSpace,
                      evidence.origin == .space(currentSpace) else { return }
                openEvidenceCopy(evidence, in: currentSpace)
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.recovery.global.help")) }
        .confirmationDialog(L.string("product.recovery.abandon"), isPresented: Binding(get: { abandoningScopedEvidence != nil }, set: { if !$0 { abandoningScopedEvidence = nil } })) {
            Button(L.string("product.recovery.abandon"), role: .destructive) {
                guard let evidence = abandoningScopedEvidence else { return }
                abandoningScopedEvidence = nil
                let currentSpace = model.space
                guard spaceScope.selectedSpace == currentSpace,
                      evidence.origin == .space(currentSpace) else { return }
                let store = handoffStore
                Task {
                    let resolved = await Task.detached {
                        store.abandonUnattributedEvidence(evidence, in: currentSpace)
                    }.value
                    guard model.space == currentSpace,
                          spaceScope.selectedSpace == currentSpace else { return }
                    if resolved {
                        await model.refreshFromDatabase()
                        await load(reset: true)
                    } else { errorText = L.string("product.recovery.failed") }
                }
            }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.recovery.global.abandon_help")) }
    }

    private func taskRow(_ item: ProductTaskCenterItem) -> some View {
        let jobState = item.source == .job ? BackgroundJob.State(rawValue: item.sourceStatus) : nil
        let needsJobAction = item.source == .job && item.status == .recoveryRequired
        let isPreviewed = previewedItem?.id == item.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.title.isEmpty ? L.string("chat.new") : item.title).font(.headline).lineLimit(2)
                Spacer()
                Label(item.source == .scheduled ? L.string("scheduled.status." + item.sourceStatus) : (jobState?.taskCenterLabel ?? item.status.label), systemImage: item.status.icon).font(.caption)
                    .foregroundStyle(item.status.taskGroup == .attention ? .orange : .secondary)
            }
            HStack(spacing: 8) {
                Label(L.string("product.tasks.source." + item.source.rawValue), systemImage: sourceSymbol(for: item.source))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(sourceTint(for: item.source))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(sourceTint(for: item.source).opacity(0.10), in: Capsule())
                Text(item.startedAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !item.preview.isEmpty { Text(item.preview).font(.callout).lineLimit(3).textSelection(.enabled) }
            HStack {
                Button(L.string(needsJobAction ? "jobs.history.handle" : "product.tasks.details")) {
                    if item.source == .team {
                        requestedCollaborationTaskID = item.sourceID
                        activeTab = .collaboration
                    } else {
                        selected = item
                    }
                }
                    .accessibilityIdentifier("product.tasks.details." + item.id)
                Button(L.string("product.tasks.open_source")) { openSource(item) }
                    .accessibilityIdentifier("product.tasks.source." + item.id)
                if item.source == .job, let job = jobs.first(where: { $0.id == item.sourceID }), job.isActive {
                    Button(L.string("jobs.cancel")) { jobCenter.cancel(id: job.id) }
                }
                if item.canClearHistory {
                    Spacer()
                    Button(L.string("product.tasks.clear_one")) {
                        historyClearRequest = .init(space: model.space, item: item)
                    }
                    .accessibilityIdentifier("product.tasks.clear." + item.id)
                    .disabled(clearingHistory)
                }
            }.controlSize(.small)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isPreviewed ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isPreviewed ? Color.primary.opacity(0.14) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isPreviewed ? [.isSelected] : [])
        .accessibilityAction {
            if item.source == .team {
                requestedCollaborationTaskID = item.sourceID
                activeTab = .collaboration
            } else {
                previewedItem = (previewedItem?.id == item.id) ? nil : item
            }
        }
        .onTapGesture {
            if item.source == .team {
                requestedCollaborationTaskID = item.sourceID
                activeTab = .collaboration
            } else {
                previewedItem = (previewedItem?.id == item.id) ? nil : item
            }
        }
    }

    @ViewBuilder
    private var goalsEmbeddedView: some View {
        if let store = spaceScope.makeGoalStore() {
            GoalsPanel(store: store, includeHidden: model.showHiddenSessions, embedded: true) { goal in
                guard spaceScope.selectedSpace == model.space else { return }
                ProductRoute.open(space: model.space, page: "chat", sessionID: goal.sessionID)
                dismiss()
            }
        } else {
            Text(L.string("error.database")).padding()
        }
    }

    @ViewBuilder
    private var artifactsSheet: some View {
        if let store = spaceScope.makeArtifactStore() {
            ArtifactLibraryView(
                store: store,
                includeHidden: model.showHiddenSessions,
                embedded: true,
                roots: { model.taskWorkspace(id: $0.workspaceID)?.folderURLs ?? [] },
                onOpenSource: { record in
                    let space = model.space
                    Task {
                        let run = try? await spaceScope.makeTaskRunStore()?.run(id: record.runID)
                        let message = run?.sessionID == record.sessionID ? run?.messageID : nil
                        ProductRoute.open(space: space, page: "chat", sessionID: record.sessionID, messageID: message)
                        dismiss()
                    }
                },
                onUse: { record in
                    Task { await model.recordProductEvent(.artifactUsed, taskID: record.runID) }
                },
                onContinue: { artifact, url, record in
                    let space = model.space
                    Task {
                        guard await model.prepareArtifactContinuation(
                            artifact,
                            sessionID: record.sessionID,
                            workspaceID: record.workspaceID,
                            snapshot: url,
                            store: store
                        ) else { return }
                        ProductRoute.open(space: space, page: "chat", sessionID: model.activeSessionId)
                        dismiss()
                    }
                },
                onSaveToKnowledge: { record, onError in
                    ArtifactLibraryHandoff.saveToKnowledge(record: record, spaceScope: spaceScope, store: store,
                        roots: model.taskWorkspace(id: record.workspaceID)?.folderURLs ?? [], onComplete: { id in
                        dismiss()
                        ProductRoute.post(.init(space: model.space, page: "knowledge", contentID: id.uuidString))
                    }, onError: onError)
                },
                knowledgeService: { spaceScope.selectedSpace == model.space ? spaceScope.makeKnowledgeService() : nil },
                onKnowledgeSaved: { id in
                    dismiss()
                    ProductRoute.post(.init(space: model.space, page: "knowledge", contentID: id.uuidString))
                },
                noteStore: { spaceScope.selectedSpace == model.space ? spaceScope.makeNoteStore() : nil },
                onDraftMail: { record, onError in
                    ArtifactLibraryHandoff.draftMail(record: record, spaceScope: spaceScope, store: store,
                        roots: model.taskWorkspace(id: record.workspaceID)?.folderURLs ?? [], onError: onError)
                }
            )
        } else {
            Text(L.string("error.database")).padding()
        }
    }

    private func sourceSymbol(for source: ProductTaskSource) -> String {
        switch source {
        case .chat: "bubble.left.and.bubble.right"
        case .team: "person.3"
        case .scheduled: "calendar.badge.clock"
        case .job: "gearshape.2"
        }
    }

    private func sourceTint(for source: ProductTaskSource) -> Color {
        switch source {
        case .chat: .blue
        case .team: .indigo
        case .scheduled: .orange
        case .job: .teal
        }
    }

    private func openSource(_ item: ProductTaskCenterItem) {
        ProductRoute.post(.source(item, space: model.space))
        bringMainWindowForwardIfNeeded()
    }

    private func continueArtifact(_ artifact: TaskArtifact, run: ProductTaskRun, snapshot: URL? = nil) {
        let space = model.space
        Task {
            guard await model.prepareArtifactContinuation(artifact, sessionID: run.sessionID, workspaceID: run.workspaceID,
                mode: run.mode, snapshot: snapshot) else { return }
            ProductRoute.open(space: space, page: "chat", sessionID: model.activeSessionId)
            bringMainWindowForwardIfNeeded()
        }
    }

    private func clearHistory(_ request: TaskHistoryClearRequest) async {
        let space = request.space
        guard !clearingHistory, model.space == space, spaceScope.selectedSpace == space else { return }
        guard let store = spaceScope.makeTaskCenterStore() else { errorText = L.string("error.database"); return }
        clearingHistory = true; clearFeedback = nil; errorText = nil
        defer { clearingHistory = false }
        do {
            let count = try await store.clearFinished(only: request.item, jobs: jobCenter.snapshot(space: space))
            guard !Task.isCancelled, model.space == space, spaceScope.selectedSpace == space else { return }
            await load(reset: true)
            guard !Task.isCancelled, model.space == space, spaceScope.selectedSpace == space else { return }
            clearFeedback = count > 0 ? L.format("product.tasks.clear_finished.result", count)
                : L.string(request.item == nil ? "product.tasks.clear_finished.none" : "product.tasks.clear_one.unavailable")
        } catch {
            guard model.space == space, spaceScope.selectedSpace == space else { return }
            errorText = L.string("product.tasks.clear_finished.failed")
        }
    }

    private func load(reset: Bool) async {
        guard let store = spaceScope.makeTaskCenterStore() else { errorText = L.string("error.database"); return }
        let ticket = UUID(); generation = ticket; loading = true
        let space = model.space
        defer { if generation == ticket { loading = false } }
        do {
            guard let jobStore = spaceScope.makeJobRunStore() else { throw ProductTaskHistoryError.invalidRecord }
            if !archivedLegacyJobs {
                try await jobCenter.archiveHistory(to: jobStore)
                guard model.space == space else { return }
                archivedLegacyJobs = true
            }
            let daemon = await daemonSnapshot(space)
            let handoffStore = handoffStore
            let evidence = await Task.detached {
                let ownership = handoffStore.ownershipSnapshot()
                return (handoffStore.quarantinedEvidence(in: space),
                    handoffStore.unattributedEvidence(in: space), ownership)
            }.value
            let teamIDs = await TeamRunRegistry.shared.activeTaskIDs(in: space)
            let page = try await store.page(group: group, source: source, search: search, before: reset ? nil : items.last,
                limit: pageSize, activeChatRunIDs: model.activeTaskRunIDs.union(daemon.0), activeTeamTaskIDs: teamIDs,
                activeScheduledRunIDs: ScheduledTaskCenter.shared.activeRunIDs(in: space), jobs: jobs, includeHidden: model.showHiddenSessions)
            guard !Task.isCancelled, generation == ticket, model.space == space else { return }
            if reset { items = page.items }
            else { let existing = Set(items.map(\.id)); items += page.items.filter { !existing.contains($0.id) } }
            if let currentPreview = previewedItem {
                previewedItem = items.first(where: { $0.id == currentPreview.id })
            }
            hasMore = page.hasMore; recoveries = daemon.1; unresolved = daemon.2
            quarantinedEvidence = evidence.0
            scopedUnknownEvidence = evidence.1
            duplicateRecordIDs = Array(evidence.2.ambiguousRunIDsBySpace[space] ?? []).sorted { $0.uuidString < $1.uuidString }
            hasUnattributedEvidence = (evidence.2.unattributedSpaces.contains(space) && evidence.1.isEmpty) ||
                evidence.2.hasUnattributedQuarantine
            errorText = nil
        } catch {
            guard generation == ticket, !Task.isCancelled else { return }
            errorText = L.errorDescription(error)
        }
        await refreshGoalBadgeCount()
    }

    private func refreshGoalBadgeCount() async {
        let space = model.space
        guard let store = spaceScope.makeGoalStore() else { pendingReviewGoals = 0; return }
        do {
            let goals = try await store.list(limit: 40, before: nil, includeHidden: model.showHiddenSessions)
            guard !Task.isCancelled, model.space == space else { return }
            pendingReviewGoals = goals.filter { $0.status == .awaitingReview }.count
        } catch {
            guard !Task.isCancelled, model.space == space else { return }
            pendingReviewGoals = 0
        }
    }

    static func recoveryHelpKey(_ state: DaemonRunState) -> String {
        guard case .recoveryRequired(let reason) = state else { return "product.recovery.help" }
        if reason == DaemonRunRecord.recoveryReason(for: SessionServiceError.staleAfterRestore) { return "product.recovery.restored" }
        if reason == DaemonRunRecord.recoveryReason(for: DaemonCommitError.missingTarget) { return "product.recovery.missing" }
        if reason == DaemonRunRecord.recoveryReason(for: ProductTaskHistoryError.identityConflict) { return "product.recovery.identity" }
        if reason == DaemonRunRecord.recoveryReason(for: DaemonCommitError.incompleteCheckpoint) { return "product.recovery.incomplete" }
        return "product.recovery.help"
    }

    private func recoveryRow(_ located: LocatedDaemonRecord) -> some View {
        let record = located.record
        return VStack(alignment: .leading, spacing: 8) {
            if record.state == .committing {
                Label(L.string("product.recovery.committing"), systemImage: "clock.arrow.circlepath")
            } else {
                Label(L.string("product.task.recoveryRequired"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(L.string(Self.recoveryHelpKey(record.state))).font(.caption)
            }
            ForEach(unresolved[record.id] ?? [], id: \.operationID) { operation in Text(operation.toolName).font(.caption) }
            HStack {
                Button(L.string("product.task.open")) {
                    guard record.space == model.space, spaceScope.selectedSpace == record.space else { return }
                    ProductRoute.open(space: record.space, page: "chat", sessionID: record.sessionId,
                        messageID: record.assistantMessageId)
                    dismiss()
                }
                if case .recoveryRequired = record.state {
                    Button(L.string("product.recovery.records")) {
                        guard record.space == model.space, spaceScope.selectedSpace == record.space else { return }
                        openRecoveryJournalCopy(located)
                    }
                    Button(L.string("product.recovery.abandon"), role: .destructive) {
                        guard record.space == model.space, spaceScope.selectedSpace == record.space else { return }
                        abandoning = located
                    }
                }
            }.controlSize(.small)
        }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func quarantinedRow(_ evidence: DaemonHandoffStore.QuarantinedEvidence) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L.string("product.recovery.quarantined.title"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            if let sessionID = evidence.sessionID, let session = model.session(id: sessionID) {
                Text(session.title.isEmpty ? L.string("chat.new") : session.title).font(.headline).lineLimit(2)
            } else if evidence.sessionID == nil {
                Text(L.string("product.recovery.quarantined.unknown")).font(.caption).foregroundStyle(.secondary)
            }
            Text(L.string("product.recovery.quarantined.help")).font(.caption)
            HStack {
                if let sessionID = evidence.sessionID, evidence.space == model.space {
                    Button(L.string("product.task.open")) {
                        guard evidence.space == model.space,
                              spaceScope.selectedSpace == model.space else { return }
                        ProductRoute.open(space: model.space, page: "chat", sessionID: sessionID,
                            messageID: evidence.assistantMessageID)
                        dismiss()
                    }
                }
                if evidence.origin == .space(model.space) {
                    Button(L.string("product.recovery.records")) {
                        guard evidence.space == model.space,
                              evidence.origin == .space(model.space),
                              spaceScope.selectedSpace == model.space else { return }
                        openEvidenceCopy(evidence, in: model.space)
                    }
                }
                Button(L.string("product.recovery.abandon"), role: .destructive) {
                    guard evidence.space == model.space,
                          spaceScope.selectedSpace == model.space else { return }
                    abandoningEvidence = evidence
                }
            }.controlSize(.small)
        }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Finder only receives a private snapshot. The Core store reopens the
    /// original through pinned directories and checks the scanned fingerprint.
    private func openEvidenceCopy(_ evidence: DaemonHandoffStore.QuarantinedEvidence,
                                  in requestedSpace: AppSpace?) {
        let displayedSpace = model.space
        guard spaceScope.selectedSpace == displayedSpace,
              requestedSpace == nil || requestedSpace == displayedSpace else { return }
        let store = handoffStore
        Task {
            let copy = await Task.detached(priority: .userInitiated) {
                store.inspectionCopy(of: evidence, in: requestedSpace)
            }.value
            guard model.space == displayedSpace, spaceScope.selectedSpace == displayedSpace else { return }
            if let copy {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
            } else {
                await load(reset: true)
                guard model.space == displayedSpace,
                      spaceScope.selectedSpace == displayedSpace else { return }
                errorText = L.string("product.recovery.inspect_failed")
            }
        }
    }

    private func openRecoveryJournalCopy(_ located: LocatedDaemonRecord) {
        let displayedSpace = model.space
        guard located.record.space == displayedSpace,
              spaceScope.selectedSpace == displayedSpace else { return }
        let store = handoffStore
        Task {
            let copy = await Task.detached(priority: .userInitiated) {
                store.inspectionCopy(of: located, in: displayedSpace)
            }.value
            guard model.space == displayedSpace, spaceScope.selectedSpace == displayedSpace else { return }
            if let copy {
                NSWorkspace.shared.activateFileViewerSelecting([copy])
            } else {
                await load(reset: true)
                guard model.space == displayedSpace,
                      spaceScope.selectedSpace == displayedSpace else { return }
                errorText = L.string("product.recovery.inspect_failed")
            }
        }
    }

    private func scopedEvidenceRow(_ evidence: DaemonHandoffStore.QuarantinedEvidence) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L.string("product.recovery.scoped.title"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(L.string("product.recovery.scoped.help")).font(.caption)
            HStack {
                Button(L.string("product.recovery.records")) {
                    guard evidence.origin == .space(model.space),
                          spaceScope.selectedSpace == model.space else { return }
                    inspectingScopedEvidence = evidence
                }
                Button(L.string("product.recovery.abandon"), role: .destructive) {
                    guard evidence.origin == .space(model.space),
                          spaceScope.selectedSpace == model.space else { return }
                    abandoningScopedEvidence = evidence
                }
            }.controlSize(.small)
        }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func duplicateEvidenceRow(_ id: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L.string("product.recovery.duplicate"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            // At least one duplicate may live in the shared legacy root.
            // Opening that directory from a space page would reveal other
            // spaces' old files, so this row is review-only.
        }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// 非模态任务中心独立窗口协调器：允许用户将任务中心（含多智体协作 DAG、Diff 与回滚、目标列表）
/// 与主窗口对话/文件/笔记并排打开对照，切换空间时自动关闭旧空间窗口以严守空间隔离。
@MainActor
final class TaskCenterWindowCoordinator: NSObject, NSWindowDelegate {
    static let shared = TaskCenterWindowCoordinator()
    static let windowIdentifier = NSUserInterfaceItemIdentifier("agroom.task-center")

    private var window: NSWindow?
    private var hostedSpace: AppSpace?

    private override init() {
        super.init()
    }

    func open(presentation: SearchTaskPresentation, model: ChatViewModel) {
        if let existing = window, hostedSpace != presentation.space {
            existing.close()
            window = nil
            hostedSpace = nil
        }

        let languageManager = LanguageManager.shared
        let rootView = TaskCenterPanel(
            model: model,
            initialJobID: presentation.jobID,
            initialTab: presentation.initialTab,
            initialGroup: presentation.initialGroup,
            initialTeamTaskID: presentation.initialTeamTaskID,
            openDiscussions: presentation.openDiscussions,
            initialDiscussionSeed: presentation.initialDiscussionSeed,
            isWindowHosted: true,
            onClose: { [weak self] in self?.close() }
        )
        .id("\(presentation.space.rawValue):\(presentation.id.uuidString):\(languageManager.version)")
        .frame(minWidth: 840, minHeight: 560)
        .tint(presentation.space.tint)
        .environment(languageManager)
        .environment(\.locale, Locale(identifier: languageManager.activeLanguageCode))
        .environment(\.layoutDirection, languageManager.layoutDirection)

        let title = "\(L.string("product.tasks")) · \(L.string(presentation.space.nameKey))"

        if let existing = window {
            existing.title = title
            existing.contentView = NSHostingView(rootView: rootView)
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            hostedSpace = presentation.space
            return
        }

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.identifier = Self.windowIdentifier
        newWindow.title = title
        newWindow.minSize = NSSize(width: 840, height: 560)
        newWindow.isReleasedWhenClosed = false
        newWindow.tabbingMode = .disallowed
        newWindow.delegate = self
        newWindow.contentView = NSHostingView(rootView: rootView)
        newWindow.center()
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = newWindow
        hostedSpace = presentation.space
    }

    func close() {
        window?.close()
        window = nil
        hostedSpace = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        window = nil
        hostedSpace = nil
    }
}
