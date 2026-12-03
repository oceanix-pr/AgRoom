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

            if effectiveRightTab == .trace {
                tracePanelContent
            } else if effectiveRightTab == .references, let report = viewModel.liveContextReport {
                ScrollView {
                    RequestContextView(report: report, messages: activeSession?.messages ?? []) { text in
                        viewModel.inputText += "\n\n" + L.string("product.context.quote.prefix") + "\n" + text
                        isComposerFocused = true
                    }.padding(12)
                }
            } else if effectiveRightTab == .tools, let report = viewModel.liveContextReport {
                RequestToolsView(report: report, trace: viewModel.liveTrace) { index, entry in
                    detailEntry = TraceDetailContext(entry: entry, index: index)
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

    /// 固定栏内容为空时的空态：面板保持存在，不因内容为空整栏消失
    private var rightPanelEmptyState: some View {
        ContentUnavailableView(
            L.string("chat.panel.empty.title"),
            systemImage: "sidebar.right",
            description: Text(L.string("chat.panel.empty.desc"))
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 页签栏：轨迹/浏览器页签（各带独立关闭按钮）+ 打开浏览器 + 固定/取消固定 + 关闭面板
    private var rightPanelTabBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
              HStack(spacing: 6) {
                if viewModel.availableRightTabs.contains(.trace) {
                    rightTabChip(.trace, title: L.format("chat.trace.tab", viewModel.liveTrace.count))
                }
                if viewModel.availableRightTabs.contains(.references) {
                    rightTabChip(.references, title: L.string("chat.panel.references"))
                }
                if viewModel.availableRightTabs.contains(.tools) {
                    rightTabChip(.tools, title: L.string("chat.panel.tools"))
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
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(L.string("chat.browser.open"))
            }

            // 固定 / 取消固定：用户主动改变三栏宽度的唯一入口
            if viewModel.rightPanelMode == .docked {
                Button(action: { viewModel.undockRightPanel() }) {
                    Image(systemName: "rectangle.portrait.on.rectangle.portrait")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(L.string("chat.panel.undock"))
            } else {
                Button(action: { viewModel.dockRightPanel() }) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(L.string("chat.panel.dock"))
            }

            // 关闭整个面板（内容态保留，入口可再次打开）
            Button(action: { viewModel.closeRightPanel() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help(L.string("common.close"))
        }
        .padding(.horizontal, 12)
        // 标题栏统一高度（与会话列表/对话区标题栏一致）
        .columnHeader()
    }

    /// 页签胶囊：点击切换 + 右侧独立关闭按钮（互不影响另一页签）。
    /// 宽度随内容自适应（短标题收紧），面板空间不足时标题中间截断
    private func rightTabChip(_ tab: RightPanelTab, title: String) -> some View {
        let isActive = effectiveRightTab == tab
        return HStack(spacing: 4) {
            Button(action: {
                viewModel.rightTab = tab
            }) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(isActive ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)

            // 本页签独立的关闭按钮
            Button(action: { viewModel.closeRightTab(tab) }) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help(L.string("common.close"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
        )
    }

    // MARK: - Trace Panel Content

    /// 工具执行轨迹页签内容：本轮参考内容（输入侧）+ 逐步执行步骤（执行侧）构成完整执行档案
    private var tracePanelContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if viewModel.liveTrace.isEmpty {
                        Text(L.string("chat.trace.empty")).font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(Array(viewModel.liveTrace.enumerated()), id: \.offset) { index, entry in
                        traceRow(index: index, entry: entry)
                            .id(index)
                    }
                }
                .padding(12)
            }
            .onChange(of: viewModel.liveTrace.count) { _, _ in
                proxy.scrollTo(viewModel.liveTrace.count - 1, anchor: .bottom)
            }
        }
    }

    private func traceRow(index: Int, entry: DispatcherTraceEntry) -> some View {
        Button(action: { detailEntry = TraceDetailContext(entry: entry, index: index) }) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.caption2)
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
                        Text("← \(entry.resultPreview)")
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
                            .font(.system(size: 11))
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
