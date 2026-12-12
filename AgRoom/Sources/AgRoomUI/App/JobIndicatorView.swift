import SwiftUI
import AgRoomCore

/// The indicator always opens the same task center, including conversations waiting for input.
struct JobIndicatorView: View {
    private var spaceScope: SpaceScope { model.spaceScope }
    @Bindable var model: ChatViewModel
    @State private var jobs: [BackgroundJob] = []
    @State private var showingTasks = false
    @State private var clearedFailureIDs: Set<String> = []
    @State private var historyRevision = 0
    @State private var pendingTeamApprovals = 0

    private struct FailureLookup: Equatable {
        let ids: Set<String>
        let revision: Int
    }

    private var scopedJobs: [BackgroundJob] { jobs.filter { $0.space == model.space } }
    private var activeCount: Int {
        scopedJobs.filter(\.isActive).count + model.sessions.filter { model.isSessionRunning($0.id) }.count
    }
    private var failedRunIDs: Set<String> {
        var ids = Set(scopedJobs.filter { $0.state == .failed }.map { "job:" + $0.id.uuidString })
        for session in model.sessions {
            guard let last = session.messages.last, last.role == .error else { continue }
            ids.insert("chat:" + ProductTaskRunStore.displayedRunID(for: last, in: session.id).uuidString)
        }
        return ids
    }
    private var pendingChatAttentionCount: Int {
        model.sessions.filter { $0.pendingConfirmation != nil || $0.pendingQuestion != nil }.count
    }

    enum IndicatorDisplay: Equatable {
        case activeAndAttention(active: Int, attention: Int)
        case activeOnly(Int)
        case attentionOnly(Int)
        case idle
    }

    static func indicatorDisplay(activeCount: Int, attentionCount: Int) -> IndicatorDisplay {
        if activeCount > 0 && attentionCount > 0 {
            return .activeAndAttention(active: activeCount, attention: attentionCount)
        }
        if activeCount > 0 {
            return .activeOnly(activeCount)
        }
        if attentionCount > 0 {
            return .attentionOnly(attentionCount)
        }
        return .idle
    }

    /// 根据当前空间最高优先级的待处理/运行状态决定点击任务指示器后的直达落点，避免用户再手动切页签或筛「需关注」。
    static func initialDestination(
        pendingTeamApprovals: Int,
        otherAttentionCount: Int,
        activeCount: Int
    ) -> (tab: TaskCenterPanel.CenterTab, group: ProductTaskGroup?) {
        if pendingTeamApprovals > 0 && otherAttentionCount == 0 {
            return (.collaboration, nil)
        }
        if pendingTeamApprovals + otherAttentionCount > 0 {
            return (.tasks, .attention)
        }
        if activeCount > 0 {
            return (.tasks, .active)
        }
        return (.tasks, nil)
    }

    var body: some View {
        let failures = failedRunIDs
        let unacknowledgedFailureCount = failures.subtracting(clearedFailureIDs).count
        let recoveryCount = (DaemonSupervisor.shared.recoverySessionIds[model.space] ?? []).count
        let awaitingSaveCount = scopedJobs.filter { $0.state == .awaitingSave }.count
        let otherAttentionCount = pendingChatAttentionCount + recoveryCount + awaitingSaveCount + unacknowledgedFailureCount
        let attentionCount = otherAttentionCount + pendingTeamApprovals
        let needsAttention = attentionCount > 0
        let destination = Self.initialDestination(
            pendingTeamApprovals: pendingTeamApprovals,
            otherAttentionCount: otherAttentionCount,
            activeCount: activeCount
        )
        let display = Self.indicatorDisplay(activeCount: activeCount, attentionCount: attentionCount)
        return Button { showingTasks = true } label: {
            HStack(spacing: 4) {
                switch display {
                case .activeAndAttention(let active, let attention):
                    ProgressView().controlSize(.mini)
                    Text("\(active)").font(.caption.monospacedDigit())
                    Text("·").font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(L.format("jobs.indicator.attention", attention))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                case .activeOnly(let active):
                    ProgressView().controlSize(.mini)
                    Text("\(active)").font(.caption.monospacedDigit())
                case .attentionOnly(let attention):
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(L.format("jobs.indicator.attention", attention))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                case .idle:
                    Image(systemName: "checklist")
                        .accessibilityLabel(L.string("product.tasks"))
                }
            }
            .foregroundStyle(needsAttention ? .orange : .primary)
        }
        .help(L.string("product.tasks"))
        .sheet(isPresented: $showingTasks) {
            TaskCenterPanel(
                model: model,
                initialTab: destination.tab,
                initialGroup: destination.group
            ).id(model.space)
        }
        .task { for await snapshot in JobCenter.shared.stream(space: model.space) { jobs = snapshot } }
        .task(id: model.space) {
            let space = model.space
            pendingTeamApprovals = 0
            for await count in await TeamApprovalCenter.shared.counts(space: space.rawValue) {
                guard !Task.isCancelled, model.space == space else { break }
                pendingTeamApprovals = count
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ProductTaskCenterStore.didChange)) { _ in historyRevision &+= 1 }
        .task(id: FailureLookup(ids: failures, revision: historyRevision)) {
            guard !failures.isEmpty, let store = spaceScope.makeTaskCenterStore() else {
                clearedFailureIDs = []
                return
            }
            let cleared = (try? await store.clearedHistoryIDs(among: failures)) ?? []
            if !Task.isCancelled { clearedFailureIDs = cleared }
        }
    }
}
