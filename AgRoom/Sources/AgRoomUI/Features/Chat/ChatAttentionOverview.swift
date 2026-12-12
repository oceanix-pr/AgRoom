import SwiftUI
import AgRoomCore

/// 对话空态下的本空间「待处理与快捷起点」工作台：
/// 只读取当前空间实时状态，不缓存任何空间服务，不跨越双空间边界。
struct ChatAttentionOverview: View {
    let spaceScope: SpaceScope
    let teamApprovalCount: Int
    var workspaceName: String? = nil
    var workspaceFolderCount: Int = 1
    var isWorkspaceBroken: Bool = false
    var projectSummary: String? = nil
    var quickPrompts: [String] = []
    var showFirstTaskGuidance: Bool = false
    var showMissingModelBanner: Bool = false
    var onAddModel: (() -> Void)? = nil
    var onStartFirstTask: (() -> Void)? = nil
    var onSelectPrompt: ((String) -> Void)? = nil
    var onOpenWorkspaceSettings: (() -> Void)? = nil
    var onOpenArrangement: (() -> Void)? = nil

    @State private var openNoteTodoCount = 0
    @State private var enabledMemoryCount = 0
    @State private var hasLoadedAttention = false

    private var space: AppSpace { spaceScope.space }
    private var hasScheduledUnsaved: Bool { ScheduledTaskCenter.shared.hasUnsavedResults(in: space) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if showMissingModelBanner, let onAddModel {
                    missingModelCard(action: onAddModel)
                }
                if showFirstTaskGuidance, let onStartFirstTask {
                    firstTaskCard(action: onStartFirstTask)
                }
                if teamApprovalCount > 0 || openNoteTodoCount > 0 || hasScheduledUnsaved {
                    attentionSection
                }
                if !quickPrompts.isEmpty, let onSelectPrompt {
                    quickPromptsSection(prompts: quickPrompts, onSelect: onSelectPrompt)
                }
                if !(showMissingModelBanner && onAddModel != nil) {
                    quickActionsSection
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 36)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: space) {
            await loadAttentionSummary()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 8) {
                SpaceIdentityTag(space: space)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(minHeight: 24)
                    .background(space.tint.opacity(0.10), in: Capsule())
                if let workspaceName, !workspaceName.isEmpty {
                    let contextLabel: String = {
                        var parts = [workspaceName]
                        if workspaceFolderCount > 1 {
                            parts.append(L.format("chat.overview.folders_count", workspaceFolderCount))
                        }
                        if let projectSummary, !projectSummary.isEmpty {
                            parts.append(projectSummary)
                        }
                        if enabledMemoryCount > 0 {
                            parts.append(L.format("chat.overview.memory_count", enabledMemoryCount))
                        }
                        return parts.joined(separator: " · ")
                    }()
                    let tint: Color = isWorkspaceBroken ? .orange : .secondary
                    if let onOpenWorkspaceSettings {
                        Button(action: onOpenWorkspaceSettings) {
                            HStack(spacing: 5) {
                                Image(systemName: isWorkspaceBroken ? "exclamationmark.triangle.fill" : "folder.badge.gear")
                                    .meetIcon(.inline, weight: .medium)
                                Text(contextLabel)
                                    .font(MeetTypography.secondary.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.right")
                                    .meetIcon(.micro)
                                    .opacity(0.6)
                            }
                            .foregroundStyle(tint)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(minHeight: 24)
                        }
                        .buttonStyle(OverviewContextPillStyle(tint: tint, isWarning: isWorkspaceBroken))
                        .help(L.string("workspace.settings.title"))
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: isWorkspaceBroken ? "exclamationmark.triangle.fill" : "folder")
                                .meetIcon(.inline, weight: .medium)
                            Text(contextLabel)
                                .font(MeetTypography.secondary.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(tint)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(minHeight: 24)
                        .background(tint.opacity(0.09), in: Capsule())
                    }
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(L.format("chat.empty.desc", L.dispatcherName()))
                    .font(MeetTypography.pageTitle)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L.string("chat.overview.subtitle"))
                    .font(MeetTypography.control)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sectionHeading(_ key: String) -> some View {
        Text(L.string(key))
            .font(MeetTypography.control.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private func iconBadge(
        _ systemName: String,
        tint: Color,
        size: CGFloat = 34,
        iconSize: CGFloat = 15,
        cornerRadius: CGFloat = 8
    ) -> some View {
        Image(systemName: systemName)
            .font(.system(size: iconSize, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func missingModelCard(action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            iconBadge("cpu.fill", tint: .orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(L.string("chat.model.missing.title"))
                    .font(MeetTypography.listTitle(weight: .semibold))
                Text(L.string("chat.model.missing.desc"))
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(L.string("chat.model.missing.action"), action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }

    private func firstTaskCard(action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            iconBadge("sparkles", tint: space.tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(L.string("product.setup.title"))
                    .font(MeetTypography.listTitle(weight: .semibold))
                Text(L.string("product.setup.description"))
                    .font(MeetTypography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(L.string("product.setup.begin"), action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(space.tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(space.tint.opacity(0.22), lineWidth: 1)
        )
    }

    private func quickPromptsSection(prompts: [String], onSelect: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("chat.overview.prompts")
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 10) {
                ForEach(Array(prompts.prefix(6)), id: \.self) { prompt in
                    Button {
                        onSelect(prompt)
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "text.bubble")
                                .meetIcon(.inline)
                                .foregroundStyle(space.tint)
                                .padding(.top, 2)
                            Text(prompt)
                                .font(MeetTypography.control)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .buttonStyle(InteractiveCardButtonStyle(cornerRadius: 10))
                    .help(L.string("product.prompts.use"))
                }
            }
        }
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("chat.overview.attention")
            VStack(spacing: 8) {
                if teamApprovalCount > 0 {
                    attentionRow(
                        icon: "person.3",
                        tint: .orange,
                        title: L.format("team.approval.chat.pending_count", teamApprovalCount),
                        actionTitle: L.string("nav.team")
                    ) {
                        ProductRoute.open(space: space, page: "team")
                    }
                }
                if hasScheduledUnsaved {
                    attentionRow(
                        icon: "calendar.badge.clock",
                        tint: .orange,
                        title: L.string("chat.overview.scheduled_pending"),
                        actionTitle: L.string("nav.scheduled")
                    ) {
                        ProductRoute.open(space: space, page: "scheduled")
                    }
                }
                if openNoteTodoCount > 0 {
                    attentionRow(
                        icon: "checklist",
                        tint: space.tint,
                        title: L.format("chat.overview.note_todos", openNoteTodoCount),
                        actionTitle: L.string("nav.notes")
                    ) {
                        ProductRoute.open(space: space, page: "notes")
                    }
                }
            }
        }
    }

    private func attentionRow(icon: String, tint: Color, title: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .center, spacing: 12) {
            iconBadge(icon, tint: tint, size: 28, iconSize: 13, cornerRadius: 7)
            Text(title)
                .font(MeetTypography.listTitle)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }

    private var quickActionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("chat.overview.quick_actions")
            EqualHeightGridLayout(columns: 2, horizontalSpacing: 12, verticalSpacing: 12) {
                quickCard(
                    icon: "person.3",
                    title: L.string("nav.team"),
                    subtitle: L.string("chat.overview.action.team")
                ) {
                    if let onOpenArrangement {
                        onOpenArrangement()
                    } else {
                        ProductRoute.open(space: space, page: "team")
                    }
                }
                quickCard(
                    icon: "square.grid.3x3",
                    title: L.string("nav.apps"),
                    subtitle: L.string("chat.overview.action.apps")
                ) {
                    ProductRoute.open(space: space, page: "apps")
                }
                quickCard(
                    icon: "magnifyingglass",
                    title: L.string("search.space.title"),
                    subtitle: L.string("chat.overview.action.search")
                ) {
                    AppNavigation.shared.perform(.search, space: space)
                }
                quickCard(
                    icon: "note.text",
                    title: L.string("nav.notes"),
                    subtitle: L.string("chat.overview.action.notes")
                ) {
                    ProductRoute.open(space: space, page: "notes")
                }
                quickCard(
                    icon: "checklist",
                    title: L.string("menu.task_center"),
                    subtitle: L.string("chat.overview.action.tasks")
                ) {
                    AppNavigation.shared.perform(.taskCenter, space: space)
                }
                quickCard(
                    icon: "bolt.horizontal.circle",
                    title: L.string("menu.quick_capture"),
                    subtitle: L.string("chat.overview.action.quick_capture")
                ) {
                    AppNavigation.shared.perform(.quickCapture, space: space)
                }
            }
        }
    }

    private func quickCard(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                iconBadge(icon, tint: space.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(MeetTypography.listTitle(weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(MeetTypography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .buttonStyle(InteractiveCardButtonStyle(cornerRadius: 12))
    }

    private func loadAttentionSummary() async {
        let originSpace = space
        let noteStore = spaceScope.makeNoteStore()
        let memoryService = spaceScope.makeMemoryService()
        let notes = (try? await noteStore?.list(search: "", archived: false, offset: 0)) ?? []
        let memories = (try? await memoryService?.getAll()) ?? []
        guard !Task.isCancelled, spaceScope.selectedSpace == originSpace else { return }
        openNoteTodoCount = notes.reduce(0) { sum, note in
            sum + note.todos.filter { !$0.completed }.count
        }
        enabledMemoryCount = memories.filter(\.isEnabled).count
        hasLoadedAttention = true
    }
}

private struct OverviewContextPillStyle: ButtonStyle {
    let tint: Color
    let isWarning: Bool

    func makeBody(configuration: Configuration) -> some View {
        OverviewContextPillBody(configuration: configuration, tint: tint, isWarning: isWarning)
    }

    private struct OverviewContextPillBody: View {
        let configuration: Configuration
        let tint: Color
        let isWarning: Bool
        @State private var isHovered = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            configuration.label
                .background(backgroundColor, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.25 : 0.75)
                        .allowsHitTesting(false)
                )
                .opacity(configuration.isPressed ? 0.78 : 1)
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
        }

        private var backgroundColor: Color {
            if configuration.isPressed { return tint.opacity(isWarning ? 0.22 : 0.16) }
            if isHovered { return tint.opacity(isWarning ? 0.18 : 0.13) }
            return tint.opacity(isWarning ? 0.14 : 0.09)
        }

        private var borderColor: Color {
            if isHovered { return tint.opacity(contrast == .increased ? 0.75 : 0.35) }
            return contrast == .increased ? tint.opacity(0.45) : .clear
        }
    }
}

/// 等宽等高网格布局：以所有卡片在当前列宽下的最大自然高度作为统一行高，
/// 确保跨行卡片在多语言、换行或大字模式下始终保持严格一致的高度与视觉节奏。
private struct EqualHeightGridLayout: Layout {
    var columns: Int = 2
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let cols = max(1, columns)
        let rows = (subviews.count + cols - 1) / cols
        let colWidth = columnWidth(for: proposal.width, columns: cols, subviews: subviews)
        let rowHeight = maxRowHeight(colWidth: colWidth, subviews: subviews)
        let totalWidth = colWidth * CGFloat(cols) + horizontalSpacing * CGFloat(cols - 1)
        let totalHeight = rowHeight * CGFloat(rows) + verticalSpacing * CGFloat(max(0, rows - 1))
        return CGSize(width: totalWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let cols = max(1, columns)
        let colWidth = columnWidth(for: bounds.width, columns: cols, subviews: subviews)
        let rowHeight = maxRowHeight(colWidth: colWidth, subviews: subviews)
        let cellProposal = ProposedViewSize(width: colWidth, height: rowHeight)
        for index in subviews.indices {
            let row = index / cols
            let col = index % cols
            let x = bounds.minX + CGFloat(col) * (colWidth + horizontalSpacing)
            let y = bounds.minY + CGFloat(row) * (rowHeight + verticalSpacing)
            subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: cellProposal)
        }
    }

    private func columnWidth(for proposedWidth: CGFloat?, columns: Int, subviews: Subviews) -> CGFloat {
        if let proposedWidth, proposedWidth.isFinite {
            return max(0, (proposedWidth - horizontalSpacing * CGFloat(columns - 1)) / CGFloat(columns))
        }
        return subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
    }

    private func maxRowHeight(colWidth: CGFloat, subviews: Subviews) -> CGFloat {
        let cellProposal = ProposedViewSize(width: colWidth, height: nil)
        return subviews.map { $0.sizeThatFits(cellProposal).height }.max() ?? 0
    }
}
