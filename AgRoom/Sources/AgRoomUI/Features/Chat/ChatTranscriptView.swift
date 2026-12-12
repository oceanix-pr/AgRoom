import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatScrollState.ReadingReflowTarget {
    @MainActor
    func restore(using proxy: ScrollViewProxy, position: Binding<ScrollPosition>) {
        switch self {
        case .message(let id, let anchor):
            proxy.scrollTo(id, anchor: UnitPoint(x: 0, y: anchor))
        case .offset(let y):
            position.wrappedValue.scrollTo(y: y)
        }
    }
}

extension ChatView {

    var activeSession: ChatSession? {
        guard let id = viewModel.activeSessionId else { return nil }
        return viewModel.sessions.first(where: { $0.id == id })
    }

    func tokenTotalsLabel(_ totals: (input: Int, output: Int)) -> some View {
        ChatTokenUsageLabel(input: totals.input, output: totals.output, isSessionTotal: true)
            .foregroundColor(.secondary)
            .fixedSize()
    }

    /// Resolve adjacent question/answer pairs once per snapshot. Rows retain
    /// only message IDs, so a page prepend cannot leave stale array indices.
    static func displayedQuestionOverrides(in messages: [ChatMessage]) -> [UUID: String] {
        var overrides: [UUID: String] = [:]
        for index in messages.indices.dropFirst() {
            guard let versions = messages[index].variations, messages[index].role != .user,
                  messages[index - 1].role == .user else { continue }
            let selected = messages[index].activeVariationIndex
            guard versions.indices.contains(selected) else { continue }
            let question = versions[selected].question
            if question != messages[index - 1].content {
                overrides[messages[index - 1].id] = question
            }
        }
        return overrides
    }

