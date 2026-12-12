import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Workspaces

    /// 载入本空间工作区注册表快照（进入对话页 / 注册表变更后调用）
    func reloadWorkspaces() {
        workspaces = workspaceRegistry.workspaces(for: space)
        let spaceIds = Set(workspaces.map(\.id))
        collapsedWorkspaceIds.formIntersection(spaceIds)
        brokenWorkspaceIds = workspaceRegistry.brokenWorkspaceIds().intersection(spaceIds)
        if preferredWorkspaceId == nil || resolvedWorkspaceId(preferredWorkspaceId?.uuidString) == nil {
            preferredWorkspaceId = workspaces.first(where: { $0.isDefault })?.id
        }
    }

    /// 工作区目录是否已失效（文件页删除/改名后）
    func isWorkspaceBroken(_ workspace: ChatWorkspace) -> Bool {
        brokenWorkspaceIds.contains(workspace.id)
    }

    func markdownContext(for session: ChatSession) -> MarkdownSourceContext {
        let id = resolvedWorkspaceId(session.workspaceId)
        let workspace = workspaces.first { $0.id == id && $0.space == space && !brokenWorkspaceIds.contains($0.id) }
        if let cached = markdownSnapshot, cached.sessionID == session.id, cached.context.spaceID == space.rawValue,
           cached.workspace == workspace, cached.policy == session.dataPolicy { return cached.context }
        let context = MarkdownSourceContext.conversation(space: space, workspace: workspace, dataPolicy: session.dataPolicy)
        markdownSnapshot = (session.id, workspace, session.dataPolicy, context)
        return context
    }

    /// Exact, accessible registry entry for the current space. Never use the
    /// registry's workspace(id:in:) fallback when validating a folder grant.
    func exactAccessibleWorkspace(id: UUID) -> ChatWorkspace? {
        guard let workspace = workspaceRegistry.workspaces(for: space).first(where: {
            $0.id == id && $0.space == space
        }), !workspaceRegistry.brokenWorkspaceIds().contains(id),
              (try? workspaceRegistry.requireAccess(
                to: workspace.path, in: space, workspaceID: id
              ))?.id == id else { return nil }
        return workspace
    }

    func addReferencedFolders(_ urls: [URL], to workspaceID: UUID) throws {
        try workspaceRegistry.addReferencedFolders(urls, to: workspaceID, in: space)
        reloadWorkspaces()
    }

    /// 移出工作区：仅移除登记，不动磁盘目录；该工作区的对话（含已归档）转入当前空间默认工作区。
    /// 有运行/挂起/待发送任务的会话时拒绝移除，避免任务执行期间改变目录归属。
    /// 顺序为「先 DB 迁移、后注册表写盘」：DB 失败即中止（注册表未动）；
    /// 注册表写盘失败时补偿回滚 DB 归属，避免界面成功而库内已搬走
    func removeWorkspace(_ workspace: ChatWorkspace) async {
        guard !workspace.isDefault,
              let defaultId = workspaces.first(where: { $0.isDefault })?.id else { return }
        let movedIds = sessions(in: workspace).map(\.id)
        guard !hasBlockingWork(in: workspace), !hasDurableOwnership(in: movedIds) else {
            errorMessage = L.string("workspace.remove.blocked")
            return
        }
        metadataMutationSessionIds.formUnion(movedIds)
        defer { metadataMutationSessionIds.subtract(movedIds) }
        do {
            if !movedIds.isEmpty {
                try await sessionService?.setWorkspaceId(
                    ids: movedIds,
                    workspaceId: defaultId.uuidString
                )
            }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        guard !hasDurableOwnership(in: movedIds) else {
            try? await sessionService?.setWorkspaceId(ids: movedIds, workspaceId: workspace.id.uuidString)
            errorMessage = L.string("workspace.remove.blocked")
            return
        }
        do {
            try workspaceRegistry.removeWorkspace(id: workspace.id)
        } catch {
            // 注册表写盘失败：把会话归属回滚到被移除的工作区，保持库与登记一致
            if !movedIds.isEmpty {
                try? await sessionService?.setWorkspaceId(
                    ids: movedIds,
                    workspaceId: workspace.id.uuidString
                )
            }
            errorMessage = error.localizedDescription
            return
        }
        for id in movedIds {
            if let idx = sessions.firstIndex(where: { $0.id == id }) {
                sessions[idx].workspaceId = defaultId.uuidString
            }
        }
        if preferredWorkspaceId == workspace.id { preferredWorkspaceId = defaultId }
        reloadWorkspaces()
    }

    // MARK: - Workspace Sessions & Archive

    /// 指定工作区内的会话（未知/空 workspaceId 归当前默认工作区）
    func sessions(in workspace: ChatWorkspace) -> [ChatSession] {
        sessions.filter { resolvedWorkspaceId($0.workspaceId) == workspace.id }
    }

    /// 指定工作区内未归档的会话数（归档菜单启用判据）
    func archivableSessionCount(in workspace: ChatWorkspace) -> Int {
        sessions(in: workspace).filter { !$0.isArchived }.count
    }

    /// 指定工作区内已归档的会话数（已归档列表的恢复菜单判据）
    func archivedSessionCount(in workspace: ChatWorkspace) -> Int {
        sessions(in: workspace).filter { $0.isArchived }.count
    }

    /// 当前列表模式与「显示隐藏对话」设置下，指定工作区可批量删除的会话。
    /// 只匹配当前视图对应的归档状态，避免在「已归档对话」中误删活跃对话或在「当前对话」中误删已归档对话；
    /// 隐藏会话仅在开启「显示隐藏对话」时纳入，防止不可撤销地误删不可见对话。
    func deletableSessions(
        in workspace: ChatWorkspace,
        filter: SessionFilter? = nil,
        includeHidden: Bool? = nil
    ) -> [ChatSession] {
        guard workspace.space == space else { return [] }
        let effectiveFilter = filter ?? sessionFilter
        let effectiveIncludeHidden = includeHidden ?? showHiddenSessions
        return sessions(in: workspace).filter { session in
            guard session.isArchived == (effectiveFilter == .archived) else { return false }
            guard !session.isHidden || effectiveIncludeHidden else { return false }
            return true
        }
    }

    /// 指定工作区内当前可批量删除的会话数（菜单启用判据）
    func deletableSessionCount(in workspace: ChatWorkspace) -> Int {
        deletableSessions(in: workspace).count
    }

    /// 指定工作区是否存在运行中/挂起/待发送/后台执行的会话。
    /// 归档与移除都必须先阻止，避免任务执行期间丢失上下文或改变目录归属
    func hasBlockingWork(in workspace: ChatWorkspace) -> Bool {
        sessions(in: workspace).contains(where: hasBlockingWork(for:))
    }

    /// 指定会话集合中是否存在运行中/挂起/待发送/后台执行的任务，或受守护进程持久归属保护
    func hasBlockingWork(for targetSessions: [ChatSession]) -> Bool {
        targetSessions.contains(where: hasBlockingWork(for:))
            || hasDurableOwnership(in: targetSessions.map(\.id))
    }

    /// 不含 `metadataMutationSessionIds` 的阻塞判定，供已标记写入保护后的二次复核复用。
    func hasActiveWorkExcludingMetadataMutation(for session: ChatSession) -> Bool {
        runState.current(for: session.id) != nil
            || session.pendingConfirmation != nil || session.pendingQuestion != nil
            || pendingConfirmations[session.id] != nil || pendingQuestions[session.id] != nil
            || pendingTeamApprovalSessionIDs.contains(session.id)
            || preparingGoalSessions.contains(session.id)
            || committingGoalReceiptSessions.contains(session.id)
            || submittingGoalComposerSessions.contains(session.id)
            || sendQueue.hasPending(for: session.id)
            || isBackgroundRun(session.id)
    }

    /// 持久挂起快照可能先于运行中映射恢复；所有归档与批量删除入口共用同一门禁。
    func hasBlockingWork(for session: ChatSession) -> Bool {
        metadataMutationSessionIds.contains(session.id)
            || hasActiveWorkExcludingMetadataMutation(for: session)
    }

    func hasDurableOwnership(in ids: [UUID]) -> Bool {
        let ownership = handoffStore.ownershipSnapshot()
        return ownership.hasUnattributedQuarantine || ownership.unattributedSpaces.contains(space) ||
            !Set(ids).isDisjoint(with: ownership.blockedSessionIdsBySpace[space] ?? [])
    }

    func isCurrentProjectWorkspace(_ workspace: ChatWorkspace) -> Bool {
        spaceScope.isCurrent && spaceScope.space == space && workspace.space == space &&
            workspaces.contains { $0.id == workspace.id && $0.path == workspace.path && $0.space == space }
    }

    /// 归档指定工作区内的全部未归档会话（不受搜索/隐藏/置顶筛选影响）
    func archiveSessions(in workspace: ChatWorkspace) {
        // 确认弹窗展示后可能又启动任务，提交时必须再次复核。
        guard !hasBlockingWork(in: workspace),
              !hasDurableOwnership(in: sessions(in: workspace).map(\.id)) else {
            errorMessage = L.string("workspace.archive.blocked")
            return
        }
        let targets = sessions(in: workspace).filter { !$0.isArchived }.map(\.id)
        guard !targets.isEmpty else { return }
        applyArchived(targets, archived: true)
    }

    /// 恢复单个会话
    func restoreSession(id: UUID) {
        applyArchived([id], archived: false)
    }

    /// 归档单个会话：有运行/挂起/待发送/后台执行任务时阻止并提示原因
    func archiveSessionsIfSafe(session: ChatSession) {
        guard let current = sessions.first(where: { $0.id == session.id }),
              !hasBlockingWork(for: current), !hasDurableOwnership(in: [current.id]) else {
            errorMessage = L.string("workspace.archive.blocked")
            return
        }
        applyArchived([session.id], archived: true)
    }

    /// 恢复指定工作区内的全部已归档会话
    func restoreSessions(in workspace: ChatWorkspace) {
        let targets = sessions(in: workspace).filter { $0.isArchived }.map(\.id)
        guard !targets.isEmpty else { return }
        applyArchived(targets, archived: false)
    }

    /// 批量归档/恢复：先内存乐观更新，再单事务落库；失败回退内存并报错（保留原列表状态）
    private func applyArchived(_ ids: [UUID], archived: Bool) {
        guard !ids.contains(where: { id in
            sessions.first(where: { $0.id == id }).map { hasBlockingWork(for: $0) } == true
        }),
              !hasDurableOwnership(in: ids) else {
            errorMessage = L.string("workspace.archive.blocked")
            return
        }
        metadataMutationSessionIds.formUnion(ids)
        var previous: [(id: UUID, wasArchived: Bool)] = []
        for id in ids {
            guard let idx = sessions.firstIndex(where: { $0.id == id }) else { continue }
            previous.append((id, sessions[idx].isArchived))
            sessions[idx].isArchived = archived
        }
        // 归档状态改变候选集合：按当前列表模式重新校验选择（归档当前项时切到候选首条）
        reconcileSelection()
        Task { [weak self] in
            guard let self else { return }
            defer { self.metadataMutationSessionIds.subtract(ids) }
            do {
                guard !self.hasDurableOwnership(in: ids) else { throw ProductTaskHistoryError.invalidRecord }
                try await self.sessionService?.setArchived(ids: ids, archived: archived)
            } catch {
                // 回滚本次仍然有效的元数据修改（用户其后又改过的不覆盖），再重新校验选择。
                // 迟到的失败不得抢回用户随后主动切换的选中项——校验只保留仍然有效的选择
                for item in previous {
                    if let idx = self.sessions.firstIndex(where: { $0.id == item.id }),
                       self.sessions[idx].isArchived == archived {
                        self.sessions[idx].isArchived = item.wasArchived
                    }
                }
                self.reconcileSelection()
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 工作区展示名：默认工作区按当前语言显示「默认」，其余用登记名称
    func workspaceName(_ workspace: ChatWorkspace) -> String {
        workspace.isDefault ? L.string("workspace.default.name") : workspace.name
    }

    /// 会话 workspaceId 字符串 → 注册表内的工作区 id；未知/空回退默认工作区
    func resolvedWorkspaceId(_ raw: String?) -> UUID? {
        if let raw, let id = UUID(uuidString: raw),
           workspaces.contains(where: { $0.id == id }) {
            return id
        }
        return workspaces.first(where: { $0.isDefault })?.id
    }

    /// 会话归属的工作区（nil 会话 → 新建会话将继承的工作区）
    func workspace(forSession sessionId: UUID?) -> ChatWorkspace? {
        guard let sessionId,
              let session = sessions.first(where: { $0.id == sessionId }) else {
            return workspaceRegistry.workspace(id: preferredWorkspaceId, in: space)
        }
        return workspaceRegistry.workspace(id: resolvedWorkspaceId(session.workspaceId), in: space)
    }

    /// 指定会话本轮文件工具的写入根（工作区绝对路径；空 = 走空间默认工作区）
    func workspacePath(forSession sessionId: UUID?) -> String {
        workspace(forSession: sessionId)?.path ?? ""
    }

    /// 按消息定位其所属会话的工作区路径（引擎轮启动后仍能定位，切会话不串台）
    func workspacePath(forMessageId messageId: UUID) -> String {
        guard let loc = locate(messageId) else { return "" }
        let id = resolvedWorkspaceId(sessions[loc.sessionIndex].workspaceId)
        return workspaceRegistry.workspace(id: id, in: space)?.path ?? ""
    }

    func artifactRoots(forMessageID messageID: UUID) -> [URL] {
        guard let location = locate(messageID) else { return [] }
        return workspace(forSession: sessions[location.sessionIndex].id)?.folderURLs ?? []
    }

    func editUndoScope(sessionID: UUID, runID: UUID?, status: TaskRunStatus?) -> TaskArtifactEditScope? {
        guard let runID, status?.isTerminal == true, let workspace = writableEditWorkspace(for: sessionID) else { return nil }
        return TaskArtifactEditScope(sessionID: sessionID, runID: runID, workspace: workspace)
    }

    func canConfirmEditUndo(_ scope: TaskArtifactEditScope) -> Bool {
        writableEditWorkspace(for: scope.sessionID) == scope.workspace && exactAccessibleWorkspace(id: scope.workspace.id) == scope.workspace
    }

    private func writableEditWorkspace(for sessionID: UUID) -> ChatWorkspace? {
        guard spaceScope.isCurrent && spaceScope.space == space, let session = session(id: sessionID),
              session.permissionMode != .readOnly, canSwitchMode(forSession: sessionID) else { return nil }
        let workspace = workspaces.first {
            guard $0.space == space else { return false }
            if let raw = session.workspaceId { return $0.id == UUID(uuidString: raw) }
            return $0.isDefault
        }
        guard let workspace, !isWorkspaceBroken(workspace) else { return nil }
        return workspace
    }

    func taskWorkspace(id: String?) -> ChatWorkspace? {
        workspaceRegistry.workspace(id: id.flatMap(UUID.init(uuidString:)), in: space)
    }

    /// 按消息定位其所属会话的模式（引擎轮启动后仍能定位，切会话不串台）
    func mode(forMessageId messageId: UUID) -> ChatMode {
        guard let loc = locate(messageId) else { return preferredMode }
        return sessions[loc.sessionIndex].mode
    }

    /// 按消息定位其所属会话的权限模式（引擎轮启动后仍能定位）
    func permissionMode(forMessageId messageId: UUID) -> PermissionMode {
        guard let loc = locate(messageId) else { return preferredPermissionMode }
        return sessions[loc.sessionIndex].permissionMode
    }

    /// 当前会话模式（nil 会话 → 新建会话将继承的模式）
    func mode(forSession sessionId: UUID?) -> ChatMode {
        guard let sessionId,
              let session = sessions.first(where: { $0.id == sessionId }) else {
            return preferredMode
        }
        return session.mode
    }

    /// 指定会话此刻能否切换模式：本会话本地运行（流式）或挂起在确认/提问上时禁用，
    /// 守护进程后台执行中也禁用。按会话判定——其他会话在跑不影响本会话。
    /// nil 会话 = 切换的是新建会话的预选模式，不涉及运行态，永远可切
    func canSwitchMode(forSession sessionId: UUID?) -> Bool {
        guard let sessionId else { return true }
        if handedOffSessionIds.contains(sessionId) || titleRequests.contains(sessionId) || extractingMemorySessions.contains(sessionId) || isSummarizing { return false }
        if isSavingPermission(forSession: sessionId) { return false }
        if savingCounts[sessionId, default: 0] > 0 { return false }
        if let run = runState.current(for: sessionId), run.isStreaming { return false }
        if pendingConfirmations[sessionId] != nil || pendingQuestions[sessionId] != nil { return false }
        return !isBackgroundRun(sessionId)
    }

    /// Save the last resolved workflow as a continuation hint; each new turn is classified again.
    func recordWorkflow(_ mode: ChatMode, forSession sessionId: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        let previousMode = sessions[idx].mode
        guard previousMode != mode else { return }
        sessions[idx].mode = mode
        if activeSessionId == sessionId { preferredMode = mode }

        let previousWrite = modeWriteTasks[sessionId]
        modeWriteTasks[sessionId] = Task { [weak self] in
            // 等同一会话上一次写入结束再写：落库顺序与用户操作顺序一致
            await previousWrite?.value
            guard let self, let service = self.sessionService else { return }
            do {
                try await service.setMode(id: sessionId, mode: mode)
            } catch {
                // 失败回退：仅当界面仍是本次写入的值（其后没有更新的切换）才还原
                if let current = self.sessions.firstIndex(where: { $0.id == sessionId }),
                   self.sessions[current].mode == mode {
                    self.sessions[current].mode = previousMode
                    if self.activeSessionId == sessionId { self.preferredMode = previousMode }
                }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// 指定会话的权限模式（nil 会话 → 新建会话将继承的预选值）。
    /// 切换会话时只反映该会话自己的状态
    func permissionMode(forSession sessionId: UUID?) -> PermissionMode {
        guard let sessionId,
              let session = sessions.first(where: { $0.id == sessionId }) else {
            return preferredPermissionMode
        }
        return session.permissionMode
    }

    func permissionConfiguration(forSession sessionId: UUID?) -> PermissionConfiguration {
        PermissionConfiguration(mode: permissionMode(forSession: sessionId),
                                autoReviewEnabled: autoReviewEnabled(forSession: sessionId))
    }

    func setDataPolicy(_ policy: TaskDataPolicy, allowsHostExecution: Bool? = nil, forSession id: UUID?) {
        guard canSwitchMode(forSession: id) else { return }
        guard let id else {
            preferredDataPolicy = policy
            if let allowsHostExecution { preferredHostExecution = allowsHostExecution }
            return
        }
        guard let index = sessions.firstIndex(where: { $0.id == id }), let service = sessionService else { return }
        let token = sessions[index].restorationToken
        permissionWriteTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { permissionWriteTasks[id] = nil }
            do {
                try await service.setDataPolicy(id: id, policy: policy, allowsHostExecution: allowsHostExecution, restorationToken: token)
                guard let index = sessions.firstIndex(where: { $0.id == id && $0.restorationToken == token }) else { return }
                sessions[index].dataPolicy = policy
                if let allowsHostExecution { sessions[index].allowsHostExecution = allowsHostExecution }
            } catch { errorMessage = L.string("chat.permission.preset.saveFailed") }
        }
    }

    func isSavingPermission(forSession sessionId: UUID?) -> Bool {
        sessionId.map { permissionWriteTasks[$0] != nil } ?? false
    }

    /// The catalog is the only preset write path. Save the pair before publishing
    /// it; failed writes leave the entire previous configuration in effect.
    /// Active, suspended and background runs cannot change their preset.
    @discardableResult
    func setPermissionPreset(_ preset: PermissionPreset, forSession sessionId: UUID?) -> Task<Void, Never>? {
        guard let configuration = preset.configuration else { return nil }
        return setPermissionConfiguration(configuration, forSession: sessionId)
    }

    /// Atomically persists an orthogonal capability mode + auto-review pair.
    /// Read-only mode always clears auto-review.
    @discardableResult
    func setPermissionConfiguration(
        _ configuration: PermissionConfiguration,
        forSession sessionId: UUID?
    ) -> Task<Void, Never>? {
        let normalized = PermissionConfiguration(
            mode: configuration.mode,
            autoReviewEnabled: configuration.mode == .readOnly ? false : configuration.autoReviewEnabled
        )
        guard canSwitchMode(forSession: sessionId),
              normalized != permissionConfiguration(forSession: sessionId) else { return nil }
        guard let sessionId else {
            preferredPermissionMode = normalized.mode
            preferredAutoReview = normalized.autoReviewEnabled
            return nil
        }
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }),
              let service = sessionService else {
            errorMessage = L.string("chat.permission.preset.saveFailed")
            return nil
        }
        let restorationToken = sessions[index].restorationToken
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.permissionWriteTasks[sessionId] = nil }
            do {
                try await service.setPermissionConfiguration(
                    id: sessionId, configuration: normalized, restorationToken: restorationToken)
                guard let current = self.sessions.firstIndex(where: { $0.id == sessionId }),
                      self.sessions[current].restorationToken == restorationToken else { return }
                self.sessions[current].permissionMode = normalized.mode
                self.sessions[current].autoReviewEnabled = normalized.autoReviewEnabled
            } catch {
                self.errorMessage = L.string("chat.permission.preset.saveFailed")
            }
        }
        permissionWriteTasks[sessionId] = task
        return task
    }

    /// 指定会话的自动审核开关（nil 会话 → 新建会话将继承的预选值）。
    /// 切换会话时只反映该会话自己的状态
    func autoReviewEnabled(forSession sessionId: UUID?) -> Bool {
        guard let sessionId,
              let session = sessions.first(where: { $0.id == sessionId }) else {
            return preferredAutoReview
        }
        return session.autoReviewEnabled
    }

    /// 指定会话是否正在自动审核中（审核在途；转人工/放行/丢弃后清除）
    func isAutoReviewing(sessionId: UUID?) -> Bool {
        guard let sessionId else { return false }
        return autoReviewingSessionIds.contains(sessionId)
    }

    /// 切换会话所属工作区：更新内存并单列落库（不动消息），同时作为新建会话默认
    func setWorkspace(_ workspaceId: UUID, forSession sessionId: UUID) {
        guard canSwitchMode(forSession: sessionId) else {
            errorMessage = L.string("workspace.switch.blocked")
            return
        }
        preferredWorkspaceId = workspaceId
        guard let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        sessions[idx].workspaceId = workspaceId.uuidString
        Task { [weak self] in
            guard let self else { return }
            do {
                try await sessionService?.setWorkspaceId(id: sessionId, workspaceId: workspaceId.uuidString)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
