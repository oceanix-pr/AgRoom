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
            sessions = try await sessionService.getSummaries()
            // 草稿按会话归属从旧共享键分流到本空间键（归属未知项留在隔离恢复区）
            drafts = loadDrafts(sessionIds: Set(sessions.map(\.id)))
            // 统一候选规则确定选中项：隐藏会话仅在「显示隐藏对话」开启时可选，
            // 不存在候选（全部隐藏或全部归档）时为空态，不回退到不符合规则的会话
            reconcileSelection()
            isLoaded = true
            ChatRunRegistry.shared.scheduleAttachmentSweep(for: self)
        } catch SessionServiceError.recordDecodingFailed {
            errorMessage = L.string("error.chat.records_incompatible")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Selection Rule (统一列表与详情的候选规则)

    /// 会话列表与选择的统一候选规则：归档状态符合当前列表模式、隐藏状态符合「显示隐藏对话」设置。
    /// 排序沿用左侧列表：置顶优先、更新时间倒序（`sort` 非稳定，并列显式比 updatedAt）。
    /// 纯函数，供列表过滤与选择校验共同使用，并作为选择规则的回归测试入口
    static func eligibleSessions(
        _ sessions: [ChatSession],
        filter: SessionFilter,
        showHidden: Bool
    ) -> [ChatSession] {
        sessions
            .filter { session in
                guard session.isArchived == (filter == .archived) else { return false }
                guard !session.isHidden || showHidden else { return false }
                return true
            }
            .sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned }
                return $0.updatedAt > $1.updatedAt
            }
    }

    /// 在当前候选集合中校验选中项：仍有效则保留；失效则取候选首条；无候选则清空。
    /// 返回应生效的选中 id（与当前相同时返回原值，调用方据此判断是否需要赋值）
    static func reconciledSelectionId(
        current: UUID?,
        sessions: [ChatSession],
        filter: SessionFilter,
        showHidden: Bool
    ) -> UUID? {
        let candidates = eligibleSessions(sessions, filter: filter, showHidden: showHidden)
        if let current, candidates.contains(where: { $0.id == current }) { return current }
        return candidates.first?.id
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
