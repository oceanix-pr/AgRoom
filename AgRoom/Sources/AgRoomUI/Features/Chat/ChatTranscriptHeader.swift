import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatView {

    // MARK: - Chat Area

    /// 会话内搜索命中消息 id（大小写不敏感匹配消息文本）
    func sessionSearchHits(in session: ChatSession) -> [ChatMessage] {
        let query = inSessionSearchText.trimmingCharacters(in: .whitespaces)
        guard inSessionSearchVisible, !query.isEmpty else { return [] }
        return session.messages.filter {
            $0.content.localizedCaseInsensitiveContains(query)
        }
    }

    /// 会话头部：标题 + 累计 Token + 会话内搜索
    private func sessionHeader(_ session: ChatSession) -> some View {
        // 与输入栏同一口径（含运行中未落库的实时用量），避免同会话两处数字不一致
        let totals = viewModel.conversationTokenTotals(for: session)
        let hasTokens = totals.input > 0 || totals.output > 0
        let hits = sessionSearchHits(in: session)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                    .font(MeetTypography.sectionTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if hasTokens {
                    tokenTotalsLabel(totals)
                        .font(.caption)
                }
                if session.isMessagesLoaded == false {
                    ProgressView()
                        .controlSize(.mini)
                }
                // 工具活动入口：有轨迹/参考/浏览器内容时显示，点击打开浮层（只提示，不挤压正文）
                if viewModel.hasTraceContent {
                    let traceCount = viewModel.liveTrace.count
                    let contextTitle = L.string("chat.trace.context")
                    Button(action: { viewModel.openPanel(tab: viewModel.liveTrace.isEmpty ? .references : .trace) }) {
                        Label(
                            traceCount == 0 ? contextTitle : String(traceCount),
                            systemImage: "list.bullet.rectangle"
                        )
                        .font(.caption)
                        .foregroundColor(viewModel.rightPanelMode == .closed ? .secondary : .accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("chat.trace.open"))
                    .accessibilityLabel(Text(traceCount == 0 ? contextTitle : L.format("chat.trace.button", traceCount)))
                }
                if viewModel.showBrowserPanel {
                    Button(action: { viewModel.openPanel(tab: .browser) }) {
                        Image(systemName: "globe")
                            .font(.system(size: 12))
                            .foregroundColor(viewModel.rightPanelMode == .closed ? .secondary : .accentColor)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("chat.browser.open"))
                }
                // 会话内搜索开关
                Button(action: {
                    withAnimation(.easeOut(duration: 0.15)) { inSessionSearchVisible.toggle() }
                    if !inSessionSearchVisible { inSessionSearchText = "" }
                    isInSessionSearchFocused = inSessionSearchVisible
                }) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundColor(inSessionSearchVisible ? .accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(L.string("chat.search.placeholder"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            // 标题栏统一高度（与会话列表标题栏一致）
            .columnHeader()

            // 会话内搜索行：命中计数 + 上下跳转 + 关闭
            if inSessionSearchVisible {
                HStack(spacing: 8) {
                    TextField(L.string("chat.search.placeholder"), text: $inSessionSearchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($isInSessionSearchFocused)
                        .font(.system(size: 12))
                        .onChange(of: inSessionSearchText) { _, _ in
                            currentMatchIndex = 0
                            if let first = sessionSearchHits(in: session).first {
                                jumpToSearchHit(first.id)
                            }
                        }

                    if !inSessionSearchText.trimmingCharacters(in: .whitespaces).isEmpty {
                        Text(hits.isEmpty
                             ? L.string("chat.search.none")
                             : L.format("chat.search.count", min(currentMatchIndex + 1, hits.count), hits.count))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .monospacedDigit()

                        Button(action: { jumpMatch(-1, hits: hits) }) {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.plain)
                        .disabled(hits.isEmpty)

                        Button(action: { jumpMatch(1, hits: hits) }) {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.plain)
                        .disabled(hits.isEmpty)
                    }

                    Button(action: {
                        withAnimation(.easeOut(duration: 0.15)) {
                            inSessionSearchVisible = false
                            inSessionSearchText = ""
                        }
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("common.close"))
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        }
    }

    /// 跳转到上/下一个搜索命中（循环滚动定位）
    private func jumpMatch(_ direction: Int, hits: [ChatMessage]) {
        guard !hits.isEmpty else { return }
        currentMatchIndex = (currentMatchIndex + direction + hits.count) % hits.count
        jumpToSearchHit(hits[currentMatchIndex].id)
    }

    /// 与任务板共用的团队写审批卡。批准/拒绝后两边都从共享中心刷新。
    private func teamApprovalBanner(_ request: TeamApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(L.string("team.approval.chat.title"), systemImage: "person.3")
                    .font(.caption.weight(.semibold))
                if teamApprovalRequests.count > 1 {
                    Text(L.format("team.approval.chat.pending_count", teamApprovalRequests.count))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L.string("team.approval.chat.deny")) {
                    resolveTeamApproval(request, approved: false)
                }
                .buttonStyle(.bordered)
                Button(L.string("team.approval.chat.approve")) {
                    resolveTeamApproval(request, approved: true)
                }
                .buttonStyle(.borderedProminent)
            }
            Text(request.taskGoal)
                .font(.caption)
                .lineLimit(1)
            Text(request.path)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .textSelection(.enabled)
            Text(L.format(
                "team.approval.chat.change_summary",
                request.oldContent == nil ? 0 : request.oldContent!.count,
                request.newContent.count
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            DisclosureGroup(L.string("team.approval.chat.view_content")) {
                VStack(alignment: .leading, spacing: 4) {
                    if let old = request.oldContent {
                        Text(L.string("team.approval.chat.old_content"))
                            .font(.caption2.weight(.semibold))
                        Text(old)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    Text(L.string("team.approval.chat.new_content"))
                        .font(.caption2.weight(.semibold))
                    Text(request.newContent)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 180, alignment: .topLeading)
            }
            .font(.caption)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }

    private func resolveTeamApproval(_ request: TeamApprovalRequest, approved: Bool) {
        Task {
            _ = await TeamApprovalCenter.shared.resolve(
                id: request.id,
                space: viewModel.space.rawValue,
                approved: approved
            )
            teamApprovalRequests = await TeamApprovalCenter.shared.pendingRequests(space: viewModel.space.rawValue)
        }
    }

    var chatArea: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if let request = teamApprovalRequests.first {
                    teamApprovalBanner(request)
                    Divider()
                }
                if let session = activeSession {
                    sessionHeader(session)
                    Divider()
                    if let goal = viewModel.goalsBySession[session.id] {
                        GoalProgressCard(goal: goal,
                            busy: viewModel.isSessionRunning(session.id) || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil || viewModel.goalIsPreparing,
                            savePending: viewModel.goalSavePending,
                            onPause: { Task { await viewModel.stopGoal(goal, cancel: false) } },
                            onCancel: { Task { await viewModel.stopGoal(goal, cancel: true) } },
                            onResume: { goalEditor = .init(sessionID: session.id, definition: goal.definition, existing: goal) },
                            onReview: { ids in Task { await viewModel.reviewGoal(goal, passedIDs: ids) } },
                            onRetrySave: { Task { await viewModel.retryGoalSave() } },
                            onOpenResult: { Task { await viewModel.openGoalResult(goal) } })
                    }
                    messageList(session: session, proxy: proxy)
                } else {
                    ContentUnavailableView(
                        L.string("chat.empty"),
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text(L.format("chat.empty.desc", L.dispatcherName()))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // 危险操作确认卡片（调度引擎停在此处等待用户放行）。
                // 按会话归属渲染：挂起卡只在其所属会话显示（切到其他会话不会冒出别家的卡）
                if let pending = viewModel.pendingConfirmation,
                   viewModel.activeSessionContains(messageId: pending.messageId) {
                    // 自动审核在途：显示进度卡（原确认卡与完整参数在转人工后重新可见）
                    if pending.approvalID == nil {
                        let savedTrace = viewModel.savedTrace(messageID: pending.messageId)
                        InterruptedConfirmationCard(
                            pending: pending,
                            hasSavedSteps: !savedTrace.isEmpty,
                            onViewSteps: { viewModel.openTrace(messageID: pending.messageId, trace: savedTrace) },
                            onEndWaiting: { Task { await viewModel.endInterruptedConfirmation() } }
                        )
                        .disabled(viewModel.isEndingInterruptedHere)
                    } else if viewModel.isAutoReviewing(sessionId: viewModel.activeSessionId) {
                        AutoReviewProgressCard(toolName: pending.toolName)
                    } else {
                        ConfirmationCard(pending: pending) { decision in
                            viewModel.confirmPending(
                                approved: decision.approved,
                                alwaysAllow: decision.allowRound,
                                persistRule: decision.persistRule
                            )
                        }
                        .disabled(viewModel.isRunningHere)
                    }
                }

                // 结构化提问卡片（调度 Agent 经 ask_user 挂起，等待表单作答；同样按会话归属）
                if let question = viewModel.pendingQuestion,
                   viewModel.activeSessionContains(messageId: question.messageId) {
                    if viewModel.isRestoredQuestion(messageID: question.messageId) {
                        let savedTrace = viewModel.savedTrace(messageID: question.messageId)
                        InterruptedQuestionCard(
                            form: question.form,
                            hasSavedSteps: !savedTrace.isEmpty,
                            onViewSteps: { viewModel.openTrace(messageID: question.messageId, trace: savedTrace) },
                            onEndWaiting: { Task { await viewModel.endInterruptedQuestion() } }
                        )
                        .disabled(viewModel.isEndingInterruptedHere)
                    } else {
                        QuestionFormCard(
                            form: question.form,
                            onAnswer: { answer in viewModel.answerQuestion(answer) },
                            onCancel: { viewModel.cancelQuestion() },
                            maxBodyHeight: max(80, min(420, chatAreaHeight * 0.55 - 80))
                        )
                    }
                }

                // 明确的新技能需求 → 先在对话内询问是否生成，不再使用技能页弹窗。
                if viewModel.activeSkillGenerationOffer != nil {
                    SkillGenerationOfferCard(
                        onConfirm: { viewModel.confirmSkillGeneration() },
                        onDismiss: { viewModel.dismissSkillGeneration() }
                    )
                }

                // 连续完成 10 轮对话 → 询问是否总结成技能（每会话只问一次）
                if viewModel.skillDistillPrompt {
                    SkillDistillCard(
                        onConfirm: { viewModel.confirmSkillDistill() },
                        onDismiss: { viewModel.dismissSkillDistill() }
                    )
                }

                Divider()
                inputBar
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatAreaHeight = $0 }
            // 提问/确认卡片弹出时把对话滚到底部：保证提问上下文（最新消息）可见，
            // 卡片本身锚定在对话区与输入框之间。统一走滚动请求入口，
            // 用户正在阅读历史时不强行拉回
            .onChange(of: viewModel.pendingQuestion?.messageId) { _, _ in
                guard let id = viewModel.activeSessionId,
                      scrollState.canExecute(.newMessage) else { return }
                scrollState.request(.newMessage)
                scheduleScrollFlush(proxy: proxy, sessionId: id)
            }
        }
    }
}
