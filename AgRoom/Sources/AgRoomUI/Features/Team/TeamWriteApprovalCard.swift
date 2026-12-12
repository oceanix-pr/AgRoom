import SwiftUI
import AgRoomCore

/// 统一团队文件写入审批卡：对话焦点区与协作任务板审批收件箱共用同一套视觉与信息结构。
/// 保留逐文件显式审批边界，同时补齐风险徽章、子任务归属、行级增删统计、短 Diff 自动展开与超时预警。
struct TeamWriteApprovalCard: View {
    let request: TeamApprovalRequest
    var allRequests: [TeamApprovalRequest] = []
    var selectedIndex: Int = 0
    var onSelectIndex: ((Int) -> Void)? = nil
    var sourceSessionTitle: String? = nil
    var isOtherSession: Bool = false
    var onJumpToSession: (() -> Void)? = nil
    var onViewAll: (() -> Void)? = nil
    let onDecision: (Bool) -> Void

    @State private var showDiff = false
    @State private var now = Date()

    private var diffText: String? {
        request.oldContent.flatMap { FileChangePreviewBuilder.textDiff(old: $0, new: request.newContent) }
    }

    private var lineDelta: (added: Int, removed: Int)? {
        diffText.map(Self.diffLineCounts)
    }

    private var remainingSeconds: TimeInterval {
        request.expiresAt.timeIntervalSince(now)
    }

    private var isExpiringSoon: Bool {
        remainingSeconds > 0 && remainingSeconds <= 90
    }

    private var shouldAutoExpandDiff: Bool {
        if let diffText, !diffText.isEmpty {
            return diffText.split(separator: "\n", omittingEmptySubsequences: false).count <= 32
        }
        return request.newContent.split(separator: "\n", omittingEmptySubsequences: false).count <= 28
    }

