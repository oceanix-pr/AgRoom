import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

// MARK: - Right Panel Tab

/// 对话页右侧面板页签：工具执行轨迹 / 内置浏览器（两者可同时打开，页签切换）
enum RightPanelTab: Hashable {
    case trace
    case references
    case tools
    case browser
}

// MARK: - Right Panel Mode

/// 右侧面板的**显示形态**，与「是否有内容」相互独立：
/// 内容（轨迹/浏览器）只是决定入口提示与页签，不再直接决定是否插入固定分栏。
/// - `closed`：不显示；
/// - `floating`：浮层覆盖在对话区之上，**不改变聊天正文宽度**（工具活动默认可视化形态）；
/// - `docked`：固定分栏，占用三栏宽度（只有用户主动「固定到右侧」才进入）。
enum RightPanelMode {
    case closed
    case floating
    case docked
}

// MARK: - Trace Panel Content

/// 轨迹面板内容：一轮执行档案（当轮消息 + 工具轨迹）。
/// 只存消息 ID 不存报告快照：渲染时实时读消息当前版本的 contextReport，
/// 运行中补全（工具名/Token 估算/记忆）与版本切换自动反映
struct TracePanelContent {
    var messageID: UUID
    var trace: [DispatcherTraceEntry]
    var hiddenTabs: Set<RightPanelTab> = []
}

extension ChatViewModel {

    // MARK: - Trace Panel

    /// 右侧轨迹面板内容：当前会话最近一轮（最后一条带轨迹的助手消息）的执行档案。
    /// 轨迹按会话归属，切换会话只回填目标会话自己的内容
    func loadActiveTrace() {
        guard let id = activeSessionId else { return }
        // 本会话运行中：面板内容就是它的实时轨迹，不被消息快照回填覆盖
        if isSessionRunning(id) { return }
        guard let session = sessions.first(where: { $0.id == id }) else {
            tracePanelBySession[id] = nil
            return
        }
        let previous = tracePanelBySession[id]
        let selected = previous.flatMap { content in session.messages.first(where: { $0.id == content.messageID }) }
        if let message = selected ?? session.messages.last(where: { !($0.trace ?? []).isEmpty || $0.contextReport != nil }) {
            tracePanelBySession[id] = TracePanelContent(messageID: message.id, trace: message.trace ?? [],
                hiddenTabs: previous?.messageID == message.id ? (previous?.hiddenTabs ?? []) : [])
        } else {
            tracePanelBySession[id] = nil
        }
    }

    /// 打开轨迹面板展示指定消息的执行档案（每个回答下的轨迹/参考按钮）。
    /// 用户主动点击入口 → 打开浮层（不挤压正文）；已固定时保持固定，仅切页签
    func openTrace(messageID: UUID, trace: [DispatcherTraceEntry]) {
        guard let id = activeSessionId else { return }
        tracePanelBySession[id] = TracePanelContent(messageID: messageID, trace: trace)
        openPanel(tab: trace.isEmpty ? .references : .trace)
    }

    func savedTrace(messageID: UUID) -> [DispatcherTraceEntry] {
        guard let id = activeSessionId, let loc = locate(messageID),
              sessions[loc.sessionIndex].id == id else { return [] }
        return sessions[loc.sessionIndex].messages[loc.messageIndex].trace ?? []
    }

    func isRestoredQuestion(messageID: UUID) -> Bool {
        guard let id = activeSessionId,
              pendingQuestions[id]?.messageId == messageID else { return false }
        return runState.current(for: id)?.engine == nil
    }

    // MARK: - Browser Panel

    /// 打开右侧浏览器页签（可带初始地址）：与独立浏览器页共用 BrowserService
    /// 标签池（同一登录会话）；无标签时新建，重复打开仅切换页签不新建
    func openBrowserTab(url: String? = nil) {
        let service = BrowserService.forSpace(space)
        if let url, !url.isEmpty {
            service.openURLInteractive(url)
        } else if service.activeTab == nil {
            _ = service.addTab()
        }
        showBrowserPanel = true
        openPanel(tab: .browser)
    }

    /// 用户主动点击入口（轨迹/浏览器）：切页签并在关闭状态下打开浮层。
    /// 已固定时只切页签，不改变三栏宽度
    func openPanel(tab: RightPanelTab) {
        if let id = activeSessionId { tracePanelBySession[id]?.hiddenTabs.remove(tab) }
        rightTab = tab
        if rightPanelMode == .closed {
            rightPanelMode = .floating
        }
    }

    /// 固定到右侧（占用三栏宽度）：唯一的进入固定分栏的入口
    func dockRightPanel() {
        rightPanelMode = .docked
    }

    /// 取消固定 → 退回浮层（不挤压正文）
    func undockRightPanel() {
        rightPanelMode = .floating
    }

    /// 关闭整个面板（内容态保留，入口仍可再次打开）
    func closeRightPanel() {
        rightPanelMode = .closed
    }

    /// 关闭右侧面板指定页签（浏览器页签仅隐藏面板，标签与登录态保留）
    func closeRightTab(_ tab: RightPanelTab) {
        switch tab {
        case .trace, .references, .tools:
            if let id = activeSessionId { tracePanelBySession[id]?.hiddenTabs.insert(tab) }
        case .browser:
            showBrowserPanel = false
        }
        if !availableRightTabs.contains(rightTab), let next = availableRightTabs.first { rightTab = next }
    }
}
