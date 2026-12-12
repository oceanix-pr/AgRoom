import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Load / Sessions

    func load() async {
        // 已加载过则跳过：模型被 RootView 持久持有，切页签回来时
        // 重复加载会用数据库快照覆盖尚未持久化的运行中会话
        guard !isLoaded else { return }
        guard let sessionService else {
            errorMessage = L.string("error.database")
            return
        }
        do {
            // 工作区先于会话载入：会话归属解析与分组依赖注册表快照
            reloadWorkspaces()
            // 摘要加载：列表只取 id/标题/时间，切换会话时再按需加载完整消息
            let summaries = try await sessionService.getSummaries()
            // 多个入口可能同时跨过首次读取。先完成的加载已经接管会话和草稿。
            guard !isLoaded else { return }
            sessions = summaries
            // 草稿按会话归属从旧共享键分流到本空间键（归属未知项留在隔离恢复区）
            let sessionIDs = Set(sessions.map(\.id))
            drafts = loadDrafts(sessionIds: sessionIDs)
            restoreArrangements(sessionIDs: sessionIDs)
            // 统一候选规则确定选中项：隐藏会话仅在「显示隐藏对话」开启时可选，
            // 不存在候选（全部隐藏或全部归档）时为空态，不回退到不符合规则的会话
            reconcileSelection()
            isLoaded = true
            ChatRunRegistry.shared.scheduleAttachmentSweep(for: self)
            await reloadChatModels()
        } catch SessionServiceError.recordDecodingFailed {
            guard !isLoaded else { return }
            errorMessage = L.string("error.chat.records_incompatible")
        } catch {
            guard !isLoaded else { return }
            errorMessage = L.actionableError(error, fallbackKey: "error.database")
        }
    }

    // MARK: - Selection Rule (统一列表与详情的候选规则)

    private static func isEligible(_ session: ChatSession, filter: SessionFilter, showHidden: Bool) -> Bool {
        session.isArchived == (filter == .archived) && (!session.isHidden || showHidden)
    }

    private static func precedes(_ lhs: ChatSession, _ rhs: ChatSession) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        return lhs.updatedAt > rhs.updatedAt
    }

    /// 列表与选中项共用筛选和排序规则，置顶优先，更新时间倒序。
    static func eligibleSessions(
        _ sessions: [ChatSession],
        filter: SessionFilter,
        showHidden: Bool
    ) -> [ChatSession] {
        sessions.filter { isEligible($0, filter: filter, showHidden: showHidden) }
            .sorted { precedes($0, $1) }
    }

    /// 在当前候选集合中校验选中项：仍有效则保留；失效则取候选首条；无候选则清空。
    /// 返回应生效的选中 id（与当前相同时返回原值，调用方据此判断是否需要赋值）
    static func reconciledSelectionId(
        current: UUID?,
        sessions: [ChatSession],
        filter: SessionFilter,
        showHidden: Bool
    ) -> UUID? {
        // 只取首选项，无需构造并排序整个候选列表。并列时保留原顺序。
        var best: ChatSession?
        for session in sessions where isEligible(session, filter: filter, showHidden: showHidden) {
            if session.id == current { return current }
            if let best, !precedes(session, best) { continue }
            best = session
        }
        return best?.id
    }

    /// 校验当前选中项：候选集合发生变化（启动 / 删除 / 隐藏 / 归档 / 切换筛选 /
    /// 设置变化 / 后台刷新）后调用。仅在选中 ID 实际变化时才赋值，
    /// 避免重复触发草稿保存、消息补载与队列恢复
    func reconcileSelection() {
        let next = Self.reconciledSelectionId(
            current: activeSessionId,
            sessions: sessions,
            filter: sessionFilter,
            showHidden: showHiddenSessions
        )
        if activeSessionId != next { activeSessionId = next }
    }

    /// 切换会话列表筛选（当前 / 已归档）：保留仍然有效的选择，否则选目标列表首条
    func setSessionFilter(_ filter: SessionFilter) {
        guard sessionFilter != filter else { return }
        sessionFilter = filter
        reconcileSelection()
    }

    /// 同步「显示隐藏对话」设置快照并重新校验选择：
    /// 关闭后当前项若被隐藏，则切换候选或显示空态
    func setShowHiddenSessions(_ visible: Bool) {
        guard showHiddenSessions != visible else { return }
        showHiddenSessions = visible
        reconcileSelection()
    }
}