    /// 多条待审批请求的总览增删统计（不绕过逐文件审批，仅让用户在审阅单文件时了解整批变更体量）。
    private var aggregateQueueDelta: (added: Int, removed: Int)? {
        guard allRequests.count > 1 else { return nil }
        var totalAdded = 0
        var totalRemoved = 0
        var counted = false
        for item in allRequests {
            let summary = FileChangePreviewBuilder.textDiffSummary(old: item.oldContent, new: item.newContent)
            if let a = summary.added { totalAdded += a; counted = true }
            if let r = summary.removed { totalRemoved += r; counted = true }
        }
        return counted ? (totalAdded, totalRemoved) : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow
            riskBadgesRow
            if allRequests.count > 1, let onSelectIndex {
                pendingQueueStrip(onSelect: onSelectIndex)
            }
            metadataSection
            diffDisclosureSection
            decisionFooterRow
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill((isExpiringSoon ? Color.red : Color.orange).opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke((isExpiringSoon ? Color.red : Color.orange).opacity(0.38), lineWidth: 1)
        )
        .onAppear {
            showDiff = shouldAutoExpandDiff
            now = Date()
        }
        .onChange(of: request.id) { _, _ in
            showDiff = shouldAutoExpandDiff
            now = Date()
        }
        .task(id: request.id) {
            while !Task.isCancelled {
                now = Date()
                if request.expiresAt.timeIntervalSinceNow <= 0 { break }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Label(L.string("team.approval.chat.title"), systemImage: "person.3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isExpiringSoon ? .red : .orange)
            if allRequests.count > 1, let onSelectIndex {
                HStack(spacing: 4) {
                    Button {
                        onSelectIndex((selectedIndex - 1 + allRequests.count) % allRequests.count)
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    Text("\(selectedIndex + 1)/\(allRequests.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        onSelectIndex((selectedIndex + 1) % allRequests.count)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.1), in: Capsule())
                if let onViewAll {
                    Button(L.string("team.approval.view_all"), action: onViewAll)
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                if isExpiringSoon {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .meetIcon(.micro, weight: .regular)
                        .foregroundStyle(.red)
                }
                Text(Self.formattedCountdown(remainingSeconds))
                    .font(.caption2.monospacedDigit().weight(isExpiringSoon ? .semibold : .regular))
                    .foregroundStyle(isExpiringSoon ? .red : .secondary)
            }
            .help(L.string(isExpiringSoon ? "team.approval.expiring_soon" : "team.approval.countdown_help"))
        }
    }

    /// 统一审批卡底部决策区：与普通工具 ConfirmationCard 保持一致的「先看风险/摘要/Diff → 底部右下角决策」动线。
    private var decisionFooterRow: some View {
        HStack(spacing: 8) {
            if let total = aggregateQueueDelta {
                HStack(spacing: 4) {
                    Text(L.format("team.approval.queue_total", allRequests.count))
                        .foregroundStyle(.secondary)
                    if total.added > 0 {
                        Text("+\(total.added)").foregroundStyle(.green)
                    }
                    if total.removed > 0 {
                        Text("−\(total.removed)").foregroundStyle(.red)
                    }
                }
                .font(.caption2.monospacedDigit())
            }
            Spacer(minLength: 4)
            Button(L.string("team.approval.chat.deny"), role: .destructive) {
                onDecision(false)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(L.string("team.approval.chat.approve")) {
                onDecision(true)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    private var riskBadgesRow: some View {
        HStack(spacing: 6) {
            badge(icon: "pencil.line", text: L.string("permissions.badge.write"), tint: .orange)
            badge(icon: "arrow.uturn.backward.circle", text: L.string("team.approval.badge.rollbackable"), tint: .green)
            if !request.subtaskTitle.isEmpty {
                badge(icon: "person.crop.circle", text: request.subtaskTitle, tint: .secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func badge(icon: String, text: String, tint: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private func pendingQueueStrip(onSelect: @escaping (Int) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(allRequests.enumerated()), id: \.element.id) { index, item in
                    let active = index == selectedIndex
                    let shortName = URL(fileURLWithPath: item.path).lastPathComponent
                    Button {
                        onSelect(index)
                    } label: {
                        Text("\(index + 1). \(shortName)")
                            .font(.caption2.monospaced().weight(active ? .semibold : .regular))
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(active ? Color.orange.opacity(0.22) : Color.secondary.opacity(0.09))
                            )
                            .foregroundStyle(active ? Color.primary : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(item.path)
                }
            }
        }
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(request.taskGoal)
                .font(.caption)
                .lineLimit(1)
            if isOtherSession, let onJumpToSession {
                HStack(spacing: 6) {
                    Label(
                        (sourceSessionTitle ?? "").isEmpty
                            ? L.string("team.approval.chat.other_session")
                            : L.format("team.approval.chat.from_session", sourceSessionTitle ?? ""),
                        systemImage: "arrow.uturn.right.circle"
                    )
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    Button(L.string("team.approval.chat.jump_session"), action: onJumpToSession)
                        .buttonStyle(.link)
                        .font(.caption2)
                }
            }
            HStack(spacing: 8) {
                Text(request.path)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let delta = lineDelta {
                    HStack(spacing: 4) {
                        if delta.added > 0 {
                            Text("+\(delta.added)").foregroundStyle(.green)
                        }
                        if delta.removed > 0 {
                            Text("-\(delta.removed)").foregroundStyle(.red)
                        }
                    }
                    .font(.caption2.monospacedDigit().weight(.semibold))
                } else if request.oldContent == nil {
                    Text(L.string("team.approvals.new_file"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private var diffDisclosureSection: some View {
        DisclosureGroup(L.string("team.approval.chat.view_content"), isExpanded: $showDiff) {
            VStack(alignment: .leading, spacing: 6) {
                if let diffText, !diffText.isEmpty {
                    ScrollView {
                        DiffTextView(diff: diffText)
                    }
                    .frame(maxHeight: 200)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    if request.oldContent != nil {
                        Text(L.string("team.approval.diff.unavailable"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L.string("team.approvals.new_file"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                    ScrollView {
                        Text(request.newContent)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                    }
                    .frame(maxHeight: 180)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(.top, 4)
        }
        .font(.caption)
    }

    static func diffLineCounts(_ diff: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+") && !line.hasPrefix("+++") { added += 1 }
            else if line.hasPrefix("-") && !line.hasPrefix("---") { removed += 1 }
        }
        return (added, removed)
    }

    static func formattedCountdown(_ remaining: TimeInterval) -> String {
        let clamped = max(0, Int(remaining.rounded(.up)))
        let minutes = clamped / 60
        let seconds = clamped % 60
        return String(format: "%d:%02d", minutes, seconds)
    }
}
