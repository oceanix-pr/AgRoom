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

    /// 问句气泡显示文本覆盖：若紧随其后的回答带版本记录且当前激活版本的问句
    /// 与最新问句不同（编辑重发场景），返回该版本问句原文
    private func displayedQuestionOverride(for message: ChatMessage, in session: ChatSession) -> String? {
        guard message.role == .user,
              let idx = session.messages.firstIndex(where: { $0.id == message.id }),
              idx + 1 < session.messages.count else { return nil }
        let next = session.messages[idx + 1]
        guard next.role != .user,
              let variations = next.variations, !variations.isEmpty,
              next.activeVariationIndex >= 0, next.activeVariationIndex < variations.count else { return nil }
        let question = variations[next.activeVariationIndex].question
        return question == message.content ? nil : question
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
        let artifacts = (message.trace ?? []).flatMap(\.allArtifacts)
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

    /// 消息列表：全程按 ID 安全查找，绝不捕获数组下标
    /// （删除会话后数组收缩，旧 onChange 闭包若持有下标会越界崩溃）
    func messageList(session: ChatSession, proxy: ScrollViewProxy) -> some View {
        let sessionId = session.id
        let markdownContext = viewModel.markdownContext(for: session)
        let searchHitIds = Set(sessionSearchHits(in: session).map(\.id))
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
                        MessageBubble(
                            message: message, space: viewModel.space, streamingBuffer: viewModel.streamingBuffer(for: message.id),
                            // 打字指示/操作锁定按会话归属：后台其他会话运行不影响本会话展示
                            isRunning: viewModel.isSessionRunning(sessionId)
                                && message.content.isEmpty
                                && message.role == .assistant,
                            isStreaming: viewModel.streamingMessageId == message.id,
                            // 生成速率随回答消息展示：流式中为实时速率，结束后为本轮平均速率
                            generationRate: viewModel.generationRate(forMessage: message.id),
                            markdownContext: markdownContext,
                            isSearchHit: searchHitIds.contains(message.id),
                            isBusy: !viewModel.canEditAnswers(in: sessionId),
                            // 版本切换：问句气泡显示当前激活版本的问句原文（编辑重发后各版本问句不同）
                            questionOverride: displayedQuestionOverride(for: message, in: session),
                            // 参与方徽章：智体显示昵称、技能 alias 优先（无别名回退技术名）
                            skillAliasProvider: { viewModel.skillAlias($0) },
                            agentDisplayNameProvider: { viewModel.agentDisplayName(forToolName: $0) },
                            onOpenTrace: { messageId, trace in viewModel.openTrace(messageID: messageId, trace: trace) },
                            onRetryAnswer: { messageId in
                                if let answer = session.messages.first(where: { $0.id == messageId }), (answer.trace ?? []).contains(where: \.succeeded) {
                                    retryTarget = answer
                                } else { viewModel.retryAnswer(messageId: messageId) }
                            },
                            onResendEdited: { messageId, newText in
                                viewModel.resendEdited(messageId: messageId, newText: newText)
                            },
                            onSwitchVariation: { messageId, index in
                                viewModel.switchVariation(messageId: messageId, to: index)
                            }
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
            .padding([.horizontal, .top])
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
        }
        // 拖动分栏时正文暂时保持原宽，回底按钮随可见视口和输入框移动。
        .modifier(ChatTranscriptViewport())
        .overlay(alignment: .bottomTrailing) {
            if showScrollToBottom {
                Button {
                    // 点击回底时恢复跟随，并定位到滚动容器的底边。
                    scrollState.returnToBottom()
                    scheduleScrollFlush(proxy: proxy, sessionId: sessionId)
                } label: {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 26))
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
                withAnimation(.easeOut(duration: 0.2)) {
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
        withAnimation(.easeOut(duration: 0.15)) {
            showScrollToBottom = visible
        }
    }

    /// 会话内搜索定位：暂停跟随，并作废在途的自动回底，避免下一段流式输出把用户拉走。
    func jumpToSearchHit(_ messageID: UUID) {
        scrollState.beginSearchJump()
        scrollPosition.scrollTo(id: messageID, anchor: .center)
    }
}
