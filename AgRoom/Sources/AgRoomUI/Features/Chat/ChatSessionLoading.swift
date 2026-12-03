import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Draft Persistence

    /// 保存活跃会话草稿（输入框每次变更时调用；小字典写 UserDefaults 成本可忽略）
    func saveDraftForActive() {
        guard let id = activeSessionId else { return }
        if inputText.isEmpty {
            drafts[id] = nil
        } else {
            drafts[id] = inputText
        }
        persistDrafts()
    }

    func persistDrafts() {
        guard let draftDefaults else { return }
        Self.persist(drafts, to: draftsKey, defaults: draftDefaults)
    }

    /// 序列化草稿字典写入指定 UserDefaults 键（按空间隔离）
    static func persist(_ drafts: [UUID: String], to key: String, defaults: UserDefaults) {
        let raw = Dictionary(
            uniqueKeysWithValues: drafts.map { ($0.key.uuidString, $0.value) }
        )
        if let data = try? JSONEncoder().encode(raw) {
            defaults.set(data, forKey: key)
        }
    }

    /// 反序列化草稿字典；格式损坏返回 nil（与「空字典」区分，避免误当无草稿）
    private static func decodeDrafts(_ data: Data) -> [UUID: String]? {
        guard let raw = try? JSONDecoder().decode([String: String].self, from: data) else {
            return nil
        }
        var result: [UUID: String] = [:]
        for (key, value) in raw {
            if let uuid = UUID(uuidString: key) {
                result[uuid] = value
            }
        }
        return result
    }

    /// 载入本空间草稿。首次升级时把旧共享字典按「会话是否属于本空间」分流：
    /// 认领本空间会话的草稿，其余（另一空间或归属未知）留在原键的隔离恢复区，不猜测归属
    func loadDrafts(sessionIds: Set<UUID>) -> [UUID: String] {
        guard let defaults = draftDefaults else { return [:] }
        if let data = defaults.data(forKey: draftsKey), let map = Self.decodeDrafts(data) {
            return map
        }
        guard let legacyData = defaults.data(forKey: Self.legacyDraftsKey),
              let legacy = try? JSONDecoder().decode([String: String].self, from: legacyData) else {
            return [:]
        }
        var remaining = legacy
        var claimed: [UUID: String] = [:]
        for (key, value) in legacy {
            guard let uuid = UUID(uuidString: key), sessionIds.contains(uuid) else { continue }
            claimed[uuid] = value
            remaining[key] = nil
        }
        if !claimed.isEmpty {
            Self.persist(claimed, to: draftsKey, defaults: defaults)
        }
        if let data = try? JSONEncoder().encode(remaining) {
            defaults.set(data, forKey: Self.legacyDraftsKey)
        }
        return claimed
    }

    /// 活跃会话切换后的消息按需加载 + 待发送队列补续发
    func loadMessagesForActiveIfNeeded() async {
        await loadMessagesIfNeeded()
        await resumeQueueForActiveSession()
    }

    /// 按需加载活跃会话的完整消息（摘要会话首访/切换到时触发）
    func loadMessagesIfNeeded() async {
        guard let id = activeSessionId,
              sourceLoadingSessionID != id,
              let idx = sessions.firstIndex(where: { $0.id == id }),
              !sessions[idx].isMessagesLoaded else { return }
        messageLoadGenerations[id, default: 0] += 1
        let generation = messageLoadGenerations[id]
        loadingMessageSessionIds.insert(id)
        defer { loadingMessageSessionIds.remove(id) }
        // 带上健康态加载：区分「正常短会话」与「读坏后只剩几条」。
        // 读取失败则直接返回、不置 isMessagesLoaded：避免用空数组覆盖库内历史
        guard let result = try? await sessionService?.getMessagePage(id: id) else {
            failedMessageLoadSessionIds.insert(id)
            return
        }
        // 双重查找：加载期间会话可能被删除
        guard spaceScope.isCurrent && spaceScope.space == space, messageLoadGenerations[id] == generation, let currentIdx = sessions.firstIndex(where: { $0.id == id }), !sessions[currentIdx].isMessagesLoaded, !protectsLocalState(id) else { return }
        failedMessageLoadSessionIds.remove(id)
        sessions[currentIdx].messages = result.messages
        sessions[currentIdx].messageOffset = result.offset
        sessions[currentIdx].restorationToken = result.restorationToken
        sessions[currentIdx].pendingConfirmation = result.pendingConfirmation
        sessions[currentIdx].pendingQuestion = result.pendingQuestion
        lastMessageAccess[id] = Date()
        sessions[currentIdx].messageLoadHealth = result.health
        sessions[currentIdx].isMessagesLoaded = true
        restorePendingInteractions(sessionID: id)
        // 消息就绪后刷新右侧轨迹面板
        trimLoadedSessions()
        loadActiveTrace()
    }

    private func restorePendingInteractions(sessionID id: UUID) {
        guard let currentIdx = sessions.firstIndex(where: { $0.id == id }) else { return }
        // 恢复持久化的待确认展示快照；没有原审批句柄，只重建人工核对卡。
        // 会话已有运行上下文（挂起/后台运行中）：内存中的挂起态才是权威来源，
        // 此时不得把库里的旧快照叠加进来（否则作答会回灌到错误的引擎上）
        if let snapshot = sessions[currentIdx].pendingConfirmation,
           pendingConfirmations[id] == nil, pendingQuestions[id] == nil, !isSessionRunning(id),
           runState.current(for: id) == nil,
           locate(snapshot.messageId) != nil {
            pendingConfirmations[id] = PendingConfirmation(
                messageId: snapshot.messageId,
                toolName: snapshot.toolName,
                argumentsDisplay: snapshot.argumentsDisplay,
                changePreview: snapshot.changePreview,
                requirement: (snapshot.requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool))
                    .withAutoReviewReason("recovery_requires_confirmation")
            )
            recordRestoredConfirmation(sessionId: id)
        }
        // 恢复持久化的提问快照（重启前停在 ask_user 表单上的轮次，重建表单卡片）；
        // 同样要求会话无运行上下文（理由同上）
        if let snapshot = sessions[currentIdx].pendingQuestion,
           pendingQuestions[id] == nil, !isSessionRunning(id),
           runState.current(for: id) == nil,
           locate(snapshot.messageId) != nil {
            pendingQuestions[id] = PendingQuestion(
                messageId: snapshot.messageId,
                form: snapshot.form
            )
        }
    }

    /// 正文搜索候选补载：只加载「库内正文命中该查询」的会话消息，
    /// 不再为一次搜索把全部会话正文读进内存（旧实现走 getAll 全量加载并长期驻留）。
    /// 标题命中不需要正文，未加载的会话仍会被 `sessionMatches` 的标题分支命中
    func ensureMatchingMessagesLoaded(query: String) async {
        bodySearchQuery = query
        bodySearchMatches = []
        guard !query.isEmpty, let service = sessionService else { return }
        let ids = (try? await service.searchSessionIds(matching: query)) ?? []
        guard !Task.isCancelled, bodySearchQuery == query else { return }
        bodySearchMatches = Set(ids)
    }

    func loadEarlierMessages() async {
        guard let id = activeSessionId, let index = sessions.firstIndex(where: { $0.id == id }),
              sessions[index].messageOffset > 0, !loadingMessageSessionIds.contains(id), !protectsLocalState(id), let service = sessionService else { return }
        let before = sessions[index].messageOffset
        loadingMessageSessionIds.insert(id)
        defer { loadingMessageSessionIds.remove(id) }
        do {
            let page = try await service.getMessagePage(id: id, before: before)
            guard let current = sessions.firstIndex(where: { $0.id == id }), sessions[current].messageOffset == before,
                  !protectsLocalState(id), sessions[current].restorationToken == page.restorationToken else { return }
            sessions[current].messages.insert(contentsOf: page.messages, at: 0)
            sessions[current].messageOffset = page.offset
            if page.health != .healthy { sessions[current].messageLoadHealth = page.health }
        } catch { errorMessage = L.errorDescription(error) }
    }

    /// 按 ID 安全查找会话（供视图层使用，避免下标访问）
    func session(id: UUID) -> ChatSession? {
        sessions.first(where: { $0.id == id })
    }

    /// Explicit user navigation may load older messages, using the same guarded
    /// full-session loader as export. It never swaps a partial middle page into
    /// the writable conversation or changes the selected answer variation.
    @discardableResult
    func openTaskSource(sessionID: UUID, messageID: UUID? = nil) async -> Bool {
        let ticket = UUID(); sourceNavigationID = ticket
        sourceLoadingSessionID = nil
        await load()
        if session(id: sessionID) == nil { await refreshFromDatabase() }
        guard sourceNavigationID == ticket, !Task.isCancelled else { return false }
        guard let source = session(id: sessionID), !source.isHidden || showHiddenSessions else {
            errorMessage = L.string("product.tasks.source_unavailable"); return false
        }
        if errorMessage == L.string("product.tasks.source_unavailable") { errorMessage = nil }
        sourceMessageFocus = nil
        if messageID != nil { sourceLoadingSessionID = sessionID }
        defer { if sourceNavigationID == ticket { sourceLoadingSessionID = nil } }
        setSessionFilter(source.isArchived ? .archived : .active)
        activeSessionId = sessionID
        guard let messageID else { return true }
        if session(id: sessionID)?.messages.contains(where: { $0.id == messageID }) != true {
            _ = await loadFullSession(id: sessionID)
        }
        guard sourceNavigationID == ticket, activeSessionId == sessionID, !Task.isCancelled else { return false }
        guard session(id: sessionID)?.messages.contains(where: { $0.id == messageID }) == true else {
            if session(id: sessionID)?.isMessagesLoaded != true { failedMessageLoadSessionIds.insert(sessionID) }
            errorMessage = L.string("product.tasks.source_unavailable"); return false
        }
        failedMessageLoadSessionIds.remove(sessionID)
        restorePendingInteractions(sessionID: sessionID)
        loadActiveTrace()
        sourceMessageFocus = MessageFocus(sessionID: sessionID, messageID: messageID)
        return true
    }

    /// 导出用：按 ID 取完整会话（懒加载会话先补载消息并同步内存缓存）
    func loadFullSession(id: UUID, expecting version: SessionRestoreVersion? = nil) async -> ChatSession? {
        guard let session = sessions.first(where: { $0.id == id }) else { return nil }
        if session.isMessagesLoaded && session.messageOffset == 0 { return session }
        // 跨 await 只携带 id 与请求世代：期间会话可能被删除、重排，或被另一路径加载/运行改写；
        // 返回后重新定位并校验世代，绝不复用旧下标，也不覆盖已更新的内容
        messageLoadGenerations[id, default: 0] += 1
        let generation = messageLoadGenerations[id] ?? 0
        guard let result = try? await sessionService?.getMessagesDetailed(id: id),
              version.map({ $0.id == id && $0.token == result.restorationToken }) != false else { return nil }
        // 目标已删除：停止写回
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        // 世代已变化（并发补载）或已被新运行加载：不复用本次结果覆盖当前内容
        guard messageLoadGenerations[id] == generation, (!sessions[idx].isMessagesLoaded || sessions[idx].messageOffset > 0), !protectsLocalState(id) else {
            return sessions[idx].isMessagesLoaded && sessions[idx].messageOffset == 0 ? sessions[idx] : nil
        }
        sessions[idx].messages = result.messages
        sessions[idx].messageOffset = 0
        sessions[idx].restorationToken = result.restorationToken
        sessions[idx].pendingConfirmation = result.pendingConfirmation
        sessions[idx].pendingQuestion = result.pendingQuestion
        sessions[idx].messageLoadHealth = result.health
        sessions[idx].isMessagesLoaded = true
        return sessions[idx]
    }

    /// 修复活跃会话的损坏消息：坏行移入隔离区、可读行压实 seq，再重新加载。
    /// 修复后健康态回到 healthy，可继续正常对话；坏行原文仍保留在隔离表可溯源
    func repairActiveSessionCorruption() async {
        guard let id = activeSessionId, let service = sessionService else { return }
        do {
            let result = try await service.repairCorruptedMessages(sessionId: id)
            let loaded = try await service.getMessagesDetailed(id: id)
            guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
            sessions[idx].messages = loaded.messages
            sessions[idx].messageLoadHealth = loaded.health
            sessions[idx].isMessagesLoaded = true
            failedMessageLoadSessionIds.remove(id)
            loadActiveTrace()
            errorMessage = L.format(
                "chat.corruption.repaired",
                result.remainingCount,
                result.quarantinedCount
            )
        } catch {
            errorMessage = L.string("chat.corruption.repair_failed")
        }
    }

    /// 重试加载活跃会话消息（读取失败后由界面触发）
    func retryLoadActiveMessages() async {
        guard let id = activeSessionId,
              let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].isMessagesLoaded = false
        failedMessageLoadSessionIds.remove(id)
        await loadMessagesIfNeeded()
    }

    func newSession(workspaceId: UUID? = nil, workflowHint: ChatMode = .chat) {
        var session = ChatSession()
        // 新建对话继承当前工作区；工作流由首轮请求自动决定。
        session.workspaceId = (workspaceId ?? preferredWorkspaceId
            ?? workspaces.first(where: { $0.isDefault })?.id)?.uuidString
        if let id = resolvedWorkspaceId(session.workspaceId) {
            collapsedWorkspaceIds.remove(id)
        }
        session.mode = workflowHint
        session.autoReviewEnabled = preferredAutoReview
        session.allowsHostExecution = preferredHostExecution
        preferredHostExecution = false
        session.dataPolicy = preferredDataPolicy
        preferredDataPolicy = .configuredServices
        session.permissionMode = preferredPermissionMode
        preferredPermissionMode = DispatcherSettings.defaultPermissionMode
        preferredAutoReview = false
        sessions.insert(session, at: 0)
        activeSessionId = session.id
    }

    /// Reuse and follow-up routes prepare a separate, recoverable conversation.
    /// Keep unassigned input and unsent files with their original draft, and
    /// never send or carry source-task approval into the new request.
    @discardableResult
    func prepareProductDraft(_ text: String, workspaceID: UUID? = nil, mode: ChatMode? = nil,
                             isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let ticket = UUID(); productDraftPreparationID = ticket
        let originSpace = space
        func current() -> Bool {
            !Task.isCancelled && productDraftPreparationID == ticket && spaceScope.selectedSpace == originSpace && isCurrent()
        }
        do {
            guard let sessionService else { throw SpaceServiceError.encodingFailed }
            await load()
            guard current(), isLoaded else { return false }
            if activeSessionId == nil, !inputText.isEmpty || !pendingAttachments.isEmpty {
                let previousText = inputText
                newSession(); claimUnassignedMemoryChoice(); inputText = previousText; saveDraftForActive()
            }
            let previousID = activeSessionId, previousText = inputText, previousFiles = pendingAttachments
            func unchanged() -> Bool {
                current() && activeSessionId == previousID && inputText == previousText && pendingAttachments == previousFiles
            }
            if let previousID, let previous = session(id: previousID), previous.messages.isEmpty,
               !previousText.isEmpty || !previousFiles.isEmpty {
                try await sessionService.save(previous)
                guard unchanged() else { return false }
            }
            let workspace = taskWorkspace(id: workspaceID?.uuidString) ?? workspaces.first(where: \.isDefault)
            var draft = ChatSession()
            draft.workspaceId = workspace?.id.uuidString
            draft.mode = mode ?? .chat
            draft.autoReviewEnabled = preferredAutoReview
            draft.allowsHostExecution = preferredHostExecution
            draft.dataPolicy = preferredDataPolicy
            draft.permissionMode = preferredPermissionMode
            try await sessionService.save(draft)
            guard unchanged() else { return false }
            preferredHostExecution = false
            preferredDataPolicy = .configuredServices
            preferredPermissionMode = DispatcherSettings.defaultPermissionMode
            preferredAutoReview = false
            setSessionFilter(.active)
            if let index = sessions.firstIndex(where: { $0.id == draft.id }) { sessions[index] = draft }
            else { sessions.insert(draft, at: 0) }
            activeSessionId = draft.id
            inputText = text; saveDraftForActive()
            return true
        } catch {
            if current() { errorMessage = L.errorDescription(error) }
            return false
        }
    }
}