    /// 损坏消息提示条：说明部分消息无法读取、发送已暂停，并提供修复入口。
    /// 只描述状态与后果，不回显任何消息正文
    private func corruptionBanner(session: ChatSession) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(L.string("chat.corruption.title"))
                    .font(.callout.weight(.semibold))
                Text(L.string("chat.corruption.detail"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button(L.string("chat.corruption.repair")) {
                    Task { await viewModel.repairActiveSessionCorruption() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.id != viewModel.activeSessionId)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// 通用状态提示条：说明当前状态并提供单一动作（重试）
    private func statusBanner(
        icon: String,
        titleKey: String,
        detailKey: String,
        reason: String? = nil,
        actionKey: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(L.string(titleKey))
                    .font(.callout.weight(.semibold))
                Text(L.string(detailKey))
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
                Button(L.string(actionKey), action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    struct KnowledgeSourceTarget: Identifiable {
        let item: KnowledgeItem?
        let citation: KnowledgeCitation
        let history: KnowledgeHistoryService
        var id: String { citation.id }
    }

    @ViewBuilder
    private func messageAccessories(_ message: ChatMessage, in session: ChatSession) -> some View {
        if let workspace = viewModel.taskWorkspace(id: session.workspaceId) {
            let drafts = (message.trace ?? []).filter { $0.succeeded && $0.toolName == "goal_draft" }
                .compactMap { try? GoalDraftReceipt.read($0.resultFull ?? $0.resultPreview, space: viewModel.space,
                    sessionID: session.id, workspaceID: workspace.id) }
            ForEach(drafts) { draft in
                VStack(alignment: .leading, spacing: 6) {
                    Label(draft.definition.title, systemImage: "target").font(.headline)
                    Text(L.string("goal.draft.inert")).font(.caption).foregroundStyle(.secondary)
                    Button(L.string("goal.draft.preview")) {
                        goalEditor = .init(sessionID: session.id, definition: draft.definition, draftID: draft.id)
                    }.disabled(viewModel.isSessionRunning(session.id) || viewModel.activeGoal?.status.isTerminal == false)
                }.padding(12).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        ScheduledDraftCards(message: message, space: viewModel.space)
        WorkspaceFolderDraftCards(message: message, session: session, spaceScope: spaceScope, model: viewModel)
        NativeAppDraftInlineCards(message: message, sessionID: session.id, spaceScope: spaceScope, space: viewModel.space)
            .frame(maxWidth: MeetLayout.artifactListMaxWidth, alignment: .leading)
        let teamTaskID = message.contextReport?.teamTaskID ?? (message.trace ?? []).last(where: { $0.evidence?.teamRun != nil })?.evidence?.teamRun?.taskID
        if let teamTaskID {
            TeamWriteChangesInlineCard(spaceScope: spaceScope, space: viewModel.space, taskID: teamTaskID)
                .frame(maxWidth: MeetLayout.artifactListMaxWidth, alignment: .leading)
        }
        // 多智体写入已由 TeamWriteChangesInlineCard 展示行级 Diff 与受控回滚，避免同轮出现双文件变更卡与双套撤销/回滚口径。
        let rawArtifacts = (message.trace ?? []).flatMap(\.allArtifacts)
        let artifacts = teamTaskID == nil ? rawArtifacts : rawArtifacts.filter { $0.sourceTool != "team_write" }
        if !artifacts.isEmpty {
            TaskResultArtifactsView(artifacts: artifacts, roots: viewModel.artifactRoots(forMessageID: message.id),
                store: spaceScope.makeArtifactStore(),
                undoScope: viewModel.editUndoScope(sessionID: session.id, runID: message.taskRun?.id, status: message.runStatus),
                canConfirmUndo: viewModel.canConfirmEditUndo, onUse: { _ in
                Task { await viewModel.recordProductEvent(.artifactUsed, taskID: message.taskRun?.id ?? message.sourceTaskRunID ?? message.id) }
            }, onContinueSnapshot: { artifact, url in
                let source = activeSession
                Task {
                    if await viewModel.prepareArtifactContinuation(artifact, sessionID: source?.id,
                        workspaceID: source?.workspaceId, mode: source?.mode, snapshot: url) { isComposerFocused = true }
                }
            }) { artifact in
                let source = activeSession
                Task {
                    if await viewModel.prepareArtifactContinuation(artifact, sessionID: source?.id,
                        workspaceID: source?.workspaceId, mode: source?.mode) { isComposerFocused = true }
                }
            }
        }
        let citations = KnowledgeCitation.used(in: message.content, candidates: (message.trace ?? []).flatMap { $0.citations ?? [] })
        if !citations.isEmpty {
            DisclosureGroup(L.string("product.knowledge.sources")) {
                ForEach(citations.reduce(into: [KnowledgeCitation]()) { result, item in
                    if !result.contains(where: { $0.id == item.id }) { result.append(item) }
                }) { citation in
                    Button(citation.title + " · " + L.format("product.knowledge.passage", citation.passage)) {
                        openKnowledgeSource(citation, sessionID: session.id)
                    }.buttonStyle(.link)
                }
            }.font(.caption)
        }
    }

    private func openKnowledgeSource(_ citation: KnowledgeCitation, sessionID: UUID) {
        let space = viewModel.space
        guard spaceScope.isCurrent && spaceScope.space == space, viewModel.activeSessionId == sessionID, let service = spaceScope.makeKnowledgeService() else { return }
        Task {
            do {
                let item = try await service.get(id: citation.itemID)
                guard !Task.isCancelled, viewModel.space == space, viewModel.activeSessionId == sessionID, spaceScope.isCurrent && spaceScope.space == space else { return }
                if item != nil || citation.excerpt != nil {
                    knowledgeSource = KnowledgeSourceTarget(item: item, citation: citation, history: KnowledgeHistoryService(service: service, space: space))
                } else { viewModel.errorMessage = L.string("product.knowledge.missing") }
            } catch {
                if viewModel.space == space, viewModel.activeSessionId == sessionID, spaceScope.isCurrent && spaceScope.space == space { viewModel.errorMessage = L.actionableError(error, fallbackKey: "knowledge.error.operation") }
            }
        }
    }

    private func modelChangeMarker(_ change: TurnModelChange) -> some View {
        let text = change.previous.modelID == change.current.modelID
            ? L.format("chat.model.channel_changed", change.current.modelID)
            : L.format("chat.model.changed", change.previous.modelID, change.current.modelID)
        return HStack(spacing: 12) {
            Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1)
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
            Rectangle().fill(Color.secondary.opacity(0.2)).frame(height: 1)
        }
        .font(MeetTypography.secondary)
        .foregroundStyle(.secondary)
        .padding(.vertical, 4)
        .help(change.previous.chatModelHelp + "\n→\n" + change.current.chatModelHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(text))
        .accessibilityIdentifier("chat.model.change")
    }

    /// 消息列表：全程按 ID 安全查找，绝不捕获数组下标
    /// （删除会话后数组收缩，旧 onChange 闭包若持有下标会越界崩溃）
    func messageList(session: ChatSession, proxy: ScrollViewProxy) -> some View {
        let sessionId = session.id
        let markdownContext = viewModel.markdownContext(for: session)
        let searchHitIds = Set(sessionSearchHits(in: session).map(\.id))
        // Compare only loaded, adjacent rounds. Loading an earlier page recomputes its boundary.
        let modelChanges = TurnModelChange.markers(in: session.messages)
        let questionOverrides = Self.displayedQuestionOverrides(in: session.messages)
        let turns = viewModel.turnIndex.update(session)
        return ScrollView {
            ChatTranscriptRows(messageCount: session.messages.count) {
                if session.messageOffset > 0 {
                    Button(L.string("chat.history.load_earlier")) { Task { await viewModel.loadEarlierMessages() } }
                        .disabled(viewModel.isRunningHere)
                }
                if session.messageLoadHealth != .healthy {
                    corruptionBanner(session: session)
                }
                if session.id == viewModel.activeSessionId {
                    if viewModel.isActiveSessionLoadFailed {
                        statusBanner(
                            icon: "arrow.clockwise.circle",
                            titleKey: "chat.load.failed.title",
                            detailKey: "chat.load.failed.detail",
                            actionKey: "chat.load.failed.retry",
                            action: { Task { await viewModel.retryLoadActiveMessages() } }
                        )
                    } else if viewModel.isActiveSessionPersistFailed {
                        statusBanner(
                            icon: "exclamationmark.icloud",
                            titleKey: "chat.persist.failed.title",
                            detailKey: "chat.persist.failed.detail",
                            reason: viewModel.activeSessionPersistFailureReason,
                            actionKey: "chat.persist.failed.retry",
                            action: { Task { await viewModel.retryPersistActiveSession() } }
                        )
                    }
                }
                ForEach(session.messages) { message in
                    // 气泡与附属内容包在同一个容器内，由消息 ID 标识：
                    // 搜索按 ID 定位时不会只停在气泡上，成果卡/知识来源随消息一起出现
                    VStack(alignment: .leading, spacing: 12) {
                        if let change = modelChanges[message.id] {
                            modelChangeMarker(change)
                        }
                        messageBubbleRow(
                            message: message,
                            questionOverride: questionOverrides[message.id],
                            in: session,
                            markdownContext: markdownContext,
                            isSearchHit: searchHitIds.contains(message.id)
                        )
                        if message.role != .user {
                            messageAccessories(message, in: session)
                        }
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == "knowledge" else { return .systemAction }
                        let used = KnowledgeCitation.used(in: message.content, candidates: (message.trace ?? []).flatMap { $0.citations ?? [] })
                        guard let citation = used.first(where: { $0.matches(url) }) else { return .discarded }
                        openKnowledgeSource(citation, sessionID: session.id)
                        return .handled
                    })
                    .id(message.id)
                    .background {
                        if viewModel.sourceMessageFocus?.messageID == message.id {
                            RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08))
                        }
                    }
                    .onGeometryChange(for: CGRect.self) { geometry in
                        geometry.frame(in: .named("chatReadingViewport"))
                    } action: { _, frame in
                        scrollState.recordMessageFrame(frame, id: message.id)
                        if scrollState.hasReadingAnchor { scheduleScrollFlush(proxy: proxy, sessionId: sessionId) }
                    }
                    .onDisappear { scrollState.forgetMessageFrame(message.id) }
                }
            }
            .padding([.leading, .top])
            .padding(.trailing, turns.count >= 2 ? (ComposerLayout.outerInset + ComposerLayout.innerInset + ComposerLayout.arrowWidth + 8) : ComposerLayout.outerInset)
            .padding(.bottom, 24)
        }
        .coordinateSpace(name: "chatReadingViewport")
        .scrollPosition($scrollPosition)
        .onChange(of: readingPointSize) { _, _ in
            scrollState.beginReadingReflow()
            if scrollState.isFollowingBottom { scrollState.request(.layoutCorrection) }
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        }
        // 会话切换时重建滚动视图：残留偏移不跨会话串台（否则旧偏移超出新内容边界时
        // LazyVStack 视口外不渲染任何行，页面空白、内容“飘到最上面”）
        .id(session.id)
        .task(id: viewModel.sourceMessageFocus?.id) {
            guard let focus = viewModel.sourceMessageFocus, focus.sessionID == sessionId,
                  session.messages.contains(where: { $0.id == focus.messageID }) else { return }
            await Task.yield()
            guard !Task.isCancelled, viewModel.sourceMessageFocus?.id == focus.id,
                  viewModel.activeSessionId == sessionId else { return }
            jumpToSearchHit(focus.messageID)
        }
        // 默认锚点按角色拆分：只负责初始位置与短内容对齐；
        // 尺寸变化不再由默认锚点接管，后续跟随统一交给 `ChatScrollState` 的滚动请求。
        // 这样内容增高、视口收缩都不会绕过跟随判定把用户从历史位置拉走
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        .onAppear {
            // 进入页面 / 会话切换后重建滚动区：清空几何快照与跟随状态。
            // 离开页面时未执行的滚动任务已按请求世代失效，不能影响重建后的新会话
            scrollState.bindSession(sessionId, reset: true)
            showScrollToBottom = false
            activeTurnID = turns.last?.id
            // 首次布局前先请求回底，后续几何回调在异步内容排版后校正。
            scrollState.request(.layoutCorrection)
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        }
        // 几何回调只收集数据、合并请求；观察态与滚动一律延后到下一次主线程轮次
        .onScrollGeometryChange(for: ChatScrollGeometry.self) { geometry in
            ChatScrollGeometry(
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.containerSize.height,
                offsetY: geometry.contentOffset.y,
                insetBottom: geometry.contentInsets.bottom
            )
        } action: { _, newValue in
            guard scrollState.ingest(newValue) else { return }
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        }
        // 只有真实用户操作才改变跟随意图；程序滚动与异步排版造成的位移不算主动上翻
        .onScrollPhaseChange { _, newPhase in
            handleScrollPhase(newPhase, proxy: proxy, sessionId: sessionId)
        }
        // 跟随状态不跨会话残留（否则新会话首次 onChange(count) 被拦截、不回底）
        .onChange(of: viewModel.activeSessionId) { _, newValue in
            scrollState.bindSession(newValue)
            showScrollToBottom = false
            activeTurnID = nil
        }
        // 拖动分栏时正文暂时保持原宽，回底按钮随可见视口和输入框移动。
        .modifier(ChatTranscriptViewport())
        .overlay(alignment: .trailing) {
            if turns.count >= 2 {
                ChatTurnNavigator(
                    turns: turns,
                    activeTurnID: activeTurnID,
                    edge: .trailing,
                    railWidth: ComposerLayout.arrowWidth,
                    onSelect: { jumpToTurn($0) }
                )
                .padding(.trailing, ComposerLayout.outerInset + ComposerLayout.innerInset)
                .padding(.vertical, 48)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showScrollToBottom {
                Button {
                    // 点击回底时恢复跟随，并定位到滚动容器的底边。
                    scrollState.returnToBottom()
                    scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
                } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .meetIcon(.prominent)
                        .frame(width: ComposerLayout.arrowWidth)
                        .foregroundColor(.accentColor)
                        .shadow(radius: 2)
                }
                .buttonStyle(.plain)
                .help(L.string("chat.scroll_bottom"))
                .padding(.trailing, ComposerLayout.outerInset + ComposerLayout.innerInset)
                .padding(.bottom, 12)
                .transition(.opacity)
            }
        }
        .onChange(of: session.messages.count) { _, _ in
            // 用户主动上翻 / 正在滚动时不强制回底；新消息的高度变化会在停手后
            // 由几何回调和 settle() 补校正
            guard scrollState.canExecute(.newMessage) else { return }
            scrollState.request(.newMessage)
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        }
        .onChange(of: session.messages.last?.content) { _, _ in
            // 流式正文增长：合并高频请求，无动画跟随
            if !scrollState.isFollowingBottom, !scrollState.hasReadingAnchor {
                scrollState.beginReadingReflow()
            }
            guard scrollState.canExecute(.contentGrowth) else { return }
            scrollState.request(.contentGrowth)
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        }
    }

    /// 合并所有滚动入口：同一轮布局只排一个延后任务，执行前核对会话身份与请求世代。
    ///
    /// 几何回调和事件回调都走这里，避免各自的 `scrollTo` 在同一帧里互相覆盖；
    /// 任务执行时重新取一次待执行请求，期间到达的新请求自然合并。
    func scheduleScrollFlush(proxy: ScrollViewProxy, sessionId: UUID) {
        guard scrollState.beginFlush() else { return }
        let generation = scrollState.generation
        Task { @MainActor in
            scrollState.endFlush()
            guard scrollState.isCurrent(sessionID: sessionId, generation: generation),
                  viewModel.activeSessionId == sessionId else { return }

            // 观察态延后一拍同步：布局回调里直接写会让窗口在更新约束途中再次请求更新约束
            syncScrollButtonVisibility()
            syncActiveTurnIndicator(for: sessionId)
            if let target = scrollState.readingReflowTarget() {
                target.restore(using: proxy, position: $scrollPosition)
                return
            }
            guard let request = scrollState.takePendingRequest() else { return }
            // 请求排队后用户可能已开始滚动 / 上翻 / 触发新的滚动动画：
            // 执行前按最新状态复核，避免迟到的自动回底覆盖用户操作
            guard scrollState.canExecute(request) else { return }
            if let geometry = scrollState.lastGeometry {
                // 复现日志只记录几何数值、滚动原因与跟随状态，不记录消息正文
                HubLogger.shared.debug(
                    "Chat scroll: reason=\(request) content=\(Int(geometry.contentHeight))"
                        + " viewport=\(Int(geometry.viewportHeight)) offset=\(Int(geometry.offsetY))"
                        + " insetBottom=\(Int(geometry.insetBottom)) distance=\(Int(geometry.distanceFromBottom))"
                        + " pastBottom=\(geometry.isPastBottom) following=\(scrollState.isFollowingBottom)"
                )
            }
            if request.isAnimated {
                withAccessibleAnimation(.easeOut(duration: 0.2), reduceMotion: reduceMotion) {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            } else {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
    }

    /// 用户滚动阶段：跟踪/交互/减速期间结合几何位置判定暂停或恢复跟随。
    private func handleScrollPhase(_ phase: ScrollPhase, proxy: ScrollViewProxy, sessionId: UUID) {
        switch phase {
        case .tracking, .interacting, .decelerating:
            scrollState.beginUserInteraction()
        case .idle:
            scrollState.endUserInteraction()
            scrollState.setAnimatingScroll(false)
            // 停稳后复查一次：动画被内容变化打断时补校正，并同步按钮可见性
            scrollState.settle()
            scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
        case .animating:
            // 程序自身动画滚动：不当作主动上翻，也不在此期间排队自动校正
            scrollState.setAnimatingScroll(true)
        }
    }

    /// 回底按钮可见性：只在判定变化时写入观察态。
    private func syncScrollButtonVisibility() {
        let visible = scrollState.isButtonVisible
        guard visible != showScrollToBottom else { return }
        withAccessibleAnimation(.easeOut(duration: 0.15), reduceMotion: reduceMotion) {
            showScrollToBottom = visible
        }
    }

    /// 同步左侧轮次导航高亮：复用既有消息几何缓存，仅在所属轮次变化时更新观察态。
    private func syncActiveTurnIndicator(for sessionId: UUID) {
        guard let session = viewModel.sessions.first(where: { $0.id == sessionId }) else { return }
        let turns = viewModel.turnIndex.update(session)
        guard turns.count >= 2 else {
            if activeTurnID != nil { activeTurnID = nil }
            return
        }
        let target: UUID?
        if scrollState.isFollowingBottom {
            target = turns.last?.id
        } else {
            let visibleID = scrollState.currentVisibleMessageID()
            target = viewModel.turnIndex.owner(of: visibleID) ?? activeTurnID ?? turns.last?.id
        }
        guard target != activeTurnID else { return }
        activeTurnID = target
    }

    /// 点击左侧轮次快捷项：暂停底部跟随并平滑跳转到该轮用户问句顶部。
    private func jumpToTurn(_ turnID: UUID) {
        scrollState.beginSearchJump()
        activeTurnID = turnID
        withAccessibleAnimation(.easeOut(duration: 0.22), reduceMotion: reduceMotion) {
            scrollPosition.scrollTo(id: turnID, anchor: .top)
        }
    }

    /// 会话内搜索定位：暂停跟随，并作废在途的自动回底，避免下一段流式输出把用户拉走。
    func jumpToSearchHit(_ messageID: UUID) {
        scrollState.beginSearchJump()
        scrollPosition.scrollTo(id: messageID, anchor: .center)
    }

    /// 一键将助手回答沉淀为当前空间的快捷笔记，完成后以轻提示条反馈而不打断当前对话。
    private func saveMessageAsNote(_ text: String) {
        let space = viewModel.space
        guard spaceScope.isCurrent, spaceScope.space == space,
              let store = spaceScope.makeNoteStore() else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                _ = try await store.createQuickNote(text: trimmed, image: nil, imageName: "", imageTitle: "")
                guard !Task.isCancelled, viewModel.space == space, spaceScope.isCurrent else { return }
                noteSavedToastVisible = true
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    if noteSavedToastVisible { noteSavedToastVisible = false }
                }
            } catch {
                guard !Task.isCancelled, viewModel.space == space else { return }
                viewModel.errorMessage = L.actionableError(error, fallbackKey: "error.database")
            }
        }
    }

    /// 将单条助手回答预填为知识库草稿，经预览确认后存入当前空间知识库。
    private func messageBubbleRow(
        message: ChatMessage,
        questionOverride: String?,
        in session: ChatSession,
        markdownContext: MarkdownSourceContext,
        isSearchHit: Bool
    ) -> some View {
        let sessionId = session.id
        let isRunningMessage = viewModel.isSessionRunning(sessionId)
            && message.content.isEmpty
            && message.role == .assistant
        let liveTeamTaskID: UUID? = viewModel.liveTeamTaskIDByMessage[message.id]
            ?? (viewModel.activeRun?.messageID == message.id ? viewModel.activeRun?.engine?.requestReport.teamTaskID : nil)
        let isActiveRunMessage = viewModel.activeRun?.messageID == message.id && (isRunningMessage || viewModel.streamingMessageId == message.id)
        let liveBudgetProvider: (@MainActor () -> ExecutionBudgetCheckpoint?)? = isActiveRunMessage
            ? { @MainActor in viewModel.activeRun?.engine?.budgetCheckpointSnapshot }
            : nil
        let liveBudgetStatus: (spent: Int, max: Int)? = {
            guard isRunningMessage || viewModel.streamingMessageId == message.id,
                  taskBudget.enabled, taskBudget.maxTokens > 0 else { return nil }
            let checkpoint = viewModel.activeRun?.messageID == message.id
                ? viewModel.activeRun?.engine?.budgetCheckpointSnapshot
                : nil
            let spent = checkpoint?.spentTokens ?? ((message.inputTokens ?? 0) + (message.outputTokens ?? 0))
            return (spent: spent, max: checkpoint?.maxTokens ?? taskBudget.maxTokens)
        }()
        let costEstimate: (detail: String, compact: String)? = {
            guard message.role == .assistant,
                  let input = message.inputTokens, let output = message.outputTokens,
                  let modelID = message.modelSnapshot?.modelID,
                  !CloudProvider.isImageGenerationModel(modelID),
                  let price = composerPreferences.snapshot.modelPrices.first(where: { $0.model == modelID && $0.isValid }) else {
                return nil
            }
            let amount = (Double(input) * price.inputPerMillion + Double(output) * price.outputPerMillion) / 1_000_000
            let formatted = "\(price.currency) \(String(format: "%.4f", amount))"
            return (L.format("chat.tokens.estimated_cost", formatted), "≈ \(formatted)")
        }()
        let alternateModel: ChatModelChoice? = {
            let currentID = viewModel.selectedChatModel(for: sessionId)?.id
            return viewModel.chatModels.first { $0.id != currentID }
        }()
        return MessageBubble(
            message: message,
            space: viewModel.space,
            streamingBuffer: viewModel.streamingBuffer(for: message.id),
            isRunning: isRunningMessage,
            isStreaming: viewModel.streamingMessageId == message.id,
            generationRate: viewModel.generationRate(forMessage: message.id),
            markdownContext: markdownContext,
            isSearchHit: isSearchHit,
            isBusy: !viewModel.canEditAnswers(in: sessionId),
            questionOverride: questionOverride,
            skillAliasProvider: { viewModel.skillAlias($0) },
            agentDisplayNameProvider: { viewModel.agentDisplayName(forToolName: $0) },
            onOpenTrace: { messageId, trace in viewModel.openTrace(messageID: messageId, trace: trace) },
            onRetryAnswer: { messageId in
                let answer = session.messages.first(where: { $0.id == messageId })
                let hasSucceededTools = (answer?.trace ?? []).contains(where: \.succeeded)
                if let answer, hasSucceededTools {
                    retryTarget = answer
                } else {
                    viewModel.retryAnswer(messageId: messageId)
                }
            },
            onResendEdited: { messageId, newText in
                viewModel.resendEdited(messageId: messageId, newText: newText)
            },
            onSwitchVariation: { messageId, index in
                viewModel.switchVariation(messageId: messageId, to: index)
            },
            onSaveAsNote: { text in
                saveMessageAsNote(text)
            },
            onSaveAsKnowledge: { text in
                saveMessageAsKnowledge(text)
            },
            onCreateSchedule: { messageId in
                createScheduleDraft(for: messageId, in: session)
            },
            onForkFromHere: { messageId in
                Task { await viewModel.forkSession(fromMessageID: messageId) }
            },
            onCreateApp: { text in
                createAppDraft(from: text)
            },
            liveTeamTaskID: liveTeamTaskID,
            liveTeamTaskLoader: { taskID in
                guard spaceScope.isCurrent, spaceScope.space == viewModel.space,
                      let store = spaceScope.makeTeamTaskStore() else { return nil }
                return try? await store.task(id: taskID)
            },
            liveBudgetStatus: liveBudgetStatus,
            liveBudgetProvider: liveBudgetProvider,
            liveBackgroundStatusProvider: {
                viewModel.backgroundRunCapability(forSession: session.id)
            },
            estimatedCostText: costEstimate?.detail,
            compactCostText: costEstimate?.compact,
            onOpenCollaboration: {
                viewModel.openPanel(tab: .collaboration)
            },
            onOpenBudget: {
                showingTaskBudget = true
            },
            onOpenProviderSettings: {
                ProductRoute.post(.init(space: viewModel.space, page: HubNavItem.settings.rawValue, settingsTab: .providers))
            },
            onSummarizeAndNewChat: {
                showSummaryConfirmation = true
            },
            onReauthorizeWorkspace: activeWorkspace.flatMap { workspace in
                workspace.isDefault ? nil : { reauthorizeWorkspace(workspace) }
            },
            onSwitchModelAndRetry: alternateModel.map { fallback in
                {
                    viewModel.chooseProvider(fallback.id, for: sessionId)
                    viewModel.retryAnswer(messageId: message.id)
                }
            }
        )
    }

    private func saveMessageAsKnowledge(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let firstLine = trimmed.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#>* - \t")) }
            .first(where: { !$0.isEmpty }) ?? L.string("chat.new")
        let title = firstLine.count > 48 ? String(firstLine.prefix(48)) + "…" : firstLine
        knowledgeDraftToSave = KnowledgeItem(
            title: title,
            content: trimmed,
            kind: .document,
            tags: ["Chat"]
        )
    }

    /// 一键将当前轮次的用户指令打包为定时任务草稿，交由定时任务页复核保存。
    private func createScheduleDraft(for assistantMessageID: UUID, in session: ChatSession) {
        let space = viewModel.space
        guard let index = session.messages.firstIndex(where: { $0.id == assistantMessageID }) else { return }
        let prompt = session.messages[..<index]
            .reversed()
            .first(where: { $0.role == .user })?
            .content
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let effectivePrompt = prompt.isEmpty
            ? session.messages[index].content.trimmingCharacters(in: .whitespacesAndNewlines)
            : prompt
        guard !effectivePrompt.isEmpty else { return }
        let collapsed = effectivePrompt
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let name = collapsed.count > 36 ? String(collapsed.prefix(36)) + "…" : collapsed
        let task = ScheduledTask(
            name: name,
            prompt: String(effectivePrompt.prefix(20_000)),
            schedule: .init(rule: .daily(hour: 9, minute: 0), timeZoneIdentifier: TimeZone.current.identifier)
        )
        let draft = ScheduledTaskDraft(space: space, task: task)
        ProductRoute.post(.init(space: space, page: "scheduled", scheduledDraft: draft))
    }

    /// 一键将当前回答的结构化内容以结构化引用芯片打包为原生小应用设计草稿，避免大段文本灌满输入框。
    private func createAppDraft(from text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let truncated = trimmed.count > 4_000
        let excerpt = truncated ? String(trimmed.prefix(4_000)) : trimmed
        let titleSeed = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#>* -|\t ")) }
            .first(where: { !$0.isEmpty }) ?? L.string("chat.action.create_app")
        let title = titleSeed.count > 42 ? String(titleSeed.prefix(42)) + "…" : titleSeed
        let reference = ChatMessageReference(
            kind: "conversation",
            title: title,
            content: excerpt,
            truncated: truncated
        )
        ProductRoute.open(
            space: viewModel.space,
            page: "chat",
            draft: L.string("chat.action.create_app.short_prompt"),
            references: [reference],
            appendToActiveSession: true
        )
    }
}

/// 对话内原生小应用草稿回执卡：当本轮工具轨迹调用 `apps_prepare` 成功生成草稿后，
/// 就地展示应用摘要与「预览并安装 / 打开应用库」入口，不强制切走对话即可完成预览与显式安装。
private struct NativeAppDraftInlineCards: View {
    let message: ChatMessage
    let sessionID: UUID
    let spaceScope: SpaceScope
    let space: AppSpace

    @State private var matchingDrafts: [NativeAppPendingDraft] = []
    @State private var installedApps: [NativeAppSnapshot] = []
    @State private var previewingDraft: NativeAppPendingDraft?
    @State private var errorText: String?
    @State private var draftCenter = NativeAppDraftCenter.shared

    private var preparedAppIDs: [String] {
        let entries = (message.trace ?? []).filter { $0.succeeded && $0.toolName == "apps_prepare" }
        var ids: [String] = []
        for entry in entries {
            let text = entry.resultFull ?? entry.resultPreview
            if let start = text.range(of: "Validated app draft '")?.upperBound,
               let end = text[start...].firstIndex(of: "'") {
                let id = String(text[start..<end])
                if !id.isEmpty && !ids.contains(id) { ids.append(id) }
            }
        }
        return ids
    }

    var body: some View {
        let appIDs = preparedAppIDs
        if !appIDs.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(matchingDrafts) { pending in
                    let language = LanguageManager.shared.activeLanguageCode
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Image(systemName: pending.definition.manifest.icon)
                                .meetIcon(.navigation)
                                .foregroundStyle(space.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pending.definition.text(pending.definition.manifest.nameKey, language: language))
                                    .font(.callout.weight(.semibold))
                                let summary = pending.definition.text(pending.definition.manifest.summaryKey, language: language)
                                if !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(L.string(pending.updatingAppID == nil ? "apps.draft.badge.new" : "apps.draft.badge.update"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(space.tint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(space.tint.opacity(0.12), in: Capsule())
                        }
                        HStack(spacing: 8) {
                            Button(L.string("apps.drafts.preview")) {
                                previewingDraft = pending
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            Button(L.string("apps.open_library")) {
                                ProductRoute.open(space: space, page: "apps")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(space.tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(space.tint.opacity(0.25), lineWidth: 1)
                    )
                }
                ForEach(installedApps, id: \.definition.id) { snapshot in
                    let language = LanguageManager.shared.activeLanguageCode
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(snapshot.definition.text(snapshot.definition.manifest.nameKey, language: language))
                            .font(.callout.weight(.medium))
                        Spacer(minLength: 4)
                        Button(L.string("apps.open")) {
                            do {
                                try NativeAppWindowCoordinator.shared.open(snapshot: snapshot, space: space, spaceScope: spaceScope)
                            } catch {
                                errorText = L.errorDescription(error)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(Color.green.opacity(0.25), lineWidth: 1)
                    )
                }
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(.red)
                }
            }
            .task(id: "\(message.id.uuidString):\(draftCenter.version)") {
                await reload(appIDs: appIDs)
            }
            .sheet(item: $previewingDraft) { pending in
                NativeAppInstallSheet(
                    definition: pending.definition,
                    space: space,
                    store: spaceScope.makeNativeAppStore()
                ) { snapshot, open in
                    Task {
                        if let draftStore = spaceScope.makeNativeAppDraftStore() {
                            try? await draftStore.discard(id: pending.id)
                        }
                        await reload(appIDs: appIDs)
                        if open {
                            do {
                                try NativeAppWindowCoordinator.shared.open(snapshot: snapshot, space: space, spaceScope: spaceScope)
                            } catch {
                                errorText = L.errorDescription(error)
                            }
                        }
                    }
                }
            }
        }
    }

    private func reload(appIDs: [String]) async {
        guard spaceScope.isCurrent, spaceScope.space == space else { return }
        let draftCatalog: [NativeAppPendingDraft] = (try? await spaceScope.makeNativeAppDraftStore()?.catalog())?.drafts ?? []
        let filteredDrafts = draftCatalog.filter { draft in
            appIDs.contains(draft.definition.id) && (draft.sourceSessionID == nil || draft.sourceSessionID == sessionID)
        }
        var snapshots: [NativeAppSnapshot] = []
        if let appStore = spaceScope.makeNativeAppStore() {
            let pendingIDs = Set(filteredDrafts.map { $0.definition.id })
            for id in appIDs where !pendingIDs.contains(id) {
                if let loaded = try? await appStore.load(id: id) {
                    snapshots.append(loaded)
                }
            }
        }
        guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.space == space else { return }
        matchingDrafts = filteredDrafts
        installedApps = snapshots
    }
}
