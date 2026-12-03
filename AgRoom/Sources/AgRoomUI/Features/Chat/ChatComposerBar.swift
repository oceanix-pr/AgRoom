import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

/// The composer suggests only existing app actions for a single-line slash query.
/// A slash elsewhere in ordinary message text keeps its normal send behavior.
@MainActor
enum ComposerSlashCommandSuggestions {
    static let commands: [AppMenuCommand] = [.newChat, .search, .taskCenter, .artifactLibrary]

    static func matches(
        _ text: String,
        title: (AppMenuCommand) -> String
    ) -> [AppMenuCommand] {
        guard text.first == "/" else { return [] }
        let query = String(text.dropFirst())
        guard query.count <= 40,
              query.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return [] }
        guard !query.isEmpty else { return commands }
        return commands.filter { command in
            title(command).localizedStandardContains(query)
                || command.rawValue.localizedStandardContains(query)
        }
    }
}

extension ChatView {

    /// 当前活跃会话是否正在运行引擎轮（其他会话后台运行时本会话输入栏不显示停止态，
    /// 避免"在 B 会话点了停止图标，把后台运行的 A 打断"）
    private var activeSessionIsRunning: Bool {
        viewModel.hasUnfinishedTurnHere
    }

    private var slashSuggestions: [AppMenuCommand] {
        guard !slashSuggestionsDismissed, !viewModel.isComposingGoal,
              viewModel.activeSkillGenerationOffer == nil else { return [] }
        return ComposerSlashCommandSuggestions.matches(viewModel.inputText) {
            L.string($0.labelKey)
        }
    }

    private var isInputMethodComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private func moveSlashSelection(by offset: Int) -> KeyPress.Result {
        let commands = slashSuggestions
        guard isComposerFocused, !isInputMethodComposing, !commands.isEmpty else { return .ignored }
        slashSelectionIndex = (slashSelectionIndex + offset + commands.count) % commands.count
        return .handled
    }

    private func chooseSlashCommand(_ command: AppMenuCommand) {
        guard slashSuggestions.contains(command), !isInputMethodComposing else { return }
        let capturedSpace = viewModel.space
        // The old ChatView can briefly remain during a space switch. Do not queue
        // a command for that old space; RootView also checks the captured space.
        guard spaceScope.selectedSpace == capturedSpace else { return }
        viewModel.inputText = ""
        viewModel.saveDraftForActive()
        slashSelectionIndex = 0
        slashSuggestionsDismissed = false
        AppNavigation.shared.perform(command, space: capturedSpace)
    }

    private func slashCommandIcon(_ command: AppMenuCommand) -> String {
        switch command {
        case .newChat: "square.and.pencil"
        case .search: "magnifyingglass"
        case .taskCenter: "checklist"
        case .artifactLibrary: "tray.full"
        case .toggleSidebar: "sidebar.left"
        case .noteScreenshot: "camera.viewfinder"
        case .noteRecording: "mic"
        case .notePaste: "document.on.clipboard"
        }
    }

    private var composerActionLabel: String {
        if !slashSuggestions.isEmpty { return L.string("chat.slash.openSelected") }
        if viewModel.isStoppingHere { return L.string("chat.stopping") }
        if activeSessionIsRunning {
            return L.string(hasRunnableInput ? "chat.send.after_current" : "chat.stop")
        }
        return L.string(viewModel.isComposingGoal ? "goal.start" : "chat.send")
    }

    private var composerActionDisabled: Bool {
        if !slashSuggestions.isEmpty { return false }
        if viewModel.isStoppingHere || viewModel.isSendingGoalFromComposer { return true }
        if activeSessionIsRunning && !hasRunnableInput { return !viewModel.canStopCurrentTurn }
        return !canSend
    }

