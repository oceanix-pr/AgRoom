import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatView {

    // MARK: - Right Panel（轨迹 / 浏览器 双页签）

    /// 当前实际展示的页签：当前页签内容为空时落到另一个有内容的页签；
    /// 都为空返回 nil（固定栏显示空态，不因内容为空整栏消失）
    private var effectiveRightTab: RightPanelTab? {
        viewModel.availableRightTabs.contains(viewModel.rightTab) ? viewModel.rightTab : viewModel.availableRightTabs.first
    }

    var rightPanel: some View {
        VStack(spacing: 0) {
            rightPanelTabBar
            Divider()

            if let interactions = viewModel.activeRun?.interactions {
                ComputerPreviewView(preview: interactions.preview, run: interactions.run, context: interactions)
            }
            if effectiveRightTab == .trace {
                tracePanelContent
            } else if effectiveRightTab == .collaboration {
                ChatCollaborationPanel(model: viewModel) { editNextArrangement() }
                    .id(viewModel.activeSessionId)
            } else if effectiveRightTab == .references, let report = viewModel.liveContextReport {
                ScrollView {
                    RequestContextView(report: report, messages: activeSession?.messages ?? [], onQuote: { text in
                        viewModel.inputText += "\n\n" + L.string("product.context.quote.prefix") + "\n" + text
                        isComposerFocused = true
                    }, onQuoteReference: { reference in
                        viewModel.addReferences([reference])
                        isComposerFocused = true
                    }, onSummarize: (viewModel.isSummarizing || viewModel.hasUnfinishedTurnHere) ? nil : {
                        showSummaryConfirmation = true
                    }, onOpenMemory: {
                        ProductRoute.open(space: viewModel.space, page: "memory")
                    }, onDisableMemory: { content in
                        guard spaceScope.isCurrent, spaceScope.space == viewModel.space,
                              let service = spaceScope.makeMemoryService() else { return false }
                        do {
                            let all = try await service.getAll()
                            let matches = all.filter { $0.isEnabled && $0.content.trimmingCharacters(in: .whitespacesAndNewlines) == content.trimmingCharacters(in: .whitespacesAndNewlines) }
                            guard !matches.isEmpty else { return false }
                            for item in matches {
                                try await service.setEnabled(id: item.id, enabled: false)
                            }
                            return true
                        } catch {
                            return false
                        }
                    }).padding(12)
                }
            } else if effectiveRightTab == .browser {
                ChatBrowserPanel(viewModel: viewModel)
            } else {
                rightPanelEmptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(item: $detailEntry) { context in
            TraceDetailSheet(entry: context.entry, index: context.index,
                agentDisplayName: { viewModel.agentDisplayName(forToolName: $0) })
        }
    }

    /// 固定栏内容为空时的空态：面板保持存在，同时提供高频直达入口。
    private var rightPanelEmptyState: some View {
        ContentUnavailableView {
            Label(L.string("chat.panel.empty.title"), systemImage: "sidebar.right")
        } description: {
            Text(L.string("chat.panel.empty.desc"))
        } actions: {
            VStack(spacing: 8) {
                Button {
                    viewModel.openBrowserTab()
                } label: {
                    Label(L.string("chat.browser.open"), systemImage: "globe")
                }
                .buttonStyle(.bordered)
                Button {
                    editNextArrangement()
                } label: {
                    Label(L.string("chat.arrange.configure"), systemImage: "person.3")
                }
                .buttonStyle(.bordered)
                .disabled(viewModel.isComposingGoal || viewModel.activeSkillGenerationOffer != nil)
                if let workspace = activeWorkspace {
                    Button {
                        workspaceForProject = workspace
                    } label: {
                        Label(L.string("workspace.settings.title"), systemImage: "folder.badge.gear")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 页签栏：轨迹/浏览器页签（各带独立关闭按钮）+ 打开浏览器 + 固定/取消固定 + 关闭面板
    private var rightPanelTabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 4) {
                if viewModel.availableRightTabs.contains(.trace) {
                    rightTabChip(.trace, title: L.format("chat.trace.tab", viewModel.liveTrace.count))
                }
                if viewModel.showCollaborationTab {
                    rightTabChip(.collaboration, title: L.string("nav.team"))
                } else {
                    Button { viewModel.openPanel(tab: .collaboration) } label: {
                        Image(systemName: "person.3")
                            .meetIcon(.control)
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .help(L.string("nav.team"))
                    .accessibilityLabel(L.string("nav.team"))
                }
                if viewModel.availableRightTabs.contains(.references) {
                    rightTabChip(.references, title: L.string("chat.panel.references"))
                }
                if viewModel.showBrowserPanel {
                // 页签标题联动网页标题（加载后显示页面名，空则回退“浏览器”）
                let pageTitle = browserService.activeTab?.title ?? ""
                rightTabChip(.browser, title: pageTitle.isEmpty ? L.string("chat.browser.tab") : pageTitle)
                }
              }.fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 0)

            if viewModel.isRunningHere {
                ProgressView()
                    .controlSize(.mini)
            }

            // 从轨迹区打开浏览器（对话过程中需要浏览器时的入口）
            if effectiveRightTab != .browser {
                Button(action: { viewModel.openBrowserTab() }) {
                    Image(systemName: "globe")
                        .meetIcon(.control)
                }
                .buttonStyle(IconActionButtonStyle())
                .help(L.string("chat.browser.open"))
                .accessibilityLabel(L.string("chat.browser.open"))
            }

            // 固定 / 取消固定：用户主动改变三栏宽度的唯一入口
            if viewModel.rightPanelMode == .docked {
                Button(action: { viewModel.undockRightPanel() }) {
                    Image(systemName: "rectangle.portrait.on.rectangle.portrait")
                        .meetIcon(.control)
                }
                .buttonStyle(IconActionButtonStyle())
                .help(L.string("chat.panel.undock"))
                .accessibilityLabel(L.string("chat.panel.undock"))
            } else {
                Button(action: { viewModel.dockRightPanel() }) {
                    Image(systemName: "sidebar.right")
                        .meetIcon(.control)
                }
                .buttonStyle(IconActionButtonStyle())
                .help(L.string("chat.panel.dock"))
                .accessibilityLabel(L.string("chat.panel.dock"))
            }

            // 关闭整个面板（内容态保留，入口可再次打开）
            Button(action: { viewModel.closeRightPanel() }) {
                Image(systemName: "xmark")
                    .meetIcon(.micro, weight: .semibold)
            }
            .buttonStyle(IconActionButtonStyle())
            .help(L.string("common.close"))
            .accessibilityLabel(L.string("common.close"))
        }
        .padding(.horizontal, 12)
        // 标题栏统一高度（与会话列表/对话区标题栏一致）
        .columnHeader()
    }

    /// 页签按钮：与左侧检查器按钮（`IconActionButtonStyle`）统一 28pt 高度、6pt 连续圆角、字号及悬停/选中态。
    @ViewBuilder
    private func rightTabChip(_ tab: RightPanelTab, title: String) -> some View {
        let isActive = effectiveRightTab == tab
        if tab == .browser {
            RightPanelClosableTabChip(
                title: title,
                isActive: isActive,
                onSelect: { viewModel.rightTab = tab },
                onClose: { viewModel.closeRightTab(tab) }
            )
        } else {
            Button(action: { viewModel.rightTab = tab }) {
                Text(title)
                    .font(MeetTypography.secondary.monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(ToolbarActionButtonStyle(horizontalPadding: 8, isActive: isActive))
        }
    }

    // MARK: - Trace Panel Content

    /// 工具执行轨迹页签内容：整合执行步骤与本轮可用工具目录，避免右栏页签过载。
    private var tracePanelContent: some View {
        ChatTracePanelBody(
            trace: viewModel.liveTrace,
            report: viewModel.liveContextReport,
            localizedToolName: { name in
                Self.localizedToolName(name, agentDisplayName: { viewModel.agentDisplayName(forToolName: $0) })
            },
            onSelectTrace: { index, entry in
                detailEntry = TraceDetailContext(entry: entry, index: index)
            },
            rowView: { index, entry in
                traceRow(index: index, entry: entry)
            }
        )
    }

    private func traceRow(index: Int, entry: DispatcherTraceEntry) -> some View {
        Button(action: { detailEntry = TraceDetailContext(entry: entry, index: index) }) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .meetIcon(.micro, weight: .regular)
                    .foregroundColor(entry.succeeded ? .green : .red)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("\(index + 1). \(Self.localizedToolName(entry.toolName, agentDisplayName: { viewModel.agentDisplayName(forToolName: $0) }))")
                            .font(MeetTypography.control.weight(.medium))
                        Text(String(format: "%.2fs", entry.duration))
                            .font(MeetTypography.secondary.monospaced())
                            .foregroundColor(.secondary)
                    }
                    if !entry.argumentsPreview.isEmpty {
                        Text("→ \(entry.argumentsPreview)")
                            .font(MeetTypography.secondary.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    if !entry.resultPreview.isEmpty {
                        Text("← \(entry.localizedResultPreview)")
                            .font(MeetTypography.secondary.monospaced())
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                // web_fetch 轨迹：一键在浏览器页签中打开该网页
                if entry.toolName == "web_fetch" {
                    Button(action: { viewModel.openBrowserTab(url: Self.webFetchURL(from: entry)) }) {
                        Image(systemName: "globe")
                            .meetIcon(.inline)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("chat.browser.open_url"))
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            // 悬停行高亮 + 失败行左侧红条（扫视即可定位问题步骤）
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(hoveredTraceIndex == index ? Color.primary.opacity(0.05) : Color.clear)
            )
            .overlay(alignment: .leading) {
                if !entry.succeeded {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.red.opacity(0.7))
                        .frame(width: 2.5)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredTraceIndex = hovering ? index : nil
        }
        .help(L.string("chat.trace.detail.hint"))
    }

    /// 从 web_fetch 轨迹参数中提取 URL（参数为 JSON 文本，如 {"url":"https://..."}）
    static func webFetchURL(from entry: DispatcherTraceEntry) -> String? {
        guard let data = entry.argumentsDisplay.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = object["url"] as? String, !url.isEmpty else {
            return nil
        }
        return url
    }

    // MARK: - Tool Name Localization

    /// 工具名本地化显示：固定工具查表；智体工具（agent_xxx）转「智体 · 昵称/名称」；
    /// 其余（未来新增/未知）回退原始标识符
    /// - Parameter agentDisplayName: 智体工具名 → 显示名（昵称优先）。
    ///   未注入或未命中时回退工具名里的 ASCII slug
    static func localizedToolName(
        _ name: String,
        agentDisplayName: ((String) -> String?)? = nil
    ) -> String {
        if name.hasPrefix("agent_") {
            return L.format("chat.trace.agent_format", agentDisplayText(name, displayName: agentDisplayName))
        }
        let key = "tool.\(name)"
        let localized = L.string(key)
        // L.string 对缺失键回退键名本身；键名等于原文说明未配置，回退原始工具名
        return localized == key ? name : localized
    }

    /// 智体工具名的基础部分（去掉子代理内层工具后缀）：
    /// 轨迹里的智体调用有两种拼接形式——进度转发 `agent_x > skill_load`、
    /// 挂起链 `agent_x → skill_load`；基础名用于查昵称，后缀保留在显示文本里
    static func agentToolBaseName(_ name: String) -> String? {
        guard name.hasPrefix("agent_") else { return nil }
        for separator in [" > ", " → "] {
            if let range = name.range(of: separator) {
                return String(name[..<range.lowerBound])
            }
        }
        return name
    }

    /// 智体工具的展示文本：昵称优先（无昵称回退名称），保留内层工具后缀。
    /// 名称也缺失时回退工具名里的 slug，保证旧数据与已删除智体仍有可读文本
    static func agentDisplayText(
        _ name: String,
        displayName: ((String) -> String?)? = nil
    ) -> String {
        guard let base = agentToolBaseName(name) else { return name }
        let suffix = String(name.dropFirst(base.count))
        if let raw = displayName?(base) {
            let display = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !display.isEmpty { return display + suffix }
        }
        let slug = String(base.dropFirst("agent_".count))
            .replacingOccurrences(of: "_", with: " ")
        return slug + suffix
    }
}

/// 带关闭按钮的右侧面板页签（浏览器页签），与 `IconActionButtonStyle` / `ToolbarActionButtonStyle` 保持完全一致的视觉规范。
private struct RightPanelClosableTabChip: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                Text(title)
                    .font(MeetTypography.secondary.monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isActive ? Color.accentColor : (isHovered ? Color.primary : Color.secondary))
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .meetIcon(.micro, weight: .semibold)
            }
            .buttonStyle(IconActionButtonStyle(.compact))
            .help(L.string("chat.browser.close_tab"))
            .accessibilityLabel(L.string("chat.browser.close_tab"))
        }
        .padding(.leading, 8)
        .padding(.trailing, 3)
        .frame(minHeight: MeetLayout.rowActionSize)
        .background(
            RoundedRectangle(cornerRadius: MeetIcon.HitTarget.standard.cornerRadius, style: .continuous)
                .fill(backgroundColor)
        )
        .contentShape(RoundedRectangle(cornerRadius: MeetIcon.HitTarget.standard.cornerRadius, style: .continuous))
        .onHover { isHovered = $0 }
    }

    private var backgroundColor: Color {
        if isActive { return Color.accentColor.opacity(0.14) }
        if isHovered { return Color.primary.opacity(0.07) }
        return .clear
    }
}

private struct ChatTracePanelBody<RowView: View>: View {
    let trace: [DispatcherTraceEntry]
    let report: RequestContextReport?
    let localizedToolName: (String) -> String
    let onSelectTrace: (Int, DispatcherTraceEntry) -> Void
    @ViewBuilder let rowView: (Int, DispatcherTraceEntry) -> RowView

    private enum TraceSubtab: String, CaseIterable { case steps, tools }
    @State private var subtab: TraceSubtab = .steps
    @State private var showOnlyFailed = false
    @State private var copiedSummary = false

    private var availableToolsCount: Int {
        guard let report else { return 0 }
        return Set((report.availableToolNames ?? report.toolNames) + (report.mcpToolNames ?? [])).count
    }

    private var failedCount: Int {
        trace.filter { !$0.succeeded }.count
    }

    private var displayedEntries: [(offset: Int, element: DispatcherTraceEntry)] {
        let all = Array(trace.enumerated())
        if showOnlyFailed && failedCount > 0 {
            return all.filter { !$0.element.succeeded }
        }
        return all
    }

    var body: some View {
        VStack(spacing: 0) {
            if report != nil {
                HStack(spacing: 8) {
                    Picker("", selection: $subtab) {
                        Text(L.format("chat.trace.subtab.steps", trace.count)).tag(TraceSubtab.steps)
                        Text(L.format("chat.trace.subtab.tools", availableToolsCount)).tag(TraceSubtab.tools)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }

            if subtab == .tools, let report {
                RequestToolsView(report: report, trace: trace, onSelect: onSelectTrace)
            } else {
                if !trace.isEmpty {
                    HStack(spacing: 8) {
                        if failedCount > 0 {
                            Button {
                                showOnlyFailed.toggle()
                            } label: {
                                Label(
                                    L.format("chat.trace.only_failed", failedCount),
                                    systemImage: showOnlyFailed ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                                )
                                .font(.caption)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule().fill(showOnlyFailed ? Color.red.opacity(0.14) : Color.secondary.opacity(0.08))
                                )
                                .foregroundStyle(showOnlyFailed ? Color.red : Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 4)
                        Button {
                            copyTraceSummary()
                        } label: {
                            Label(
                                L.string(copiedSummary ? "audio.action.copied" : "chat.trace.copy_summary"),
                                systemImage: copiedSummary ? "checkmark" : "doc.on.doc"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    Divider()
                }

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if trace.isEmpty {
                                Text(L.string("chat.trace.empty")).font(.callout).foregroundStyle(.secondary)
                            }
                            ForEach(displayedEntries, id: \.offset) { item in
                                rowView(item.offset, item.element)
                                    .id(item.offset)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: trace.count) { _, _ in
                        if let last = displayedEntries.last?.offset {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .onChange(of: report == nil) { _, isNil in
            if isNil && subtab == .tools { subtab = .steps }
        }
        .onChange(of: failedCount) { _, count in
            if count == 0 && showOnlyFailed {
                showOnlyFailed = false
            }
        }
    }

    private func copyTraceSummary() {
        let lines = trace.enumerated().map { index, entry -> String in
            let status = entry.succeeded ? "OK" : "FAILED"
            let name = localizedToolName(entry.toolName)
            let duration = String(format: "%.2fs", entry.duration)
            var parts = ["\(index + 1). [\(status)] \(name) (\(duration))"]
            if !entry.argumentsPreview.isEmpty {
                parts.append("   args: \(entry.argumentsPreview)")
            }
            if !entry.resultPreview.isEmpty {
                parts.append("   result: \(entry.resultPreview)")
            }
            return parts.joined(separator: "\n")
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copiedSummary = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            copiedSummary = false
        }
    }
}
