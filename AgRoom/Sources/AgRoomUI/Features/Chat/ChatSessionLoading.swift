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

    /// 同一会话的后续读取接管加载标记。旧请求的异常和 defer 都不能影响新请求。
    private func beginMessageLoad(_ id: UUID, showProgress: Bool = true) -> UUID {
        let ticket = UUID()
        messageLoadGenerations[id] = ticket
        if showProgress { loadingMessageSessionIds.insert(id) }
        return ticket
    }

    func invalidateMessageLoad(_ id: UUID, ifOwnedBy ticket: UUID? = nil) {
        guard ticket == nil || messageLoadGenerations[id] == ticket else { return }
        messageLoadGenerations[id] = nil
        if loadingMessageSessionIds.contains(id) { loadingMessageSessionIds.remove(id) }
    }

    /// 首访只取尾页。相同会话的重复激活复用在途读取。
    func loadMessagesIfNeeded() async {
        guard !Task.isCancelled, spaceScope.isCurrent, let id = activeSessionId,
              sourceLoadingSessionID != id, !loadingMessageSessionIds.contains(id),
              let idx = sessions.firstIndex(where: { $0.id == id }),
              !sessions[idx].isMessagesLoaded else { return }
        let ticket = beginMessageLoad(id)
        defer { invalidateMessageLoad(id, ifOwnedBy: ticket) }
        let page = try? await sessionService?.getMessagePage(id: id)
        guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == space,
              messageLoadGenerations[id] == ticket,
              let current = sessions.firstIndex(where: { $0.id == id }),
              !sessions[current].isMessagesLoaded, !protectsLocalState(id) else { return }
        guard let page else {
            failedMessageLoadSessionIds.insert(id)
            return
        }
        applyMessagePage(page, at: current)
        lastMessageAccess[id] = Date()
        trimLoadedSessions()
        if activeSessionId == id { loadActiveTrace() }
    }

    /// 正文、版本与挂起快照必须来自同一次数据库读取。
    func applyMessagePage(_ page: LoadedMessagePage, at index: Int) {
        let id = sessions[index].id
        if activeSessionId == id { turnIndex.invalidate() }
        sessions[index].messages = page.messages
        sessions[index].messageOffset = page.offset
        sessions[index].restorationToken = page.restorationToken
        sessions[index].pendingConfirmation = page.pendingConfirmation
        sessions[index].pendingQuestion = page.pendingQuestion
        sessions[index].messageLoadHealth = page.health
        sessions[index].isMessagesLoaded = true
        failedMessageLoadSessionIds.remove(id)
        restorePendingInteractions(sessionID: id)
    }

    private func restorePendingInteractions(sessionID id: UUID) {
        guard let currentIdx = sessions.firstIndex(where: { $0.id == id }) else { return }
        // 恢复持久化的待确认展示快照；没有原审批句柄，只重建人工核对卡。
        // 会话已有运行上下文（挂起/后台运行中）：内存中的挂起态才是权威来源，
        // 此时不得把库里的旧快照叠加进来（否则作答会回灌到错误的引擎上）
        if let snapshot = sessions[currentIdx].pendingConfirmation,
           pendingConfirmations[id] == nil, pendingQuestions[id] == nil, !isSessionRunning(id),
           runState.current(for: id) == nil,
           sessions[currentIdx].messages.contains(where: { $0.id == snapshot.messageId }) {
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
           sessions[currentIdx].messages.contains(where: { $0.id == snapshot.messageId }) {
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
        let ticket = beginMessageLoad(id)
        defer { invalidateMessageLoad(id, ifOwnedBy: ticket) }
        do {
            let page = try await service.getMessagePage(id: id, before: before)
            guard !Task.isCancelled, messageLoadGenerations[id] == ticket,
                  let current = sessions.firstIndex(where: { $0.id == id }), sessions[current].messageOffset == before,
                  !protectsLocalState(id), sessions[current].restorationToken == page.restorationToken else { return }
            sessions[current].messages.insert(contentsOf: page.messages, at: 0)
            sessions[current].messageOffset = page.offset
            if page.health != .healthy { sessions[current].messageLoadHealth = page.health }
        } catch {
            guard !Task.isCancelled, messageLoadGenerations[id] == ticket, activeSessionId == id else { return }
            errorMessage = L.actionableError(error, fallbackKey: "error.database")
        }
    }

    /// 按 ID 安全查找会话（供视图层使用，避免下标访问）
    func session(id: UUID) -> ChatSession? {
        sessions.first(where: { $0.id == id })
    }

    /// 定位任务来源时补齐历史前缀，不以中间页替换可写会话，也不改变已选回答版本。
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

    /// 历史编辑、定位与分支需要补齐可写会话的完整前缀。
    func loadFullSession(id: UUID, expecting version: SessionRestoreVersion? = nil) async -> ChatSession? {
        guard !Task.isCancelled, let session = session(id: id),
              version.map({ $0.id == id && $0.token == session.restorationToken }) != false else { return nil }
        if session.isMessagesLoaded && session.messageOffset == 0 { return session }
        // 跨 await 只携带 id 与请求世代：期间会话可能被删除、重排，或被另一路径加载/运行改写；
        // 返回后重新定位并校验世代，绝不复用旧下标，也不覆盖已更新的内容
        let ticket = beginMessageLoad(id, showProgress: false)
        defer { invalidateMessageLoad(id, ifOwnedBy: ticket) }
        // fetch 能区分已删除会话与真实的空会话，读取失败时保留当前页。
        guard let result = try? await sessionService?.fetch(id: id),
              !Task.isCancelled, result.restorationToken == session.restorationToken else { return nil }
        // 目标已删除：停止写回
        guard let idx = sessions.firstIndex(where: { $0.id == id }),
              sessions[idx].restorationToken == result.restorationToken else { return nil }
        // 世代已变化（并发补载）或已被新运行加载：不复用本次结果覆盖当前内容
        guard messageLoadGenerations[id] == ticket, (!sessions[idx].isMessagesLoaded || sessions[idx].messageOffset > 0), !protectsLocalState(id) else {
            return sessions[idx].isMessagesLoaded && sessions[idx].messageOffset == 0 ? sessions[idx] : nil
        }
        applyFullHistory(result, at: idx)
        return sessions[idx]
    }

    private func applyFullHistory(_ result: ChatSession, at idx: Int) {
        if activeSessionId == sessions[idx].id { turnIndex.invalidate() }
        sessions[idx].messages = result.messages
        sessions[idx].messageOffset = 0
        sessions[idx].restorationToken = result.restorationToken
        sessions[idx].pendingConfirmation = result.pendingConfirmation
        sessions[idx].pendingQuestion = result.pendingQuestion
        sessions[idx].messageLoadHealth = result.messageLoadHealth
        sessions[idx].isMessagesLoaded = true
        failedMessageLoadSessionIds.remove(sessions[idx].id)
    }

    /// 修复活跃会话的损坏消息：坏行移入隔离区、可读行压实 seq，再重新加载。
    /// 修复后健康态回到 healthy，可继续正常对话；坏行原文仍保留在隔离表可溯源
    func repairActiveSessionCorruption() async {
        guard let id = activeSessionId, let session = session(id: id), !loadingMessageSessionIds.contains(id),
              session.messageLoadHealth != .healthy, let database = spaceScope.database else { return }
        let version = SessionRestoreVersion(id: id, token: session.restorationToken)
        let service = SessionService(databaseQueue: database, expectedRestoreVersion: version)
        let ticket = beginMessageLoad(id)
        defer { invalidateMessageLoad(id, ifOwnedBy: ticket) }
        do {
            let result = try await service.repairCorruptedMessages(sessionId: id)
            guard let loaded = try await service.fetch(id: id) else { throw SessionServiceError.recordDecodingFailed }
            guard messageLoadGenerations[id] == ticket, loaded.restorationToken == version.token,
                  let idx = sessions.firstIndex(where: { $0.id == id }),
                  sessions[idx].restorationToken == version.token else { return }
            // 修复已从零压实 seq。完整回读不能沿用修复前的尾页偏移。
            applyFullHistory(loaded, at: idx)
            guard activeSessionId == id, spaceScope.isCurrent else { return }
            loadActiveTrace()
            errorMessage = L.format(
                "chat.corruption.repaired",
                result.remainingCount,
                result.quarantinedCount
            )
        } catch {
            guard messageLoadGenerations[id] == ticket, activeSessionId == id, spaceScope.isCurrent else { return }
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

    func newSession(workspaceId: UUID? = nil, workflowHint: ChatMode = .chat, providerID: UUID? = nil) {
        var session = ChatSession(providerID: providerID ?? selectedChatModel(for: nil)?.id)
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

    /// 当前空间存在可安全追加草稿的活跃会话：保留原草稿、附件与权限边界，绝不自动发送。
    var canAppendDraftToActiveSession: Bool {
        guard let id = activeSessionId,
              let session = session(id: id),
              !session.isArchived,
              session.isMessagesLoaded,
              session.messageLoadHealth == .healthy,
              !isExecutionBlocked(id),
              !isComposingGoal,
              activeSkillGenerationOffer == nil else { return false }
        return true
    }

    /// 优先将跨模块引用内容追加到当前活跃对话草稿（保留既有输入、附件和会话权限）；
    /// 若当前无合适活跃会话或工作区冲突，则安全回退到新建独立草稿会话。
    @discardableResult
    func appendToActiveOrPrepareDraft(_ text: String, workspaceID: UUID? = nil, mode: ChatMode? = nil,
                                      isCurrent: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let originSpace = space
        await load()
        guard !Task.isCancelled, spaceScope.selectedSpace == originSpace, isCurrent(), isLoaded else { return false }
        if canAppendDraftToActiveSession,
           let id = activeSessionId,
           let session = session(id: id),
           workspaceID == nil || resolvedWorkspaceId(session.workspaceId) == workspaceID {
            let trimmedNew = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedNew.isEmpty else { return true }
            if inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inputText = text
            } else {
                inputText += "\n\n" + text
            }
            saveDraftForActive()
            return true
        }
        return await prepareProductDraft(text, workspaceID: workspaceID, mode: mode, isCurrent: isCurrent)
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
            var draft = ChatSession(workspaceId: workspace?.id.uuidString, providerID: selectedChatModel(for: nil)?.id)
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