    private func slashSuggestionsView(_ commands: [AppMenuCommand]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L.string("chat.slash.hint"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.top, 4)
            ForEach(Array(commands.enumerated()), id: \.element) { index, command in
                Button {
                    chooseSlashCommand(command)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: slashCommandIcon(command))
                            .frame(width: 16)
                        Text(L.string(command.labelKey))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(index == slashSelectionIndex ? Color.accentColor.opacity(0.15) : .clear)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.string(command.labelKey))
                .accessibilityHint(L.string("chat.slash.actionHint"))
                .accessibilityIdentifier("chat.slash.\(command.rawValue)")
            }
        }
        .padding(6)
        .frame(maxWidth: 360)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.22), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    var inputBar: some View {
        VStack(spacing: 6) {
            firstResultCard
            if !quickPrompts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickPrompts, id: \.self) { prompt in
                            Button {
                                viewModel.inputText = prompt
                                isComposerFocused = true
                            } label: {
                                Text(prompt).lineLimit(1)
                            }
                            .controlSize(.small)
                            .help(L.string("product.prompts.use"))
                            .disabled(viewModel.activeSkillGenerationOffer != nil)
                        }
                    }.padding(.horizontal, 16)
                }
            }
            if let sessionID = viewModel.activeSessionId, let items = viewModel.recentlyAddedMemories[sessionID], !items.isEmpty {
                HStack {
                    Text(L.format("product.memory.added", items.count)).font(.caption)
                    Button(L.string("product.memory.review")) { ProductRoute.open(space: viewModel.space, page: "memory") }
                    Button(L.string("product.memory.undo")) { Task { await viewModel.undoAutomaticMemories(sessionID: sessionID) } }
                        .disabled(viewModel.undoingMemorySessions.contains(sessionID))
                }.controlSize(.small)
            } else if let sessionID = viewModel.activeSessionId, let count = viewModel.undoneMemoryCounts[sessionID] {
                Text(L.format("memory.undo.count", count)).font(.caption)
            }
            // 待发送队列卡片（批量对话：运行中预输入，回复完成后依次发出）
            if !viewModel.activeQueue.isEmpty || viewModel.activeImmediateSend != nil {
                QueuedMessagesCard(
                    items: viewModel.activeQueue,
                    immediateItem: viewModel.activeImmediateSend,
                    // 自动续发只绑定本会话的运行轮：其他会话在跑时本会话队列仍是冻结态
                    isRunning: activeSessionIsRunning,
                    isFull: viewModel.isQueueFull,
                    statusText: viewModel.sendQueueStatus,
                    canSendImmediately: viewModel.canSendImmediately,
                    canResume: viewModel.canResumeSendQueue,
                    onRemove: { viewModel.removeQueuedMessage(id: $0) },
                    onClear: { viewModel.clearQueue() },
                    // 手动续发作用于活跃会话（该按钮只在冻结态出现，语义与队头一致）
                    onSendNext: { viewModel.dequeueNext(sessionId: viewModel.activeSessionId) },
                    onSendImmediately: { viewModel.sendQueuedImmediately(id: $0) }
                )
                .padding(.horizontal, 16)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            // 待发附件 chips（可逐个移除）
            if !viewModel.pendingAttachments.isEmpty {
                attachmentChips
            }
            if viewModel.isComposingGoal {
                GoalComposerNotice(hasAttachments: !viewModel.pendingAttachments.isEmpty,
                    objectiveIsTooLong: viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).count > 8_000,
                    submitting: viewModel.isSendingGoalFromComposer,
                    onCancel: { viewModel.setGoalComposerEnabled(false) })
                    .padding(.horizontal, 16)
            }
            if !slashSuggestions.isEmpty {
                slashSuggestionsView(slashSuggestions)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
            HStack(alignment: .center, spacing: 8) {
                // 附件选择（不限制扩展名，发给调度 Agent 按需处理）
                Button(action: selectAttachments) {
                    Image(systemName: "paperclip")
                        .font(.system(size: 16))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(
                    activeSessionIsRunning || viewModel.isComposingGoal
                        || viewModel.pendingConfirmation != nil
                        || viewModel.pendingQuestion != nil
                        || viewModel.activeSkillGenerationOffer != nil
                )
                .help(L.string("chat.attach.add"))

                Button {
                    pendingReferenceRoute = nil
                    referenceSearch = .init(space: viewModel.space, sessionID: viewModel.activeSessionId)
                } label: {
                    Image(systemName: "text.quote").font(.system(size: 16)).foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.activeSkillGenerationOffer != nil)
                .help(L.string("chat.reference.add"))
                .accessibilityLabel(L.string("chat.reference.add"))
                .accessibilityIdentifier("chat.reference.add")

                TextField(
                    // 入队模式以本会话的运行轮为准（其他会话在跑时本会话仍可正常发送）
                    viewModel.isComposingGoal ? L.string("goal.composer.placeholder")
                        : (activeSessionIsRunning ? L.string("chat.placeholder.queued")
                            : L.format("chat.placeholder", L.dispatcherName())),
                    text: $viewModel.inputText,
                    axis: .vertical
                )
                    .readingBodyFont()
                    .onChange(of: viewModel.inputText) { oldText, newText in
                        // 草稿实时持久化（切会话/重启均不丢）
                        viewModel.saveDraftForActive()
                        if oldText != newText {
                            slashSelectionIndex = 0
                            slashSuggestionsDismissed = false
                        }
                    }
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .disabled(viewModel.activeSkillGenerationOffer != nil || viewModel.isSendingGoalFromComposer)
                    .focused($isComposerFocused)
                    // ⌘V/⌃V：剪贴板是文件或图片时并入待发附件；纯文本仍走系统默认粘贴
                    .onPasteCommand(of: [.fileURL, .image]) { providers in
                        viewModel.handlePaste(providers)
                    }
                    .onKeyPress(.downArrow) { moveSlashSelection(by: 1) }
                    .onKeyPress(.upArrow) { moveSlashSelection(by: -1) }
                    .onKeyPress(.escape) {
                        guard isComposerFocused, !isInputMethodComposing,
                              !slashSuggestions.isEmpty else { return .ignored }
                        slashSuggestionsDismissed = true
                        return .handled
                    }
                    .onSubmit {
                        // Input method Return commits marked text before it becomes
                        // a chat submission or a slash-command selection.
                        guard !isInputMethodComposing else { return }
                        let commands = slashSuggestions
                        if !commands.isEmpty {
                            chooseSlashCommand(commands[min(slashSelectionIndex, commands.count - 1)])
                            return
                        }
                        if canSend {
                            viewModel.send()
                        }
                    }

                if !viewModel.isComposingGoal, slashSuggestions.isEmpty,
                   activeSessionIsRunning || viewModel.activeQueueHasBacklog {
                    Button(L.string("chat.send.immediate")) { viewModel.send(mode: .immediate) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!hasRunnableInput || !viewModel.canSendImmediately)
                        .help(L.string("chat.send.immediate_hint"))
                        .accessibilityIdentifier("chat.composer.sendImmediately")
                }

                Button(action: {
                    let commands = slashSuggestions
                    if !commands.isEmpty {
                        chooseSlashCommand(commands[min(slashSelectionIndex, commands.count - 1)])
                        return
                    }
                    if viewModel.isStoppingHere {
                        return
                    }
                    if activeSessionIsRunning && hasRunnableInput {
                        viewModel.send()
                    } else if activeSessionIsRunning {
                        // 停止仅作用于本会话的运行轮（后台其他会话不受影响）
                        viewModel.stop()
                    } else {
                        viewModel.send()
                    }
                }) {
                    if viewModel.isStoppingHere {
                        ProgressView()
                            .controlSize(.small)
                            .frame(width: 24, height: 24)
                    } else if !slashSuggestions.isEmpty {
                        Image(systemName: "arrow.turn.down.left.circle.fill")
                            .font(.system(size: 24))
                    } else if activeSessionIsRunning && !hasRunnableInput {
                        // 无输入 → 停止（原有语义，入口不可丢）
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 24))
                            .foregroundColor(.red)
                    } else if activeSessionIsRunning {
                        Label(L.string("chat.send.after_current"), systemImage: "clock")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        // 发送/入队箭头：入队态叠加队列数角标
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 24))
                            .frame(width: ComposerLayout.arrowWidth)
                            .overlay(alignment: .topTrailing) {
                                if activeSessionIsRunning && !viewModel.activeQueue.isEmpty {
                                    Text("\(viewModel.activeQueue.count)")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundColor(.white)
                                        .padding(3)
                                        .background(Circle().fill(Color.accentColor))
                                        .offset(x: 5, y: -3)
                                }
                            }
                    }
                }
                .buttonStyle(.plain)
                // 斜杠建议可见时打开选中操作，不发送模型请求；其余状态沿用发送/停止语义。
                // Enter 与箭头均完成后发送；立即发送有独立入口，不受队列满员限制。
                .disabled(composerActionDisabled)
                .help(composerActionLabel)
                .accessibilityLabel(composerActionLabel)
            }
            .padding(.horizontal, ComposerLayout.innerInset)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(
                        isDropTargeted
                            ? Color.accentColor.opacity(0.6)
                            : Color.secondary.opacity(0.25),
                        lineWidth: isDropTargeted ? 2 : 1
                    )
            )
            .padding(.horizontal, ComposerLayout.outerInset)
            // 拖放文件到输入区 → 并入待发附件
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                viewModel.handleDrop(providers)
                return true
            }

            // 底部信息区：常用设置在第一行，展开选项及项目摘要在第二行；窄窗口可横向滚动。
            VStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    composerSettingsRow
                    ScrollView(.horizontal, showsIndicators: false) {
                        composerSettingsRow
                    }
                    .frame(height: 32)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                if showingComposerOptions {
                    ViewThatFits(in: .horizontal) {
                        composerAdvancedRow
                        ScrollView(.horizontal, showsIndicators: false) { composerAdvancedRow }.frame(height: 32)
                    }
                }
                if viewModel.excludesMemoryForNextTurn || viewModel.isMemoryExcludedInCurrentRun {
                    Label(L.string(viewModel.excludesMemoryForNextTurn ? "project.memory.next" : "project.memory.current"), systemImage: "brain")
                        .font(.caption).foregroundStyle(.orange).help(L.string("project.memory.help"))
                }
                // 免责声明独占一行（VStack 默认中轴对齐 → 水平居中；可在设置关闭）
                if showDisclaimer {
                    HStack {
                        Text(L.string("chat.disclaimer"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .onAppear {
                // 工作区注册表刷新（新增 / 添加已有工作区后回到对话页即时反映）
                viewModel.reloadWorkspaces()
            }
        }
        .padding(.vertical, 8)
        .confirmationDialog(L.string("product.task.retry.title"), isPresented: Binding(get: { retryTarget != nil }, set: { if !$0 { retryTarget = nil } })) {
            Button(L.string("product.task.retry.continue")) {
                if let message = retryTarget {
                    let steps = (message.trace ?? []).filter(\.succeeded).map { $0.toolName + ": " + $0.resultPreview }.joined(separator: "\n")
                    viewModel.inputText = L.format("product.task.retry.prompt", steps)
                    isComposerFocused = true
                }
                retryTarget = nil
            }
            Button(L.string("product.task.retry.repeat"), role: .destructive) {
                if let message = retryTarget { viewModel.retryAnswer(messageId: message.id) }
                retryTarget = nil
            }
            Button(L.string("common.cancel"), role: .cancel) { retryTarget = nil }
        } message: {
            Text(L.format("product.task.retry.help", (retryTarget?.trace ?? []).filter(\.succeeded).map(\.toolName).joined(separator: ", ")))
        }
        .sheet(item: $knowledgeSource) { source in
            KnowledgeSourceView(item: source.item, citation: source.citation, history: source.history,
                isCurrentSpace: { spaceScope.selectedSpace == source.history.space && viewModel.space == source.history.space })
        }
        .sheet(item: $referenceSearch, onDismiss: {
            let route = pendingReferenceRoute; pendingReferenceRoute = nil
            if let route, route.space == spaceScope.selectedSpace { ProductRoute.post(route) }
        }) { context in
            referenceSearchSheet(context)
        }
        .sheet(isPresented: $showingTaskBudget) {
            ProductTaskBudgetEditor(service: spaceScope.makeProductPreferencesService(), initial: taskBudget, price: currentModelPrice,
                imageModel: reasoningProvider.map { CloudProvider.isImageGenerationModel($0.model) } ?? false) { composerPreferences.updateTaskBudget($0) }
        }
        .sheet(item: $goalEditor) { context in
            GoalSetupSheet(context: context, space: viewModel.space, workspaceName: activeWorkspaceName,
                permissionMode: viewModel.permissionMode(forSession: context.sessionID)) { definition in
                if let existing = context.existing { return await viewModel.resumeGoal(existing) }
                return await viewModel.startGoal(definition, expectedSessionID: context.sessionID, draftID: context.draftID)
            }
        }
        .confirmationDialog(L.string("product.context.summary"), isPresented: $showSummaryConfirmation) {
            Button(L.string("product.context.summary")) { Task { await viewModel.summarizeActiveSession() } }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.context.summary.help")) }
    }

    @ViewBuilder private func referenceSearchSheet(_ context: SearchReferencePresentation) -> some View {
        if let service = makeReferenceSearch(context.space), service.space == context.space {
            SpaceSearchView(model: SpaceSearchModel(service: service, includeHidden: viewModel.showHiddenSessions,
                isCurrent: { spaceScope.selectedSpace == context.space }), allowsActions: false,
                onOpen: { value in
                    guard spaceScope.selectedSpace == context.space else { return }
                    pendingReferenceRoute = SpaceSearchRoutes.source(value); referenceSearch = nil
                }, onQuote: { value in
                    try viewModel.appendSearchReference(value, expectedSessionID: context.sessionID)
                    referenceSearch = nil; isComposerFocused = true
                })
        } else { Text(L.string("error.database")).padding() }
    }

    private var quickPrompts: [String] { composerPreferences.snapshot.quickPrompts }
    var taskBudget: ProductTaskBudget { composerPreferences.snapshot.taskBudget }
    private var modelPrices: [ProductModelPrice] { composerPreferences.snapshot.modelPrices }

    func loadComposerPreferences() async {
        let space = viewModel.space
        guard let service = spaceScope.makeProductPreferencesService() else { return }
        if let message = await composerPreferences.reload(from: service, isCurrent: { spaceScope.isCurrent && spaceScope.space == space }) {
            guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space else { return }
            viewModel.errorMessage = message
        }
    }

    func loadEnabledProviders() async {
        let ticket = UUID(), space = viewModel.space
        providersLoadID = ticket
        do {
            let providers = try await spaceScope.providerService?.getAll() ?? []
            guard !Task.isCancelled, providersLoadID == ticket, spaceScope.isCurrent && spaceScope.space == space else { return }
            let enabled = providers.filter { $0.isEnabled }
            if enabledProviders != enabled { enabledProviders = enabled }
        } catch {
            guard !Task.isCancelled, providersLoadID == ticket, spaceScope.isCurrent && spaceScope.space == space else { return }
            viewModel.errorMessage = L.string("error.database")
        }
    }

    private var reasoningProvider: LLMProviderConfig? {
        enabledProviders.first { $0.id.uuidString == chatProviderId } ?? enabledProviders.first
    }

    var reasoningProfileKey: String {
        let identity = reasoningProvider.map { $0.id.uuidString + $0.model + ModelParameterService.endpointIdentity($0) } ?? ""
        return identity + (activeSession?.mode.rawValue ?? ChatMode.chat.rawValue) + modelParametersRevision.uuidString
    }

    func loadReasoningProfile() async {
        reasoningProfileReady = false
        guard let provider = reasoningProvider, let service = spaceScope.providerService?.modelParameters else { return }
        guard !CloudProvider.isImageGenerationModel(provider.model) else { return }
        let key = reasoningProfileKey, mode = activeSession?.mode ?? .chat
        do {
            let snapshot = try await service.load(provider: provider, mode: mode)
            guard !Task.isCancelled, key == reasoningProfileKey else { return }
            reasoningProfile = ModelReasoningProfile(endpoint: provider.endpoint, model: provider.model,
                capabilities: snapshot.capabilities, useQwenChatTemplate: snapshot.preferences.useQwenChatTemplate)
            chatReasoningEffort = reasoningProfile.selection(snapshot.preferences.reasoningEffort ?? reasoningProfile.automaticEffort)
            reasoningProfileReady = snapshot.capabilities?.supportsReasoning != false
        } catch {
            guard !Task.isCancelled, key == reasoningProfileKey else { return }
            viewModel.errorMessage = L.string("model.parameters.load_failed")
        }
    }

    private func setModelReasoningEffort(_ effort: ReasoningEffort) {
        guard reasoningProfileReady, let provider = reasoningProvider, let service = spaceScope.providerService?.modelParameters else { return }
        let mode = activeSession?.mode ?? .chat
        chatReasoningEffort = effort
        reasoningProfileReady = false
        Task {
            do { try await service.setReasoningEffort(effort, provider: provider, mode: mode) }
            catch {
                guard reasoningProvider?.id == provider.id, reasoningProvider?.model == provider.model,
                      (activeSession?.mode ?? .chat) == mode else { return }
                viewModel.errorMessage = L.string("model.parameters.save_failed")
                modelParametersRevision = UUID()
            }
        }
    }

    private var currentModelPrice: ProductModelPrice? {
        let selected = enabledProviders.first { $0.id.uuidString == chatProviderId } ?? enabledProviders.first
        guard let selected else { return nil }
        return modelPrices.first { $0.model == selected.model && $0.applies(to: selected) }
    }

    func loadFirstResult() async {
        let ticket = UUID(); firstResultLoadID = ticket
        do {
            let value = try await spaceScope.makeProductPreferencesService()?.firstTaskGuidance()
            guard firstResultLoadID == ticket, !Task.isCancelled else { return }
            if firstResult != value?.progress { firstResult = value?.progress }
            if firstTaskGuidanceHidden != value?.isHidden { firstTaskGuidanceHidden = value?.isHidden }
        } catch {
            guard firstResultLoadID == ticket, !Task.isCancelled else { return }
            HubLogger.shared.warning("First result guidance load failed: \(HubLogger.safeErrorSummary(error))")
            viewModel.errorMessage = L.actionableError(error, fallbackKey: "error.database")
        }
    }

    @ViewBuilder private var firstResultCard: some View {
        if let progress = firstResult, progress.verifiedAt == nil {
            FirstResultReviewCard(progress: progress, session: activeSession, isRunning: viewModel.isRunningHere,
                roots: viewModel.taskWorkspace(id: activeSession?.workspaceId)?.folderURLs ?? [],
                store: spaceScope.makeArtifactStore(), preferences: spaceScope.makeProductPreferencesService(),
                isCurrent: { inspection in
                    spaceScope.selectedSpace == viewModel.space && !viewModel.isRunningHere &&
                        FirstResultReview.matches(inspection, session: viewModel.activeSessionId.flatMap { viewModel.session(id: $0) })
                }, onResume: { ProductRoute.open(space: viewModel.space, page: "chat", sessionID: progress.sessionID) },
                onVerified: { firstResult = $0; firstTaskGuidanceHidden = true }, onError: { viewModel.errorMessage = $0 })
        } else if firstTaskGuidanceHidden == false, activeSession == nil || activeSession?.messages.isEmpty == true {
            Button(L.string("product.setup.title")) {
                NotificationCenter.default.post(name: Notification.Name("agroom.product.firstTask"), object: nil)
            }.controlSize(.small)
        }
    }

    private var composerSettingsRow: some View {
        HStack(spacing: 8) {
            if !enabledProviders.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .foregroundColor(.secondary)
                    Picker("", selection: $chatProviderId) {
                        ForEach(enabledProviders) { provider in
                            Text(provider.chatDisplayName)
                                .tag(provider.id.uuidString)
                        }
                    }
                    .pickerStyle(.menu)
                    .help(L.string("chat.provider.switch"))
                }
            }
            // 会话工作区：下拉切换当前会话归属的工作区（列表按此分组），
            // 同时决定该会话文件类工具的写入根；末尾提供新增 / 添加已有工作区入口
            Menu {
                ForEach(viewModel.workspaces) { workspace in
                    Button {
                        setActiveWorkspace(workspace.id)
                    } label: {
                        workspaceMenuLabel(workspace)
                    }
                }
                Divider()
                Button(L.string("workspace.add")) {
                    newWorkspaceName = ""
                    showNewWorkspaceSheet = true
                }
                Button(L.string("workspace.add_existing")) { addExistingWorkspace() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder.badge.gear")
                        .foregroundColor(.secondary)
                    Text(activeWorkspaceName)
                        .lineLimit(1)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(L.string("workspace.help"))
            if let workspace = activeWorkspace,
               let project = activeProject, project.workspaceID == workspace.id, project.space == workspace.space,
               let selected = project.configuration.knowledgeBaseIDs {
                Button { workspaceForProject = workspace } label: {
                    Label(selected.isEmpty ? L.string("project.knowledge.none") : L.format("project.knowledge.count", selected.count),
                          systemImage: "books.vertical")
                }
                .help(L.string("project.title"))
                .accessibilityIdentifier("chat.project.knowledge")
            }
            // 统一权限入口：一个按钮展示「运行范围 · 审批方式」，
            // 浮层内分别切换能力上限与审批者，并进入完整权限页面。
            permissionControl
            Toggle(isOn: Binding(get: { viewModel.isComposingGoal }, set: {
                viewModel.setGoalComposerEnabled($0)
                isComposerFocused = true
            })) {
                Label(L.string("goal.composer.mode"), systemImage: "target")
            }
            .toggleStyle(.button)
            .disabled(viewModel.isSendingGoalFromComposer || (!viewModel.isComposingGoal && !viewModel.canComposeGoal))
            .help(L.string("goal.composer.help"))
            .accessibilityIdentifier("chat.goal.mode")
            // 思考力度与累计用量常驻第一行。
            HStack(spacing: 4) {
                Image(systemName: "brain")
                    .foregroundColor(.secondary)
                Picker("", selection: Binding(get: { chatReasoningEffort }, set: { setModelReasoningEffort($0) })) {
                    ForEach(reasoningProfile.choices, id: \.self) { value in
                        Text(reasoningProfile.label(for: value)).tag(value)
                    }
                }
                .pickerStyle(.menu)
                .disabled(!reasoningProfileReady)
                .help(L.string("chat.reasoning.help"))
            }
            // 会话累计用量包含运行中已产生的 Token；无用量时显示零值。
            let totals = activeSession.map { viewModel.conversationTokenTotals(for: $0) } ?? (input: 0, output: 0)
            tokenTotalsLabel(totals)
            Button { showingComposerOptions.toggle() } label: {
                Label(L.string(showingComposerOptions ? "chat.composer.less" : "chat.composer.advanced"),
                    systemImage: showingComposerOptions ? "chevron.up" : "slider.horizontal.3")
            }
            .accessibilityIdentifier("chat.composer.advanced")
            .accessibilityValue(showingComposerOptions ? L.string("chat.composer.expanded") : L.string("chat.composer.collapsed"))
        }
        .font(.system(size: 14))
        .controlSize(.regular)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.vertical, 2)
    }

    private var composerAdvancedRow: some View {
        HStack(spacing: 8) {
            Button {
                goalEditor = .init(sessionID: viewModel.activeSessionId,
                    definition: .init(title: "", objective: viewModel.inputText, criteria: []))
            } label: { Label(L.string("goal.composer.settings"), systemImage: "target") }
                .disabled(!viewModel.canComposeGoal)
                .accessibilityIdentifier("chat.goal.setup")
            Toggle(L.string("project.memory.exclude"), isOn: Binding(get: { viewModel.excludesMemoryForNextTurn }, set: { viewModel.excludesMemoryForNextTurn = $0 }))
                .toggleStyle(.checkbox).help(L.string("project.memory.help")).accessibilityIdentifier("chat.memory.exclude")
            if let workspace = activeWorkspace {
                Button { workspaceForProject = workspace } label: { Label(L.string("project.title"), systemImage: "folder.badge.gear") }
            }
            Button { showingTaskBudget = true } label: {
                Label(taskBudget.enabled ? L.format("product.budget.short", taskBudget.maxTokens / 1_000, taskBudget.minutes) : L.string("product.budget.title"), systemImage: "gauge.with.dots.needle.50percent")
            }
            .disabled(activeSessionIsRunning || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil)
            if let project = activeProject, let workspace = activeWorkspace, project.workspaceID == workspace.id, project.space == workspace.space {
                Button { workspaceForProject = workspace } label: {
                    Label(L.format("project.summary", project.configuration.knowledgeBaseIDs.map { L.format("project.knowledge.count", $0.count) } ?? L.string("project.knowledge.all.short"), project.configuration.preferredSkillNames.count), systemImage: "folder.badge.gear")
                }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
            Button { showSummaryConfirmation = true } label: {
                Label(L.string("product.context.summary"), systemImage: "text.badge.minus")
            }
            .disabled(viewModel.isSummarizing || activeSessionIsRunning || activeSession == nil || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil)
        }
        .font(.system(size: 13))
        .controlSize(.regular)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.vertical, 2)
    }

    /// 输入框有可发内容（文本去空白或附件）
    private var hasRunnableInput: Bool {
        !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !viewModel.pendingAttachments.isEmpty
    }

    /// Enter 沿用排队语义，确认/提问等待也属于尚未完成的轮次。
    private var canSend: Bool {
        if viewModel.goalIsCommittingReceipt { return false }
        if viewModel.isSendingGoalFromComposer { return false }
        if viewModel.isComposingGoal { return viewModel.canSubmitComposerGoal }
        return hasRunnableInput && viewModel.canSendAfterCurrent
    }

    private var attachmentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(viewModel.pendingAttachments, id: \.self) { url in
                    HStack(spacing: 4) {
                        Image(systemName: AttachmentService.isAudio(url: url) ? "waveform" : "doc")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text(url.lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 160, alignment: .leading)
                        Button(action: { viewModel.removeAttachment(url) }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(6)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    func installPasteEventMonitor() {
        guard pasteEventMonitor == nil else { return }
        pasteEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection([.command, .control, .option]) == [.command],
                  event.charactersIgnoringModifiers?.lowercased() == "v",
                  viewModel.handlePasteboard(.general) else { return event }
            return nil
        }
    }

    func removePasteEventMonitor() {
        guard let pasteEventMonitor else { return }
        NSEvent.removeMonitor(pasteEventMonitor)
        self.pasteEventMonitor = nil
    }

    private func selectAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        viewModel.addAttachments(panel.urls)
    }
}
