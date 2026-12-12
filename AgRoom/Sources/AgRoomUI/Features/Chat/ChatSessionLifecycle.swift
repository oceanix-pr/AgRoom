import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    /// Persist a recoverable, separate draft before starting the ordinary send
    /// pipeline. A late setup callback cannot send into a different conversation.
    @discardableResult
    func startFirstTask(_ request: FirstTaskRequest) async -> Bool {
        guard request.space == space, spaceScope.isCurrent && spaceScope.space == space, !startingFirstTask else { return false }
        startingFirstTask = true
        let ticket = UUID(); firstTaskPreparationID = ticket
        defer {
            if firstTaskPreparationID == ticket { preparingFirstTaskSessionID = nil; startingFirstTask = false }
        }
        if isLoaded { await reloadChatModels() } else { await load() }
        guard isLoaded, !Task.isCancelled, firstTaskPreparationID == ticket, spaceScope.isCurrent && spaceScope.space == space else { return false }
        if activeSessionId == nil, !inputText.isEmpty || !pendingAttachments.isEmpty {
            let text = inputText
            newSession()
            claimUnassignedMemoryChoice()
            inputText = text
            saveDraftForActive()
        }
        // A newly claimed or unsent conversation may not yet exist in SQLite.
        // Preserve it before moving away so its saved text remains discoverable.
        if let previousID = activeSessionId, let previous = session(id: previousID), previous.messages.isEmpty,
           !inputText.isEmpty || !pendingAttachments.isEmpty {
            preparingFirstTaskSessionID = previousID
            do {
                guard let sessionService else { throw SpaceServiceError.encodingFailed }
                try await sessionService.save(previous)
            } catch { errorMessage = L.string("error.database"); return false }
            guard !Task.isCancelled, firstTaskPreparationID == ticket, activeSessionId == previousID, spaceScope.isCurrent && spaceScope.space == space else { return false }
        }
        setSessionFilter(.active)
        preferredMode = .chat
        newSession(providerID: request.providerID)
        guard let id = activeSessionId else { return false }
        preparingFirstTaskSessionID = id
        inputText = request.prompt
        addAttachments(request.files)
        saveDraftForActive()
        do {
            guard let sessionService, let preferences = spaceScope.makeProductPreferencesService(), let draft = session(id: id) else { throw SpaceServiceError.encodingFailed }
            try await sessionService.save(draft)
            guard !Task.isCancelled, firstTaskPreparationID == ticket, activeSessionId == id, spaceScope.isCurrent && spaceScope.space == space else { return false }
            try await preferences.beginFirstResult(FirstResultProgress(template: request.template, sessionID: id, startedAt: request.startedAt))
            guard !Task.isCancelled, firstTaskPreparationID == ticket, activeSessionId == id, spaceScope.isCurrent && spaceScope.space == space,
                  inputText == request.prompt, pendingAttachments == request.files else { return false }
            preparingFirstTaskSessionID = nil
            send(requireCompleteSources: true)
            if let preparation = attachmentPreparations[id] { _ = await preparation.value }
            return session(id: id)?.messages.contains(where: { $0.role == .user }) == true
        } catch {
            if firstTaskPreparationID == ticket { errorMessage = L.string("error.database") }
            return false
        }
    }

    func isBackgroundRun(_ sessionID: UUID?) -> Bool {
        (observesHostServices && DaemonSupervisor.shared.isBackgroundRun(space: space, sessionID: sessionID))
            || sessionID.map(handedOffSessionIds.contains) == true
    }
    /// Check durable ownership at the mutation boundary as well as the cached
    /// UI state. This closes the cold-start/polling gap and covers queued sends.
    func isExecutionBlocked(_ sessionID: UUID?) -> Bool {
        if isBackgroundRun(sessionID) { return true }
        if let sessionID, metadataMutationSessionIds.contains(sessionID) { return true }
        let ownership = handoffStore.ownershipSnapshot()
        return ownership.hasUnattributedQuarantine || ownership.unattributedSpaces.contains(space) ||
            sessionID.map { ownership.blockedSessionIdsBySpace[space]?.contains($0) == true } == true
    }
    func goalOwnershipAllowsExecution(_ id: UUID) async -> Bool {
        let ownership = await Task.detached(priority: .userInitiated) { [handoffStore] in
            handoffStore.ownershipSnapshot()
        }.value
        return !Task.isCancelled && !isBackgroundRun(id) && !metadataMutationSessionIds.contains(id)
            && !ownership.hasUnattributedQuarantine && !ownership.unattributedSpaces.contains(space)
            && ownership.blockedSessionIdsBySpace[space]?.contains(id) != true
    }
    var isActiveSessionBackgroundOwned: Bool { isBackgroundRun(activeSessionId) }
    var isEndingInterruptedHere: Bool {
        activeSessionId.map(endingInterruptedSessionIds.contains) ?? false
    }

    func deleteSession(id: UUID) {
        guard !isExecutionBlocked(id) else {
            errorMessage = L.string("chat.background.running")
            return
        }
        guard let sessionService else {
            errorMessage = L.string("error.database")
            return
        }
        attachmentPreparations[id]?.cancel()
        metadataMutationSessionIds.insert(id)
        sessionWriteGenerations[id, default: 0] &+= 1
        // 删除会话时停止该会话自己的运行（不影响其他会话在跑的轮），
        // 避免流式任务写回已删会话
        if let run = runState.current(for: id) {
            run.task?.cancel()
            // 终结本地运行身份，防止迟到回调在删除期间写回。
            runState.clear(for: id)
            if !run.isHandingOff {
                let store = attachmentStore, runID = run.id.value
                Task.detached(priority: .utility) { store.discard(runID: runID) }
            }
            ChatRunRegistry.shared.remove(runID: run.id)
            liveTokenUsageBySession[id] = nil
            tracePanelBySession[id] = nil
        }
        Task {
            defer { metadataMutationSessionIds.remove(id) }
            do {
                // An older in-flight save must settle before the deletion.
                // Newly queued saves see the changed generation and stop.
                while savingCounts[id, default: 0] > 0 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard !hasDurableOwnership(in: [id]), !isBackgroundRun(id) else {
                    errorMessage = L.string("chat.background.running")
                    return
                }
                try await sessionService.delete(id: id)
                cleanupDeletedSessions([id])
            } catch {
                errorMessage = L.string("chat.session.delete_failed")
            }
        }
    }

    /// 批量删除指定工作区在目标筛选下的对话（单事务落库；全部成功后才清理内存与草稿）。
    /// 提交时重新复核运行中、挂起、待发送、后台执行与守护进程归属，避免确认弹窗停留期间新启动的任务被删。
    @discardableResult
    func deleteSessions(
        in workspace: ChatWorkspace,
        filter: SessionFilter? = nil,
        includeHidden: Bool? = nil,
        onlySessionIDs: Set<UUID>? = nil
    ) -> Task<Void, Never>? {
        guard workspace.space == space else { return nil }
        let effectiveFilter = filter ?? sessionFilter
        let effectiveIncludeHidden = includeHidden ?? showHiddenSessions
        let targets = deletableSessions(
            in: workspace,
            filter: effectiveFilter,
            includeHidden: effectiveIncludeHidden
        ).filter { session in
            onlySessionIDs.map { $0.contains(session.id) } ?? true
        }
        guard !targets.isEmpty else { return nil }
        let ids = targets.map(\.id)
        let idSet = Set(ids)
        guard !hasBlockingWork(for: targets) else {
            errorMessage = L.string("workspace.delete_sessions.blocked")
            return nil
        }
        guard let sessionService else {
            errorMessage = L.string("error.database")
            return nil
        }
        for id in ids {
            attachmentPreparations[id]?.cancel()
            sessionWriteGenerations[id, default: 0] &+= 1
        }
        metadataMutationSessionIds.formUnion(ids)
        return Task { [weak self] in
            guard let self else { return }
            defer { self.metadataMutationSessionIds.subtract(ids) }
            do {
                while ids.contains(where: { self.savingCounts[$0, default: 0] > 0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let liveTargets = self.sessions.filter { idSet.contains($0.id) }
                guard !liveTargets.contains(where: self.hasActiveWorkExcludingMetadataMutation(for:)),
                      !self.hasDurableOwnership(in: ids) else {
                    self.errorMessage = L.string("workspace.delete_sessions.blocked")
                    return
                }
                try await sessionService.delete(ids: ids)
                self.cleanupDeletedSessions(idSet)
            } catch {
                self.errorMessage = L.string("workspace.delete_sessions.failed")
            }
        }
    }

    private func cleanupDeletedSessions(_ ids: Set<UUID>) {
        var arrangementChanged = false
        for id in ids {
            pendingConfirmations[id] = nil
            generationMetricsBySession[id] = nil
            pendingQuestions[id] = nil
            autoReviewingSessionIds.remove(id)
            pendingBranchSources[id] = nil
            draftAttachments[id] = nil
            draftReferences[id] = nil
            nextMemoryExclusions.remove(id)
            drafts[id] = nil
            if arrangements.removeValue(forKey: id) != nil {
                arrangementChanged = true
            }
            sendQueue.removeAll(for: id)
            invalidateMessageLoad(id)
            failedMessageLoadSessionIds.remove(id)
            skillGenerationOffers[id] = nil
            pendingDistillPromptSessionIds.remove(id)
            distillPromptedSessionIds.remove(id)
            liveTokenUsageBySession[id] = nil
            tracePanelBySession[id] = nil
            goalsBySession[id] = nil
            persistFailuresBySession[id] = nil
            bodySearchMatches.remove(id)
            lastMessageAccess[id] = nil
            recentlyAddedMemories[id] = nil
            undoneMemoryCounts[id] = nil
        }
        messageLocations.removeAll()
        sessions.removeAll { ids.contains($0.id) }
        if arrangementChanged { persistArrangements() }
        persistDrafts()
        // 删除改变候选集合：从当前候选集合选择下一条。
        reconcileSelection()
        metadataMutationSessionIds.subtract(ids)
        ChatRunRegistry.shared.scheduleAttachmentSweep(for: self)
    }

    // MARK: - Session Title

    /// 手动重命名会话
    func renameSession(id: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let previous = sessions[idx].title
        sessions[idx].title = trimmed
        Task {
            do {
                try await sessionService?.rename(id: id, title: trimmed)
            } catch {
                // 落盘失败回滚内存标题：不显示一个实际未保存的名称
                if let current = sessions.firstIndex(where: { $0.id == id }) {
                    sessions[current].title = previous
                }
                errorMessage = L.string("chat.rename.failed")
            }
        }
    }

    /// 隐藏/取消隐藏会话（列表过滤 + 持久化；按「显示隐藏对话」设置重新校验当前选择）
    func setSessionHidden(id: UUID, hidden: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        guard sessions[idx].isHidden != hidden else { return }
        sessions[idx].isHidden = hidden
        // 隐藏状态改变候选集合：按「显示隐藏对话」设置重新校验选择
        reconcileSelection()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.sessionService?.setHidden(id: id, hidden: hidden)
            } catch {
                // 落盘失败回滚内存隐藏态（用户其后又改过的不覆盖），再重新校验选择
                if let current = self.sessions.firstIndex(where: { $0.id == id }),
                   self.sessions[current].isHidden == hidden {
                    self.sessions[current].isHidden = !hidden
                }
                self.reconcileSelection()
                self.errorMessage = L.string("chat.hide.failed")
            }
        }
    }

    /// 置顶/取消置顶（F4）：列表置顶区优先展示，置顶状态随会话持久化
    func setSessionPinned(id: UUID, pinned: Bool) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let previous = sessions[idx].isPinned
        guard previous != pinned else { return }
        sessions[idx].isPinned = pinned
        guard pendingPinTargets.updateValue(pinned, forKey: id) == nil else { return }
        let service = sessionService
        Task { [weak self] in
            var persisted = previous
            defer { self?.pendingPinTargets[id] = nil }
            while let target = self?.pendingPinTargets[id], target != persisted {
                do {
                    guard let service else { throw SpaceServiceError.encodingFailed }
                    try await service.setPinned(id: id, isPinned: target)
                    persisted = target
                } catch {
                    guard let self else { return }
                    guard pendingPinTargets[id] == target else { continue }
                    guard let current = sessions.firstIndex(where: { $0.id == id }),
                          sessions[current].isPinned == target else { return }
                    sessions[current].isPinned = persisted
                    errorMessage = L.string("chat.pin.failed")
                    HubLogger.shared.error("Failed to persist pin state: \(HubLogger.safeErrorSummary(error))")
                    return
                }
            }
        }
    }

    /// 技能 alias 查找：命中返回 alias；无 alias 或缓存未就绪返回 nil（调用方回退技术名）。
    /// 缓存未就绪时先返回 nil 并异步补缓存，加载完成后 @Observable 触发重渲染
    func skillAlias(_ name: String) -> String? {
        if let cache = skillAliasCache,
           Date().timeIntervalSince(cache.loadedAt) < Self.skillAliasCacheTTL {
            return cache.map[name]
        }
        Task { await reloadSkillAliasCache() }
        return nil
    }

    private func reloadSkillAliasCache() async {
        guard let store = spaceScope.makeSkillStore() else { return }
        var map: [String: String] = [:]
        // 后台快照：别名缓存失效时不在主线程扫描技能目录
        for skill in await store.metadataSnapshot() where !skill.alias.isEmpty {
            map[skill.name] = skill.alias
        }
        skillAliasCache = (map, Date())
    }

    /// 智体显示名查找：入参为轨迹里的智体工具名（可含子代理内层工具后缀）。
    /// 命中返回昵称/名称；未命中或缓存未就绪返回 nil（调用方回退工具名 slug），
    /// 并异步补缓存，加载完成后 @Observable 触发重渲染
    func agentDisplayName(forToolName toolName: String) -> String? {
        guard spaceScope.isCurrent, spaceScope.space == space, let base = ChatView.agentToolBaseName(toolName) else { return nil }
        if let cache = agentDisplayNameCache,
           Date().timeIntervalSince(cache.loadedAt) < Self.agentDisplayNameCacheTTL {
            return cache.map[base]
        }
        guard !loadingAgentDisplayNames else { return nil }
        loadingAgentDisplayNames = true
        Task { [weak self] in await self?.reloadAgentDisplayNameCache() }
        return nil
    }

    private func reloadAgentDisplayNameCache() async {
        defer { loadingAgentDisplayNames = false }
        guard spaceScope.isCurrent, spaceScope.space == space, let service = spaceScope.makeAgentService() else { return }
        let agents = (try? await service.getAll()) ?? []
        guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == space else { return }
        // Tool names use stable agent IDs, not display names.
        var map: [String: String] = [:]
        for agent in agents {
            map[agent.toolName] = agent.displayName
        }
        agentDisplayNameCache = (map, Date())
    }
}
