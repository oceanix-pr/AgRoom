import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

enum ChatBlockingFocusKind: String, CaseIterable, Identifiable {
    case teamApproval
    case confirmation
    case question

    var id: String { rawValue }
}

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

    /// 统一会话头部 SF Symbol 的视觉中心（修正不同符号因 alignmentRect 导致的上下/左右偏移）
    private func headerActionIcon(_ systemName: String, x: CGFloat = 0, y: CGFloat = 0) -> some View {
        Image(systemName: systemName)
            .meetIcon(.control)
            .offset(x: x, y: y)
    }

    /// 当前会话最近一轮的上下文窗口占用情况（不设阈值，用于头部圆形指示器实时呈现）。
    private func sessionContextUsage(for session: ChatSession) -> (ratio: Double, used: Int, budget: Int)? {
        guard let report = session.messages.reversed().first(where: { $0.role == .assistant && $0.contextReport != nil })?.contextReport,
              let budget = report.contextTokenBudget, budget > 0 else { return nil }
        let used = report.contextCompression?.tokensAfter ?? report.estimatedTokens
        guard used > 0 else { return nil }
        let ratio = min(1.0, max(0, Double(used) / Double(budget)))
        return (ratio, used, budget)
    }

    /// 上下文当前占用圆形进度指示器：界面仅以圆形展示占用比例，悬停时显示具体百分比与 token 用量。
    private func contextUsageRing(_ usage: (ratio: Double, used: Int, budget: Int)) -> some View {
        let percent = Int((usage.ratio * 100).rounded())
        let tint: Color = usage.ratio >= 0.90 ? .red : (usage.ratio >= 0.75 ? .orange : Color.accentColor)
        let hoverText = "\(L.string("chat.context.fill.title")) · \(percent)%\n\(L.format("chat.context.fill.detail", usage.used, usage.budget))"
        return ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.14), lineWidth: 2.2)
            Circle()
                .trim(from: 0, to: max(usage.ratio, 0.02))
                .stroke(tint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 14, height: 14)
        .padding(3)
        .contentShape(Circle())
        .help(hoverText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L.string("chat.context.fill.title"))
        .accessibilityValue("\(percent)%")
        .accessibilityIdentifier("chat.header.context_usage")
    }

    /// 会话头部：标题 + 累计 Token + 会话操作按钮 + 右侧检查器
    private func sessionHeader(_ session: ChatSession) -> some View {
        // 与输入栏同一口径（含运行中未落库的实时用量），避免同会话两处数字不一致
        let totals = viewModel.conversationTokenTotals(for: session)
        let hasTokens = totals.input > 0 || totals.output > 0
        let hits = sessionSearchHits(in: session)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(viewModel.space.tint)
                    .frame(width: 8, height: 8)
                    .help(L.string(viewModel.space.nameKey) + " · " + L.string("onboarding.space_isolation_hint"))
                    .accessibilityLabel(L.string(viewModel.space.nameKey))
                Text(session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle)
                    .font(MeetTypography.sectionTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if session.isMessagesLoaded == false {
                    ProgressView()
                        .controlSize(.mini)
                }
                if hasTokens {
                    ChatTokenUsageLabel(input: totals.input, output: totals.output, isSessionTotal: true)
                        .font(MeetTypography.caption)
                        .foregroundStyle(NavigationAppearance.supportingText)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.05))
                        )
                        .accessibilityIdentifier("chat.header.tokens")
                }
                if let usage = sessionContextUsage(for: session) {
                    contextUsageRing(usage)
                }
                HStack(spacing: 2) {
                    Button {
                        withAccessibleAnimation(.easeOut(duration: 0.15), reduceMotion: reduceMotion) {
                            inSessionSearchVisible.toggle()
                        }
                        if !inSessionSearchVisible { inSessionSearchText = "" }
                        isInSessionSearchFocused = inSessionSearchVisible
                    } label: {
                        headerActionIcon("magnifyingglass", y: -0.25)
                    }
                    .buttonStyle(IconActionButtonStyle(isActive: inSessionSearchVisible))
                    .help(L.string("chat.search.placeholder"))
                    .accessibilityLabel(L.string("chat.search.placeholder"))
                    .accessibilityIdentifier("chat.header.search")

                    Button {
                        saveSessionToNote(session)
                    } label: {
                        headerActionIcon("note.text.badge.plus", x: -1.0, y: 0.5)
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .help(L.string("chat.session.save_to_note"))
                    .accessibilityLabel(L.string("chat.session.save_to_note"))
                    .accessibilityIdentifier("chat.header.save_note")

                    Button {
                        saveSessionToKnowledge(session)
                    } label: {
                        headerActionIcon("books.vertical", y: -0.25)
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .help(L.string("chat.session.save_to_knowledge"))
                    .accessibilityLabel(L.string("chat.session.save_to_knowledge"))
                    .accessibilityIdentifier("chat.header.save_knowledge")

                    Button {
                        exportSession(session)
                    } label: {
                        headerActionIcon("square.and.arrow.up", y: -1.0)
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .help(L.string("chat.session.export"))
                    .accessibilityLabel(L.string("chat.session.export"))
                    .accessibilityIdentifier("chat.header.export")
                }
                Divider()
                    .frame(height: 14)
                    .padding(.horizontal, 2)
                // 统一右侧检查器入口：收敛协作 / 轨迹 / 上下文 / 浏览器，避免头部多图标并排拥挤
                let panelOpen = viewModel.rightPanelMode != .closed
                let collabActive = viewModel.composerArrangement != nil
                    || (panelOpen && viewModel.rightTab == .collaboration)
                let preferredInspectorTab: RightPanelTab = {
                    if !viewModel.liveTrace.isEmpty { return .trace }
                    if collabActive { return .collaboration }
                    if viewModel.hasTraceContent { return .references }
                    if viewModel.showBrowserPanel { return .browser }
                    return .collaboration
                }()
                Button {
                    if panelOpen {
                        viewModel.closeRightPanel()
                    } else {
                        viewModel.openPanel(tab: preferredInspectorTab)
                    }
                } label: {
                    HStack(spacing: 4) {
                        headerActionIcon("sidebar.right")
                        if collabActive || viewModel.showBrowserPanel {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .buttonStyle(IconActionButtonStyle(isActive: panelOpen))
                .help(L.string(panelOpen ? "chat.inspector.hide" : "chat.inspector.show"))
                .accessibilityLabel(L.string(panelOpen ? "chat.inspector.hide" : "chat.inspector.show"))
                .accessibilityIdentifier("chat.header.inspector")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            // 标题栏统一高度（与会话列表标题栏一致）
            .columnHeader()

            // 会话内搜索行：命中计数 + 上下跳转 + 关闭
            if inSessionSearchVisible {
                HStack(spacing: 6) {
                    TextField(L.string("chat.search.placeholder"), text: $inSessionSearchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($isInSessionSearchFocused)
                        .font(MeetTypography.secondary)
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
                            .font(MeetTypography.secondary)
                            .foregroundStyle(NavigationAppearance.supportingText)
                            .monospacedDigit()

                        Button(action: { jumpMatch(-1, hits: hits) }) {
                            Image(systemName: "chevron.up")
                                .meetIcon(.inline)
                        }
                        .buttonStyle(IconActionButtonStyle())
                        .disabled(hits.isEmpty)
                        .help(L.string("chat.search.prev"))
                        .accessibilityLabel(L.string("chat.search.prev"))

                        Button(action: { jumpMatch(1, hits: hits) }) {
                            Image(systemName: "chevron.down")
                                .meetIcon(.inline)
                        }
                        .buttonStyle(IconActionButtonStyle())
                        .disabled(hits.isEmpty)
                        .help(L.string("chat.search.next"))
                        .accessibilityLabel(L.string("chat.search.next"))
                    }

                    Button(action: {
                        withAccessibleAnimation(.easeOut(duration: 0.15), reduceMotion: reduceMotion) {
                            inSessionSearchVisible = false
                            inSessionSearchText = ""
                        }
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .meetIcon(.control)
                    }
                    .buttonStyle(IconActionButtonStyle())
                    .help(L.string("common.close"))
                    .accessibilityLabel(L.string("common.close"))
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

    /// 与任务板共用的团队写审批卡：锚定在输入框上方焦点区，复用统一 `TeamWriteApprovalCard`。
    private func teamApprovalBanner(_ request: TeamApprovalRequest, index: Int, total: Int) -> some View {
        let isOtherSession = request.sessionID != nil && request.sessionID != viewModel.activeSessionId
        let sourceTitle = request.sessionID.flatMap { viewModel.session(id: $0)?.displayTitle }
        return TeamWriteApprovalCard(
            request: request,
            allRequests: teamApprovalRequests,
            selectedIndex: index,
            onSelectIndex: { selectedTeamApprovalIndex = $0 },
            sourceSessionTitle: sourceTitle,
            isOtherSession: isOtherSession,
            onJumpToSession: request.sessionID.map { id in
                { viewModel.activeSessionId = id }
            },
            onViewAll: {
                ProductRoute.open(space: viewModel.space, page: "team")
            },
            onDecision: { approved in
                resolveTeamApproval(request, approved: approved)
            }
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }

    private func resolveTeamApproval(_ request: TeamApprovalRequest, approved: Bool) {
        Task {
            _ = await TeamApprovalCenter.shared.resolve(
                id: request.id,
                space: viewModel.space.rawValue,
                approved: approved
            )
            teamApprovalRequests = await TeamApprovalCenter.shared.pendingRequests(space: viewModel.space.rawValue)
            viewModel.pendingTeamApprovalSessionIDs = Set(teamApprovalRequests.compactMap(\.sessionID))
            if selectedTeamApprovalIndex >= teamApprovalRequests.count {
                selectedTeamApprovalIndex = max(0, teamApprovalRequests.count - 1)
            }
        }
    }

    private var activeProjectOverviewSummary: String? {
        guard let workspace = activeWorkspace,
              let project = activeProject,
              project.workspaceID == workspace.id,
              project.space == workspace.space else { return nil }
        var parts: [String] = []
        if let ids = project.configuration.knowledgeBaseIDs {
            parts.append(ids.isEmpty ? L.string("project.knowledge.none") : L.format("project.knowledge.count", ids.count))
        }
        if !project.configuration.preferredSkillNames.isEmpty {
            parts.append("\(L.string("nav.skills")) \(project.configuration.preferredSkillNames.count)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var emptyChatOverview: some View {
        ChatAttentionOverview(
            spaceScope: spaceScope,
            teamApprovalCount: teamApprovalRequests.count,
            workspaceName: activeWorkspaceName,
            workspaceFolderCount: activeWorkspace?.folderURLs.count ?? 1,
            isWorkspaceBroken: activeWorkspace.map { viewModel.isWorkspaceBroken($0) } ?? false,
            projectSummary: activeProjectOverviewSummary,
            quickPrompts: quickPrompts,
            showFirstTaskGuidance: firstTaskGuidanceHidden == false && firstResult?.verifiedAt != nil || (firstTaskGuidanceHidden == false && firstResult == nil),
            showMissingModelBanner: viewModel.isLoaded && viewModel.chatModels.isEmpty,
            onAddModel: { showingAddProviderSheet = true },
            onStartFirstTask: {
                NotificationCenter.default.post(name: Notification.Name("agroom.product.firstTask"), object: nil)
            },
            onSelectPrompt: { prompt in
                viewModel.inputText = prompt
                viewModel.saveDraftForActive()
                isComposerFocused = true
            },
            onOpenWorkspaceSettings: activeWorkspace.map { workspace in
                { workspaceForProject = workspace }
            },
            onOpenArrangement: {
                editNextArrangement()
            }
        )
    }

    var chatArea: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                if noteSavedToastVisible {
                    HStack(spacing: 10) {
                        Label(L.string("chat.note.saved.toast"), systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                        Spacer(minLength: 8)
                        Button(L.string("chat.note.saved.open")) {
                            noteSavedToastVisible = false
                            ProductRoute.open(space: viewModel.space, page: "notes")
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        Button {
                            noteSavedToastVisible = false
                        } label: {
                            Image(systemName: "xmark")
                                .meetIcon(.micro)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.08))
                    Divider()
                }
                if let savedKnowledgeID = knowledgeSavedToastID {
                    HStack(spacing: 10) {
                        Label(L.string("chat.knowledge.saved.toast"), systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                        Spacer(minLength: 8)
                        Button(L.string("chat.knowledge.saved.open")) {
                            knowledgeSavedToastID = nil
                            ProductRoute.post(.init(space: viewModel.space, page: "knowledge", contentID: savedKnowledgeID.uuidString))
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        Button {
                            knowledgeSavedToastID = nil
                        } label: {
                            Image(systemName: "xmark")
                                .meetIcon(.micro)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.08))
                    Divider()
                }
                if let session = activeSession {
                    sessionHeader(session)
                    Divider()
                    if let goal = viewModel.goalsBySession[session.id] {
                        let goalCostText: String? = {
                            guard goal.spentTokens > 0,
                                  let modelID = viewModel.selectedChatModel(for: session.id)?.provider.model,
                                  !CloudProvider.isImageGenerationModel(modelID),
                                  let price = composerPreferences.snapshot.modelPrices.first(where: { $0.model == modelID && $0.isValid }) else {
                                return nil
                            }
                            let upper = Double(goal.spentTokens) * max(price.inputPerMillion, price.outputPerMillion) / 1_000_000
                            return "≤ \(price.currency) \(String(format: "%.4f", upper))"
                        }()
                        GoalProgressCard(goal: goal,
                            busy: viewModel.isSessionRunning(session.id) || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil || viewModel.goalIsPreparing,
                            savePending: viewModel.goalSavePending,
                            estimatedCostText: goalCostText,
                            onPause: { Task { await viewModel.stopGoal(goal, cancel: false) } },
                            onCancel: { Task { await viewModel.stopGoal(goal, cancel: true) } },
                            onResume: { goalEditor = .init(sessionID: session.id, definition: goal.definition, existing: goal) },
                            onReview: { ids in Task { await viewModel.reviewGoal(goal, passedIDs: ids) } },
                            onRetrySave: { Task { await viewModel.retryGoalSave() } },
                            onOpenResult: { Task { await viewModel.openGoalResult(goal) } })
                    }
                    if session.messages.isEmpty && session.isMessagesLoaded
                        && !viewModel.isSessionRunning(session.id)
                        && session.messageLoadHealth == .healthy
                        && !viewModel.isActiveSessionLoadFailed {
                        emptyChatOverview
                    } else {
                        messageList(session: session, proxy: proxy)
                    }
                } else {
                    emptyChatOverview
                }

                // 单一阻塞焦点槽：同时出现团队写审批 / 工具确认 / 结构化提问时单卡轮播，防止多张大卡叠压挤没正文。
                blockingFocusSlot

                // 明确的新技能需求 → 先在对话内询问是否生成，不再使用技能页弹窗。
                if viewModel.activeSkillGenerationOffer != nil {
                    SkillGenerationOfferCard(
                        onConfirm: { viewModel.confirmSkillGeneration() },
                        onDismiss: { viewModel.dismissSkillGeneration() }
                    )
                }

                // 连续完成 10 轮对话 → 询问是否总结成技能（每会话只问一次；有阻塞审批/提问时让路）
                if viewModel.skillDistillPrompt,
                   teamApprovalRequests.isEmpty,
                   viewModel.pendingConfirmation == nil,
                   viewModel.pendingQuestion == nil {
                    SkillDistillCard(
                        onConfirm: { viewModel.confirmSkillDistill() },
                        onDismiss: { viewModel.dismissSkillDistill() }
                    )
                }

                Divider()
                inputBar
            }
            .background(Color(nsColor: .textBackgroundColor))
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

    // MARK: - Unified Blocking Focus Slot

    /// 当前活跃的阻塞待处理类型（严格按会话/空间归属），避免多卡同时纵向叠压挤占阅读区。
    private var activeBlockingKinds: [ChatBlockingFocusKind] {
        var kinds: [ChatBlockingFocusKind] = []
        if !teamApprovalRequests.isEmpty {
            kinds.append(.teamApproval)
        }
        if let pending = viewModel.pendingConfirmation,
           viewModel.activeSessionContains(messageId: pending.messageId) {
            kinds.append(.confirmation)
        }
        if let question = viewModel.pendingQuestion,
           viewModel.activeSessionContains(messageId: question.messageId) {
            kinds.append(.question)
        }
        return kinds
    }

    private func blockingKindLabel(_ kind: ChatBlockingFocusKind) -> String {
        switch kind {
        case .teamApproval:
            return teamApprovalRequests.count > 1
                ? "\(L.string("team.approval.chat.title")) (\(teamApprovalRequests.count))"
                : L.string("team.approval.chat.title")
        case .confirmation:
            return L.string("chat.confirm.title")
        case .question:
            return L.string("chat.question.focus_label")
        }
    }

    private func blockingKindIcon(_ kind: ChatBlockingFocusKind) -> String {
        switch kind {
        case .teamApproval: return "person.3"
        case .confirmation: return "exclamationmark.shield"
        case .question: return "questionmark.bubble"
        }
    }

    @ViewBuilder
    private var blockingFocusSlot: some View {
        let kinds = activeBlockingKinds
        if !kinds.isEmpty {
            let current: ChatBlockingFocusKind = {
                if let selected = selectedBlockingFocusKind, kinds.contains(selected) {
                    return selected
                }
                return kinds[0]
            }()
            VStack(alignment: .leading, spacing: 6) {
                if kinds.count > 1 {
                    HStack(spacing: 6) {
                        Label(
                            L.format("chat.blocking.queue_title", kinds.count),
                            systemImage: "exclamationmark.circle.fill"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        ForEach(kinds) { kind in
                            let isSelected = kind == current
                            Button {
                                selectedBlockingFocusKind = kind
                            } label: {
                                Label(blockingKindLabel(kind), systemImage: blockingKindIcon(kind))
                                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Capsule().fill(isSelected ? Color.orange.opacity(0.22) : Color.secondary.opacity(0.10))
                                    )
                                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                }

                switch current {
                case .teamApproval:
                    if !teamApprovalRequests.isEmpty {
                        let safeIndex = min(max(selectedTeamApprovalIndex, 0), teamApprovalRequests.count - 1)
                        teamApprovalBanner(teamApprovalRequests[safeIndex], index: safeIndex, total: teamApprovalRequests.count)
                    }
                case .confirmation:
                    if let pending = viewModel.pendingConfirmation,
                       viewModel.activeSessionContains(messageId: pending.messageId) {
                        if pending.approvalID == nil {
                            let savedTrace = viewModel.savedTrace(messageID: pending.messageId)
                            InterruptedConfirmationCard(
                                pending: pending,
                                hasSavedSteps: !savedTrace.isEmpty,
                                onViewSteps: { viewModel.openTrace(messageID: pending.messageId, trace: savedTrace) },
                                onEndWaiting: { Task { await viewModel.endInterruptedConfirmation() } },
                                onEndAndContinueDraft: {
                                    Task {
                                        await viewModel.endInterruptedConfirmation(prepareContinueDraft: true)
                                        isComposerFocused = true
                                    }
                                }
                            )
                            .disabled(viewModel.isEndingInterruptedHere)
                        } else if viewModel.isAutoReviewing(sessionId: viewModel.activeSessionId) {
                            AutoReviewProgressCard(toolName: pending.toolName)
                        } else {
                            ConfirmationCard(pending: pending) { decision in
                                guard viewModel.pendingConfirmation?.approvalID == pending.approvalID else { return }
                                viewModel.confirmPending(
                                    approved: decision.approved,
                                    alwaysAllow: decision.allowRound,
                                    persistRule: decision.persistRule
                                )
                            }
                            .disabled(viewModel.isRunningHere)
                            .task(id: pending.approvalID) { await viewModel.presentBackgroundApproval(pending) }
                        }
                    }
                case .question:
                    if let question = viewModel.pendingQuestion,
                       viewModel.activeSessionContains(messageId: question.messageId) {
                        if viewModel.isRestoredQuestion(messageID: question.messageId) {
                            let savedTrace = viewModel.savedTrace(messageID: question.messageId)
                            InterruptedQuestionCard(
                                form: question.form,
                                hasSavedSteps: !savedTrace.isEmpty,
                                onViewSteps: { viewModel.openTrace(messageID: question.messageId, trace: savedTrace) },
                                onEndWaiting: { Task { await viewModel.endInterruptedQuestion() } },
                                onEndAndContinueDraft: {
                                    Task {
                                        await viewModel.endInterruptedQuestion(prepareContinueDraft: true)
                                        isComposerFocused = true
                                    }
                                }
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
                }
            }
        }
    }
}
