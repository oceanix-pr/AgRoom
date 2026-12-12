import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

/// 个人可复用提示词片段（按当前空间独立存储于 UserDefaults）。
struct ChatPromptSnippet: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var trigger: String
    var title: String
    var content: String

    init(id: UUID = UUID(), trigger: String, title: String, content: String) {
        self.id = id
        self.trigger = trigger
        self.title = title
        self.content = content
    }
}

@MainActor
enum ChatPromptSnippetStore {
    static let preferencesKey = "chat.prompt-snippets"

    private static func key(for space: AppSpace) -> String {
        "agroom.chat.promptSnippets.\(space.rawValue)"
    }

    static func loadLegacy(space: AppSpace) -> [ChatPromptSnippet] {
        guard let data = UserDefaults.standard.data(forKey: key(for: space)),
              let items = try? JSONDecoder().decode([ChatPromptSnippet].self, from: data) else {
            return []
        }
        return items
    }

    static func load(space: AppSpace) -> [ChatPromptSnippet] {
        loadLegacy(space: space)
    }

    static func save(_ items: [ChatPromptSnippet], space: AppSpace) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: key(for: space))
    }
}

enum SlashSuggestionItem: Identifiable, Equatable {
    case command(AppMenuCommand)
    case snippet(ChatPromptSnippet)
    case skill(name: String, alias: String)
    case workflow(TeamWorkflow)

    var id: String {
        switch self {
        case .command(let cmd): "cmd:\(cmd.rawValue)"
        case .snippet(let item): "snip:\(item.id.uuidString)"
        case .skill(let name, _): "skill:\(name)"
        case .workflow(let mode): "mode:\(mode.rawValue)"
        }
    }
}

/// The composer suggests app actions, space-scoped personal prompt snippets, skills and collaboration modes
/// for a single-line slash query in one unified popover.
/// A slash elsewhere in ordinary message text keeps its normal send behavior.
@MainActor
enum ComposerSlashCommandSuggestions {
    static let commands: [AppMenuCommand] = [.newChat, .search, .taskCenter, .artifactLibrary]

    static func matches(_ text: String, title: (AppMenuCommand) -> String) -> [AppMenuCommand] {
        matches(text, snippets: [], skills: [], includeWorkflows: false, title: title).compactMap {
            if case .command(let cmd) = $0 { return cmd }
            return nil
        }
    }

    static func matches(
        _ text: String,
        snippets: [ChatPromptSnippet],
        skills: [Skill] = [],
        includeWorkflows: Bool = false,
        title: (AppMenuCommand) -> String
    ) -> [SlashSuggestionItem] {
        guard text.first == "/" else { return [] }
        let query = String(text.dropFirst())
        guard query.count <= 40,
              query.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return [] }
        let matchedSnippets: [SlashSuggestionItem] = snippets.filter { item in
            query.isEmpty
                || item.trigger.localizedStandardContains(query)
                || item.title.localizedStandardContains(query)
        }.map { .snippet($0) }
        let matchedSkills: [SlashSuggestionItem] = skills.filter { skill in
            ArrangementCatalog.matches(query, name: skill.name, alias: skill.alias)
        }.prefix(5).map { .skill(name: $0.name, alias: $0.alias) }
        let matchedWorkflows: [SlashSuggestionItem] = includeWorkflows
            ? TeamWorkflow.allCases.filter {
                ArrangementCatalog.matches(query, name: $0.rawValue, alias: $0.displayName)
            }.map { .workflow($0) }
            : []
        let matchedCommands: [SlashSuggestionItem] = commands.filter { command in
            query.isEmpty
                || title(command).localizedStandardContains(query)
                || command.rawValue.localizedStandardContains(query)
        }.map { .command($0) }
        return matchedSnippets + matchedSkills + matchedWorkflows + matchedCommands
    }
}

/// 保留原生多行 TextField 的编辑、输入法与内部滚动行为。
/// 空态按当前字号占一行，最多自适应增长到八行后在框内滚动，适配桌面端长提示词与多段指令编辑。
struct ComposerTextInputStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .readingBodyFont()
            .textFieldStyle(.plain)
            .lineLimit(1...8)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.top, 2)
    }
}

/// Measure the complete current label, independently of native menu item widths.
/// Let the toolbar wrap controls instead of capping or truncating the selection.
struct ComposerSelectionMenu<Options: View>: View {
    let value: String
    let title: String
    let helpText: String
    var showsTitle = false
    var systemImage: String? = nil
    @ViewBuilder var options: () -> Options

    var body: some View {
        Menu { options() } label: {
            if let systemImage {
                HStack(spacing: 4) {
                    Image(systemName: systemImage)
                    Text(verbatim: value)
                        .lineLimit(1)
                        .fixedSize()
                }
            } else if showsTitle {
                Text("\(Text(verbatim: title).foregroundStyle(.secondary)) \(Text(verbatim: value))")
                    .lineLimit(1)
                    .fixedSize()
            } else {
                Text(verbatim: value)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .toolbarMenuSurface()
        .accessibilityLabel(title)
        .accessibilityValue(value)
        .help(helpText)
    }
}

/// 与最左附件按钮统一的工具栏开关样式（悬停圆角浅底、按压反馈与激活强调态）。
struct ComposerGoalToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: { configuration.label }
            .buttonStyle(ToolbarActionButtonStyle(isActive: configuration.isOn))
            .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// 三个稳定子视图依次为附件、常用配置和发送动作。
/// 宽时同排，窄时配置独占上方并自行换行，底行保留附件与发送。
/// 只在 Layout 内测量，不回写观察态，也不复制带菜单 / 浮层的控件。
struct ComposerToolbarLayout: Layout {
    var spacing: CGFloat = 8
    var rowSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(subviews, width: proposal.width).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangement(subviews, width: bounds.width)
        for (index, frame) in result.frames.enumerated() {
            // 与系统 Layout 一样由 SwiftUI 处理 RTL，不在这里二次镜像。
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: UnitPoint(x: 0, y: 0), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrangement(_ subviews: Subviews, width proposedWidth: CGFloat?) -> (size: CGSize, frames: [CGRect]) {
        guard subviews.count == 3 else { return (.zero, []) }
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = ideals.reduce(0) { $0 + $1.width } + spacing * 2
        let width = proposedWidth.flatMap { $0.isFinite ? max(0, $0) : nil } ?? inlineWidth
        if inlineWidth <= width {
            let height = ideals.map(\.height).max() ?? 0
            let origins = [CGFloat.zero, ideals[0].width + spacing, width - ideals[2].width]
            let frames = ideals.indices.map { index in
                CGRect(x: origins[index], y: (height - ideals[index].height) / 2,
                    width: ideals[index].width, height: ideals[index].height)
            }
            return (CGSize(width: width, height: height), frames)
        }

        let settings = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        // 为附件保留原有点击区；发送区始终使用固定点击区的纯图标，包括「立即发送」。
        let actions = subviews[2].sizeThatFits(ProposedViewSize(
            width: max(0, width - ideals[0].width - spacing), height: nil))
        let actionRowHeight = max(ideals[0].height, actions.height)
        let actionRowY = settings.height + rowSpacing
        return (CGSize(width: width, height: actionRowY + actionRowHeight), [
            CGRect(x: 0, y: actionRowY + (actionRowHeight - ideals[0].height) / 2,
                width: ideals[0].width, height: ideals[0].height),
            CGRect(origin: .zero, size: CGSize(width: width, height: settings.height)),
            CGRect(x: width - actions.width, y: actionRowY + (actionRowHeight - actions.height) / 2,
                width: actions.width, height: actions.height)
        ])
    }
}

extension ChatView {

    /// 当前活跃会话是否正在运行引擎轮（其他会话后台运行时本会话输入栏不显示停止态，
    /// 避免"在 B 会话点了停止图标，把后台运行的 A 打断"）
    private var activeSessionIsRunning: Bool {
        viewModel.hasUnfinishedTurnHere
    }

    func editNextArrangement(shortcut: String? = nil) {
        viewModel.arrangementEditor = ArrangementPresentation(owner: viewModel.activeSessionId, shortcutText: shortcut)
    }

    private var arrangementShortcut: ArrangementShortcut? {
        guard !slashSuggestionsDismissed, !viewModel.isComposingGoal, viewModel.activeSkillGenerationOffer == nil else { return nil }
        guard slashSuggestions.isEmpty else { return nil }
        return ArrangementShortcut.trailing(in: viewModel.inputText)
    }

    private var slashSuggestions: [SlashSuggestionItem] {
        guard !slashSuggestionsDismissed, !viewModel.isComposingGoal,
              viewModel.activeSkillGenerationOffer == nil else { return [] }
        let _ = snippetRevision
        let dbSnippets = composerPreferences.snapshot.promptSnippets
        let snippets = dbSnippets.isEmpty ? ChatPromptSnippetStore.load(space: viewModel.space) : dbSnippets
        let skills = slashCatalogLoadedSpace == viewModel.space ? slashArrangementCatalog.skills : []
        return ComposerSlashCommandSuggestions.matches(
            viewModel.inputText,
            snippets: snippets,
            skills: skills,
            includeWorkflows: true
        ) {
            L.string($0.labelKey)
        }
    }

    private func loadSlashArrangementCatalogIfNeeded() async {
        let space = viewModel.space
        guard slashCatalogLoadedSpace != space else { return }
        do {
            let loaded = try await ArrangementCatalog.load(scope: viewModel.spaceScope, space: space)
            guard !Task.isCancelled, viewModel.space == space, viewModel.spaceScope.isCurrent else { return }
            slashArrangementCatalog = loaded
            slashCatalogLoadedSpace = space
        } catch {
            // Skills remain optional inside the slash menu; commands and snippets still work.
        }
    }

    private var isInputMethodComposing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private func moveSlashSelection(by offset: Int) -> KeyPress.Result {
        let items = slashSuggestions
        guard isComposerFocused, !isInputMethodComposing, !items.isEmpty else { return .ignored }
        slashSelectionIndex = (slashSelectionIndex + offset + items.count) % items.count
        return .handled
    }

    private func chooseSlashItem(_ item: SlashSuggestionItem) {
        guard slashSuggestions.contains(item), !isInputMethodComposing else { return }
        switch item {
        case .snippet(let snippet):
            viewModel.inputText = snippet.content
            viewModel.saveDraftForActive()
            slashSelectionIndex = 0
            slashSuggestionsDismissed = true
            isComposerFocused = true
        case .skill(let slug, _):
            let capturedSpace = viewModel.space
            guard spaceScope.selectedSpace == capturedSpace else { return }
            let owner = viewModel.activeSessionId
            if viewModel.composerArrangement?.pinned != false {
                viewModel.inputText = ""
                viewModel.setArrangement(ComposerArrangement(spec: .skill(slug), names: [:], pinned: false), for: owner)
                viewModel.saveDraftForActive()
            } else {
                viewModel.arrangementEditor = ArrangementPresentation(owner: owner, shortcutText: viewModel.inputText, suggestion: .skill(slug))
            }
            slashSelectionIndex = 0
            slashSuggestionsDismissed = true
            isComposerFocused = true
        case .workflow(let mode):
            let capturedSpace = viewModel.space
            guard spaceScope.selectedSpace == capturedSpace else { return }
            let owner = viewModel.activeSessionId
            viewModel.arrangementEditor = ArrangementPresentation(owner: owner, shortcutText: viewModel.inputText, suggestion: .workflow(mode))
            slashSelectionIndex = 0
            slashSuggestionsDismissed = true
        case .command(let command):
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
    }

    private func slashCommandIcon(_ command: AppMenuCommand) -> String {
        switch command {
        case .newChat: "square.and.pencil"
        case .quickCapture: "bolt.horizontal.circle"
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

    private var composerActionIcon: String {
        if !slashSuggestions.isEmpty { return "arrow.turn.down.left.circle.fill" }
        if activeSessionIsRunning { return hasRunnableInput ? "clock" : "stop.circle.fill" }
        return "arrow.up.circle.fill"
    }

    private func slashSuggestionsView(_ items: [SlashSuggestionItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L.string("chat.slash.hint"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L.string("chat.snippets.manage")) {
                    slashSuggestionsDismissed = true
                    showingSnippetManager = true
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Button {
                    chooseSlashItem(item)
                } label: {
                    HStack(spacing: 9) {
                        switch item {
                        case .snippet(let snippet):
                            Image(systemName: "text.badge.star")
                                .meetIcon(.control)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 16)
                            Text("/" + snippet.trigger)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(snippet.title)
                                .lineLimit(1)
                        case .skill(let name, let alias):
                            Image(systemName: "wand.and.stars")
                                .meetIcon(.control)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 16)
                            Text(alias.isEmpty ? name : alias)
                                .lineLimit(1)
                            if !alias.isEmpty {
                                Text("/" + name)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Text(L.string("nav.skills"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        case .workflow(let mode):
                            Image(systemName: mode.symbol)
                                .meetIcon(.control)
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            Text(mode.displayName)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(L.string("nav.team"))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        case .command(let command):
                            Image(systemName: slashCommandIcon(command))
                                .meetIcon(.control)
                                .frame(width: 16)
                            Text(L.string(command.labelKey))
                                .lineLimit(1)
                        }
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
            }
        }
        .padding(6)
        .frame(maxWidth: 400)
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

    private var hasBlockingPromptCard: Bool {
        !teamApprovalRequests.isEmpty
            || viewModel.pendingConfirmation != nil
            || viewModel.pendingQuestion != nil
    }

    var inputBar: some View {
        VStack(spacing: 6) {
            firstResultCard
            if !hasBlockingPromptCard, let sessionID = viewModel.activeSessionId, let items = viewModel.recentlyAddedMemories[sessionID], !items.isEmpty {
                HStack(spacing: 8) {
                    Button {
                        showingRecentMemoriesPopover.toggle()
                    } label: {
                        Label(L.format("product.memory.added", items.count), systemImage: "brain.head.profile")
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                    .popover(isPresented: $showingRecentMemoriesPopover, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(L.string("product.memory.preview_title"), systemImage: "brain.head.profile")
                                    .font(.headline)
                                Spacer()
                                Button(L.string("product.memory.review")) {
                                    showingRecentMemoriesPopover = false
                                    ProductRoute.open(space: viewModel.space, page: "memory")
                                }
                                .buttonStyle(.link)
                                .font(.caption)
                            }
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(items) { item in
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(item.category.localizedLabel)
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                            Text(item.content)
                                                .font(.caption)
                                                .textSelection(.enabled)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        .padding(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
                                    }
                                }
                            }
                            .frame(maxHeight: 220)
                            HStack {
                                Spacer()
                                Button(L.string("product.memory.undo"), role: .destructive) {
                                    showingRecentMemoriesPopover = false
                                    Task { await viewModel.undoAutomaticMemories(sessionID: sessionID) }
                                }
                                .controlSize(.small)
                                .disabled(viewModel.undoingMemorySessions.contains(sessionID))
                            }
                        }
                        .padding(14)
                        .frame(width: 360)
                    }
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
            // 待发附件与结构化引用芯片（均可逐个预览与移除，不污染输入框文本）
            if !viewModel.pendingAttachments.isEmpty || !viewModel.pendingReferences.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if !viewModel.pendingReferences.isEmpty {
                        referenceChips
                    }
                    if !viewModel.pendingAttachments.isEmpty {
                        attachmentChips
                    }
                }
            }
            if viewModel.isComposingGoal {
                GoalComposerNotice(hasAttachments: !viewModel.pendingAttachments.isEmpty,
                    hasReferences: !viewModel.pendingReferences.isEmpty,
                    hasArrangement: viewModel.composerArrangement != nil,
                    objectiveIsTooLong: viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).count > 8_000,
                    submitting: viewModel.isSendingGoalFromComposer,
                    taskBudgetEnabled: taskBudget.enabled,
                    onOpenAdvancedSettings: viewModel.canComposeGoal ? {
                        goalEditor = .init(sessionID: viewModel.activeSessionId,
                            definition: .init(title: "", objective: viewModel.inputText, criteria: []))
                    } : nil,
                    onClearReferences: {
                        viewModel.pendingReferences.removeAll()
                        viewModel.saveDraftForActive()
                    },
                    onCancel: { viewModel.setGoalComposerEnabled(false) })
                    .padding(.horizontal, 16)
            }
            if !viewModel.isComposingGoal, let choice = viewModel.composerArrangement {
                HStack(spacing: 8) {
                    Button { editNextArrangement() } label: {
                        Label(choice.summary, systemImage: choice.pinned ? "pin.fill" : "person.crop.circle.badge.checkmark")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    if case let .team(workflow, stages) = choice.spec, stages.count >= 2 {
                        let quickModes: [TeamWorkflow] = stages.count == 3
                            ? [.parallel, .pipeline, .review, .discussion]
                            : [.parallel, .pipeline, .discussion]
                        HStack(spacing: 4) {
                            ForEach(quickModes, id: \.self) { mode in
                                let active = workflow == mode
                                Button {
                                    var updated = ArrangementDraft(choice)
                                    updated.setWorkflow(mode)
                                    if let spec = updated.spec, spec.isValid {
                                        viewModel.setArrangement(
                                            ComposerArrangement(spec: spec, names: choice.names, pinned: choice.pinned),
                                            for: viewModel.activeSessionId
                                        )
                                        viewModel.saveDraftForActive()
                                    }
                                } label: {
                                    Text(mode.displayName)
                                        .font(.caption2.weight(active ? .semibold : .regular))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule().fill(active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08))
                                        )
                                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    Button {
                        viewModel.setArrangement(
                            ComposerArrangement(spec: choice.spec, names: choice.names, pinned: !choice.pinned),
                            for: viewModel.activeSessionId
                        )
                        viewModel.saveDraftForActive()
                    } label: {
                        Image(systemName: choice.pinned ? "pin.fill" : "pin")
                            .meetIcon(.inline)
                            .foregroundStyle(choice.pinned ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L.string("chat.arrange.pin"))
                    .accessibilityLabel(L.string("chat.arrange.pin"))
                    Button {
                        viewModel.setArrangement(nil, for: viewModel.activeSessionId)
                        viewModel.saveDraftForActive()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .meetIcon(.inline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L.string("common.delete"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.accentColor.opacity(0.2), lineWidth: 1)
                )
                .padding(.horizontal, 16)
            }
            composerActiveOverridesRow
            if let shortcut = arrangementShortcut {
                ChatArrangementSuggestions(model: viewModel, shortcut: shortcut, sourceText: viewModel.inputText, owner: viewModel.activeSessionId)
                    .id(viewModel.activeSessionId)
                    .padding(.horizontal, 16)
            }
            if !slashSuggestions.isEmpty {
                slashSuggestionsView(slashSuggestions)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .task(id: viewModel.space) { await loadSlashArrangementCatalogIfNeeded() }
            }
            VStack(alignment: .leading, spacing: 8) {
                TextField(
                    // 入队模式以本会话的运行轮为准（其他会话在跑时本会话仍可正常发送）
                    viewModel.isComposingGoal ? L.string("goal.composer.placeholder")
                        : (activeSessionIsRunning ? L.string("chat.placeholder.queued")
                            : L.format("chat.placeholder.shortcuts", L.dispatcherName())),
                    text: $viewModel.inputText,
                    axis: .vertical
                )
                    .modifier(ComposerTextInputStyle())
                    .onChange(of: viewModel.inputText) { oldText, newText in
                        // 草稿实时持久化（切会话/重启均不丢）
                        viewModel.saveDraftForActive()
                        if oldText != newText {
                            slashSelectionIndex = 0
                            slashSuggestionsDismissed = false
                        }
                    }
                    .accessibilityIdentifier("chat.composer.input")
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
                              !slashSuggestions.isEmpty || arrangementShortcut != nil else { return .ignored }
                        slashSuggestionsDismissed = true
                        return .handled
                    }
                    .onSubmit {
                        // Input method Return commits marked text before it becomes
                        // a chat submission or a slash-command selection.
                        guard !isInputMethodComposing else { return }
                        let items = slashSuggestions
                        if !items.isEmpty {
                            chooseSlashItem(items[min(slashSelectionIndex, items.count - 1)])
                            return
                        }
                        if arrangementShortcut?.agents == true {
                            editNextArrangement(shortcut: viewModel.inputText); return
                        }
                        if canSend {
                            viewModel.send()
                        }
                    }

                ComposerToolbarLayout {
                    HStack(spacing: 8) {
                        composerAttachmentActions
                    }
                    composerSettingsRow
                    HStack(spacing: 8) {
                        composerSendActions
                    }
                }
            }
            .padding(.horizontal, ComposerLayout.innerInset)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(
                        isDropTargeted || isComposerFocused
                            ? Color(nsColor: .keyboardFocusIndicatorColor)
                            : Color(nsColor: .separatorColor),
                        lineWidth: isDropTargeted || isComposerFocused || colorSchemeContrast == .increased ? 2 : 1
                    )
            )
            .padding(.horizontal, ComposerLayout.outerInset)
            // 拖放文件到输入区 → 并入待发附件
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                viewModel.handleDrop(providers)
                return true
            }

            // 常用配置已移入输入框；高级设置、运行中记忆排除状态和免责声明仍在框外。
            VStack(spacing: 4) {
                if showingComposerOptions {
                    composerAdvancedRow
                }
                if viewModel.isMemoryExcludedInCurrentRun && !viewModel.excludesMemoryForNextTurn {
                    Label(L.string("project.memory.current"), systemImage: "brain")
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
                    let succeededSteps = (message.trace ?? []).filter(\.succeeded)
                    let steps = succeededSteps.map {
                        "\(ChatView.localizedToolName($0.toolName, agentDisplayName: { viewModel.agentDisplayName(forToolName: $0) })): \($0.resultPreview)"
                    }.joined(separator: "\n")
                    if !steps.isEmpty {
                        let truncated = steps.count > 8_000
                        let excerpt = truncated ? String(steps.prefix(8_000)) : steps
                        let ref = ChatMessageReference(
                            kind: "trace",
                            title: L.format("product.task.retry.ref_title", succeededSteps.count),
                            content: excerpt,
                            truncated: truncated,
                            sourceID: message.id.uuidString
                        )
                        viewModel.addReferences([ref])
                    }
                    viewModel.inputText = L.string("product.task.retry.short_prompt")
                    viewModel.saveDraftForActive()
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
        .sheet(item: $previewingAttachment) { attachment in
            ImageViewerSheet(attachment: attachment)
        }
        .sheet(item: $referenceSearch, onDismiss: {
            let route = pendingReferenceRoute; pendingReferenceRoute = nil
            if let route, route.space == spaceScope.selectedSpace { ProductRoute.post(route) }
        }) { context in
            referenceSearchSheet(context)
        }
        .sheet(item: $viewModel.arrangementEditor) {
            ChatArrangementEditor(model: viewModel, presentation: $0)
        }
        .sheet(isPresented: $showingTaskBudget) {
            ProductTaskBudgetEditor(service: spaceScope.makeProductPreferencesService(), initial: taskBudget, price: currentModelPrice,
                imageModel: selectedModel.map { CloudProvider.isImageGenerationModel($0.provider.model) } ?? false,
                space: viewModel.space) { composerPreferences.updateTaskBudget($0) }
        }
        .sheet(item: $goalEditor) { context in
            GoalSetupSheet(context: context, space: viewModel.space, workspaceName: activeWorkspaceName,
                permissionMode: viewModel.permissionMode(forSession: context.sessionID),
                taskBudgetEnabled: taskBudget.enabled) { definition in
                if let existing = context.existing { return await viewModel.resumeGoal(existing) }
                return await viewModel.startGoal(definition, expectedSessionID: context.sessionID, draftID: context.draftID)
            }
        }
        .confirmationDialog(L.string("product.context.summary"), isPresented: $showSummaryConfirmation) {
            Button(L.string("product.context.summary")) { Task { await viewModel.summarizeActiveSession() } }
            Button(L.string("common.cancel"), role: .cancel) {}
        } message: { Text(L.string("product.context.summary.help")) }
        .sheet(isPresented: $showingSnippetManager) {
            ChatPromptSnippetManagerSheet(
                space: viewModel.space,
                preferencesService: spaceScope.makeProductPreferencesService(),
                onUse: { content in
                    viewModel.inputText = content
                    viewModel.saveDraftForActive()
                    showingSnippetManager = false
                    isComposerFocused = true
                },
                onChanged: {
                    snippetRevision += 1
                    Task { await loadComposerPreferences() }
                }
            )
        }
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

    var quickPrompts: [String] { composerPreferences.snapshot.quickPrompts }
    var taskBudget: ProductTaskBudget { composerPreferences.snapshot.taskBudget }
    private var modelPrices: [ProductModelPrice] { composerPreferences.snapshot.modelPrices }

    func loadComposerPreferences() async {
        let space = viewModel.space
        guard let service = spaceScope.makeProductPreferencesService() else { return }
        if let message = await composerPreferences.reload(from: service, space: space, isCurrent: { spaceScope.isCurrent && spaceScope.space == space }) {
            guard !Task.isCancelled, spaceScope.isCurrent && spaceScope.space == space else { return }
            viewModel.errorMessage = message
        }
    }

    private var selectedModel: ChatModelChoice? { viewModel.selectedChatModel(for: viewModel.activeSessionId) }

    private var providerMenu: some View {
        let sessionID = viewModel.activeSessionId, choice = selectedModel
        let value = choice?.provider.chatDisplayName ?? L.string("agents.model.unavailable")
        let title = L.string("chat.provider.switch")
        let hint = choice != nil ? value + "\n" + title : L.string(viewModel.chatModels.isEmpty
            ? "error.actionable.provider_missing" : "model.parameters.provider_changed")
        return ComposerSelectionMenu(value: value, title: title, helpText: hint, systemImage: "cpu") {
            ForEach(viewModel.chatModels) { option in
                Button { viewModel.chooseProvider(option.id, for: sessionID) } label: {
                    if option.id == choice?.id { Label(option.provider.chatDisplayName, systemImage: "checkmark") }
                    else { Text(verbatim: option.provider.chatDisplayName) }
                }
            }
        }
        .disabled(viewModel.chatModels.isEmpty || !viewModel.isLoaded || viewModel.startingFirstTask
            || viewModel.isActiveSessionBackgroundOwned || activeSession?.isMessagesLoaded == false
            || sessionID.flatMap { viewModel.pendingProviderIDs[$0] } != nil)
        .accessibilityIdentifier("chat.composer.provider")
    }

    private var reasoningMenu: some View {
        let choice = selectedModel
        let profile = ModelReasoningProfile(endpoint: choice?.provider.endpoint ?? "", model: choice?.provider.model ?? "",
            capabilities: choice?.parameters.capabilities, useQwenChatTemplate: choice?.parameters.preferences.useQwenChatTemplate)
        let effort = profile.selection(choice?.parameters.preferences.reasoningEffort ?? profile.automaticEffort)
        let supported = choice.map { !CloudProvider.isImageGenerationModel($0.provider.model) && $0.parameters.capabilities?.supportsReasoning != false } ?? false
        return ComposerSelectionMenu(value: supported ? profile.label(for: effort) : "—", title: L.string("chat.reasoning.title"),
            helpText: L.string("chat.reasoning.title") + "\n" + L.string("chat.reasoning.help"), systemImage: "brain") {
            Section(L.string("chat.reasoning.title")) {
                Picker(L.string("chat.reasoning.title"), selection: Binding(
                    get: { effort },
                    set: { if let choice { viewModel.chooseReasoning($0, for: choice) } }
                )) {
                    ForEach(profile.choices, id: \.self) { option in
                        Text(profile.label(for: option)).tag(option)
                    }
                }
                .pickerStyle(.inline)
            }
        }
        .disabled(!supported || choice.map { viewModel.pendingReasoning[$0.id] != nil } == true)
        .accessibilityIdentifier("chat.composer.reasoning")
    }

    private var currentModelPrice: ProductModelPrice? {
        guard let selected = selectedModel?.provider else { return nil }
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
                onRequestFileDraft: {
                    viewModel.inputText = L.string("product.setup.check.ask_file.prompt")
                    viewModel.saveDraftForActive()
                    isComposerFocused = true
                },
                onVerified: { firstResult = $0; firstTaskGuidanceHidden = true }, onError: { viewModel.errorMessage = $0 })
        }
    }

    @ViewBuilder
    private var composerAttachmentActions: some View {
        Button(action: selectAttachments) {
            Image(systemName: "paperclip")
                .meetIcon(.control)
        }
        .buttonStyle(IconActionButtonStyle(.standard))
        .disabled(
            activeSessionIsRunning || viewModel.isComposingGoal
                || viewModel.pendingConfirmation != nil
                || viewModel.pendingQuestion != nil
                || viewModel.activeSkillGenerationOffer != nil
        )
        .help(L.string("chat.attach.add"))
        .accessibilityLabel(L.string("chat.attach.add"))
        .accessibilityIdentifier("chat.composer.attach")
    }

    @ViewBuilder
    private var composerSendActions: some View {
        if let previous = prePolishPrompt, !isPolishingPrompt {
            Button {
                viewModel.inputText = previous
                viewModel.saveDraftForActive()
                prePolishPrompt = nil
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
                    .meetIcon(.navigation)
            }
            .buttonStyle(IconActionButtonStyle(.standard))
            .help(L.string("chat.polish.undo"))
        }

        if hasInputText || isPolishingPrompt {
            Button { polishPromptWithAuxiliaryModel() } label: {
                if isPolishingPrompt {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                        .meetIcon(.navigation)
                }
            }
            .buttonStyle(IconActionButtonStyle(.standard))
            .disabled(isPolishingPrompt || viewModel.isComposingGoal || activeSessionIsRunning
                || !hasInputText || viewModel.activeSkillGenerationOffer != nil)
            .help(L.string("chat.polish.hint"))
            .accessibilityLabel(L.string("chat.polish.title"))
            .accessibilityIdentifier("chat.composer.polish")
        }

        if !viewModel.isComposingGoal, slashSuggestions.isEmpty,
           activeSessionIsRunning, hasInputText {
            Button { viewModel.send(mode: .immediate) } label: {
                Image(systemName: "bolt")
                    .meetIcon(.navigation, weight: .medium)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(IconActionButtonStyle(.standard))
            .disabled(!hasRunnableInput || !viewModel.canSendImmediately)
            .help(L.string("chat.send.immediate_hint"))
            .accessibilityLabel(L.string("chat.send.immediate"))
            .accessibilityIdentifier("chat.composer.sendImmediately")
        }

        Button(action: {
            let items = slashSuggestions
            if !items.isEmpty {
                chooseSlashItem(items[min(slashSelectionIndex, items.count - 1)])
                return
            }
            prePolishPrompt = nil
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
            Group {
                if viewModel.isStoppingHere {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: composerActionIcon)
                        .meetIcon(.prominent)
                        .foregroundStyle(activeSessionIsRunning && !hasRunnableInput && slashSuggestions.isEmpty
                            ? Color.red : Color.accentColor)
                }
            }
        }
        .buttonStyle(IconActionButtonStyle(.standard))
        // 斜杠建议可见时打开选中操作，不发送模型请求；其余状态沿用发送/停止语义。
        // Enter 与箭头均完成后发送；立即发送有独立入口，不受队列满员限制。
        .disabled(composerActionDisabled)
        .help(composerActionLabel)
        .accessibilityLabel(composerActionLabel)
        .accessibilityIdentifier("chat.composer.primary")
    }

    /// 当前是否有偏离默认值的已折叠配置：用于在主栏精简后仍保持状态可感知。
    private var goalToggleHelpText: String {
        guard !viewModel.isComposingGoal && !viewModel.canComposeGoal else {
            return L.string("goal.composer.help")
        }
        if viewModel.activeGoal?.status.isTerminal == false {
            return L.string("goal.composer.disabled.active_goal")
        }
        if viewModel.activeQueueHasBacklog {
            return L.string("goal.composer.disabled.queue")
        }
        if viewModel.hasUnfinishedTurnHere || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil {
            return L.string("goal.composer.disabled.busy")
        }
        return L.string("goal.composer.help")
    }

    private var hasHiddenOverrides: Bool {
        taskBudget.enabled
            || viewModel.excludesMemoryForNextTurn
    }

    /// 当前会话最近一轮的上下文占用水位（计入当前待发草稿与引用芯片的预估增量，>= 70% 时在发送前主动预警）。
    private var contextFillStatus: (ratio: Double, used: Int, draftDelta: Int, budget: Int)? {
        guard let session = activeSession,
              let report = session.messages.reversed().first(where: { $0.role == .assistant && $0.contextReport != nil })?.contextReport,
              let budget = report.contextTokenBudget, budget > 0 else { return nil }
        let baseUsed = report.contextCompression?.tokensAfter ?? report.estimatedTokens
        guard baseUsed > 0 else { return nil }
        let pendingChars = viewModel.inputText.count + viewModel.pendingReferences.reduce(0) { $0 + $1.content.count }
        let draftDelta = pendingChars > 0 ? max(0, pendingChars / 3) : 0
        let projected = baseUsed + draftDelta
        let ratio = min(1.0, Double(projected) / Double(budget))
        return ratio >= 0.70 ? (ratio, projected, draftDelta, budget) : nil
    }

    private var projectKnowledgeSummary: (workspace: ChatWorkspace, label: String, hasSelection: Bool)? {
        guard let workspace = activeWorkspace,
              let project = activeProject,
              project.workspaceID == workspace.id,
              project.space == workspace.space,
              let selected = project.configuration.knowledgeBaseIDs else { return nil }
        let text = selected.isEmpty ? L.string("project.knowledge.none") : L.format("project.knowledge.count", selected.count)
        return (workspace, text, !selected.isEmpty)
    }

    /// 折叠态下的非默认状态摘要条：仅在存在偏离默认项或上下文水位较高时出现。
    @ViewBuilder
    private var composerActiveOverridesRow: some View {
        let fill = contextFillStatus
        let showCollapsedOverrides = !showingComposerOptions
        let showBudgetPill = showCollapsedOverrides && taskBudget.enabled
        let showMemoryPill = showCollapsedOverrides && viewModel.excludesMemoryForNextTurn
        if showBudgetPill || fill != nil || showMemoryPill {
            HStack(spacing: 6) {
                if showMemoryPill {
                    HStack(spacing: 4) {
                        Label(L.string("project.memory.exclude"), systemImage: "brain")
                            .font(.caption2)
                            .lineLimit(1)
                        Button {
                            viewModel.excludesMemoryForNextTurn = false
                        } label: {
                            Image(systemName: "xmark")
                                .meetIcon(.micro, weight: .bold)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L.string("common.close"))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                }
                if showBudgetPill {
                    Button { showingTaskBudget = true } label: {
                        Label(
                            L.format("product.budget.short", taskBudget.maxTokens / 1_000, taskBudget.minutes),
                            systemImage: "gauge.with.dots.needle.50percent"
                        )
                        .font(.caption2)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.09), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                if let fill {
                    let percent = Int((fill.ratio * 100).rounded())
                    let tint: Color = fill.ratio >= 0.90 ? .red : (fill.ratio >= 0.75 ? .orange : .secondary)
                    Button { showingContextBreakdown.toggle() } label: {
                        Label("\(percent)%", systemImage: "gauge.with.dots.needle.67percent")
                            .font(.caption2.monospacedDigit())
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(tint.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(tint)
                    .help(L.string("product.context.summary.help"))
                    .popover(isPresented: $showingContextBreakdown, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(L.string("chat.context.fill.title"), systemImage: "gauge.with.dots.needle.67percent")
                                    .font(.headline)
                                Spacer()
                                Text("\(percent)%")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(tint)
                            }
                            ProgressView(value: fill.ratio)
                                .tint(tint)
                            Text(L.format("chat.context.fill.detail", fill.used, fill.budget))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if fill.draftDelta >= 500 {
                                Text(L.format("chat.context.presend.warning", compactTokenCount(fill.draftDelta)))
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            HStack(spacing: 8) {
                                Button(L.string("chat.panel.references")) {
                                    showingContextBreakdown = false
                                    if let msg = activeSession?.messages.reversed().first(where: { $0.role == .assistant && $0.contextReport != nil }) {
                                        viewModel.openTrace(messageID: msg.id, trace: msg.trace ?? [])
                                        viewModel.openPanel(tab: .references)
                                    }
                                }
                                .buttonStyle(.bordered)
                                Spacer(minLength: 4)
                                Button(L.string("product.context.summary")) {
                                    showingContextBreakdown = false
                                    showSummaryConfirmation = true
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(viewModel.isSummarizing || activeSessionIsRunning)
                            }
                            .controlSize(.small)
                        }
                        .padding(14)
                        .frame(width: 300)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
        }
    }

    /// 工作区切换菜单：置于输入栏主行（思考力度与权限控制之间），随时可感知并切换当前工作区。
    private var workspaceSelectorMenu: some View {
        Menu {
            ForEach(viewModel.workspaces) { workspace in
                Button {
                    setActiveWorkspace(workspace.id)
                } label: {
                    workspaceMenuLabel(workspace)
                }
            }
            Divider()
            if let workspace = activeWorkspace {
                Button {
                    workspaceForProject = workspace
                } label: {
                    Label(L.string("workspace.settings.title"), systemImage: "slider.horizontal.3")
                }
            }
            Button(L.string("workspace.add")) {
                newWorkspaceName = ""
                showNewWorkspaceSheet = true
            }
            Button(L.string("workspace.add_existing")) { addExistingWorkspace() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder.badge.gear")
                Text(activeWorkspaceName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .leading)
            }
        }
        .toolbarMenuSurface()
        .help(activeWorkspaceName + "\n" + L.string("workspace.help"))
        .accessibilityLabel(L.string("chat.composer.workspace"))
        .accessibilityValue(activeWorkspaceName)
    }

    private var composerSettingsRow: some View {
        WrappingControlsLayout {
            if !viewModel.chatModels.isEmpty || activeSession?.providerID != nil {
                providerMenu
                reasoningMenu
            } else if viewModel.isLoaded {
                Button {
                    showingAddProviderSheet = true
                } label: {
                    Label(L.string("chat.model.missing.cta"), systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(ToolbarActionButtonStyle())
                .help(L.string("error.actionable.provider_missing"))
                .accessibilityIdentifier("chat.composer.addProvider")
            }
            workspaceSelectorMenu
            // 统一权限入口：一个按钮展示「运行范围 · 审批方式」，
            // 浮层内分别切换能力上限与审批者，并进入完整权限页面。
            permissionControl
            Toggle(isOn: Binding(get: { viewModel.isComposingGoal }, set: {
                viewModel.setGoalComposerEnabled($0)
                isComposerFocused = true
            })) {
                Label(L.string("goal.composer.mode"), systemImage: "target")
            }
            .toggleStyle(ComposerGoalToggleStyle())
            .disabled(viewModel.isSendingGoalFromComposer || (!viewModel.isComposingGoal && !viewModel.canComposeGoal))
            .help(goalToggleHelpText)
            .accessibilityIdentifier("chat.goal.mode")
            Button {
                editNextArrangement()
            } label: {
                Label(L.string("nav.team"), systemImage: "person.3")
            }
            .buttonStyle(ToolbarActionButtonStyle(isActive: viewModel.composerArrangement != nil))
            .disabled(viewModel.isComposingGoal || viewModel.activeSkillGenerationOffer != nil)
            .help(viewModel.isComposingGoal ? L.string("goal.composer.disabled.arrange") : L.string("chat.arrange.next"))
            .accessibilityLabel(L.string("chat.arrange.next"))
            .accessibilityIdentifier("chat.composer.quick_arrange")
            if let summary = projectKnowledgeSummary {
                Button { workspaceForProject = summary.workspace } label: {
                    Label(summary.label, systemImage: "books.vertical")
                        .lineLimit(1)
                }
                .buttonStyle(ToolbarActionButtonStyle(isActive: summary.hasSelection))
                .help(L.string("workspace.settings.title"))
                .accessibilityIdentifier("chat.project.knowledge")
            }
            Button {
                showingComposerOptions.toggle()
            } label: {
                HStack(spacing: 4) {
                    Label(
                        L.string(showingComposerOptions ? "chat.composer.less" : "chat.composer.advanced"),
                        systemImage: showingComposerOptions ? "chevron.up" : "slider.horizontal.3"
                    )
                    if !showingComposerOptions && hasHiddenOverrides {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 5, height: 5)
                    }
                }
            }
            .buttonStyle(ToolbarActionButtonStyle(isActive: showingComposerOptions))
            .accessibilityIdentifier("chat.composer.advanced")
            .accessibilityValue(showingComposerOptions ? L.string("chat.composer.expanded") : L.string("chat.composer.collapsed"))
        }
        .font(MeetTypography.control)
        .controlSize(.regular)
        .padding(.vertical, 2)
        .accessibilityIdentifier("chat.composer.settings")
    }

    private var composerAdvancedRow: some View {
        WrappingControlsLayout {
            Toggle(L.string("project.memory.exclude"), isOn: Binding(get: { viewModel.excludesMemoryForNextTurn }, set: { viewModel.excludesMemoryForNextTurn = $0 }))
                .toggleStyle(.checkbox).help(L.string("project.memory.help")).accessibilityIdentifier("chat.memory.exclude")
            if let workspace = activeWorkspace {
                Button { workspaceForProject = workspace } label: {
                    Label(L.string("workspace.settings.title"), systemImage: "folder.badge.gear")
                }
                .buttonStyle(ToolbarActionButtonStyle())
                .help(L.string("workspace.settings.title"))
                .accessibilityIdentifier("chat.workspace.settings")
            }
            Button { showingTaskBudget = true } label: {
                Label(taskBudget.enabled ? L.format("product.budget.short", taskBudget.maxTokens / 1_000, taskBudget.minutes) : L.string("product.budget.title"), systemImage: "gauge.with.dots.needle.50percent")
            }
            .buttonStyle(ToolbarActionButtonStyle(isActive: taskBudget.enabled))
            .disabled(activeSessionIsRunning || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil)
            Button { showSummaryConfirmation = true } label: {
                Label(L.string("product.context.summary"), systemImage: "text.badge.minus")
            }
            .buttonStyle(ToolbarActionButtonStyle())
            .disabled(viewModel.isSummarizing || activeSessionIsRunning || activeSession == nil || viewModel.pendingConfirmation != nil || viewModel.pendingQuestion != nil)
        }
        .font(MeetTypography.control)
        .controlSize(.regular)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 输入框有非空白文字；只有附件时不显示立即发送入口。
    private var hasInputText: Bool {
        !viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 输入框有可发内容（文本去空白、引用芯片或附件）
    private var hasRunnableInput: Bool {
        hasInputText || !viewModel.pendingAttachments.isEmpty || !viewModel.pendingReferences.isEmpty
    }

    /// Enter 沿用排队语义，确认/提问等待也属于尚未完成的轮次。
    private var canSend: Bool {
        if viewModel.goalIsCommittingReceipt { return false }
        if viewModel.isSendingGoalFromComposer { return false }
        if viewModel.isComposingGoal { return viewModel.canSubmitComposerGoal }
        return hasRunnableInput && viewModel.canSendAfterCurrent
    }

    private var referenceChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 6) {
                ForEach(viewModel.pendingReferences) { reference in
                    DraftReferenceChip(reference: reference) {
                        viewModel.removeReference(reference.id)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var attachmentChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 8) {
                ForEach(viewModel.pendingAttachments, id: \.self) { url in
                    if ChatMediaKind.detect(url.path) == .image {
                        pendingImageThumbnail(url)
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: AttachmentService.isAudio(url: url) ? "waveform" : "doc")
                                .meetIcon(.micro, weight: .regular)
                                .foregroundColor(.secondary)
                            Text(url.lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                                .frame(maxWidth: 160, alignment: .leading)
                            Button(action: { viewModel.removeAttachment(url) }) {
                                Image(systemName: "xmark.circle.fill")
                                    .meetIcon(.inline)
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L.string("common.delete"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(6)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func pendingImageThumbnail(_ url: URL) -> some View {
        let side: CGFloat = 56
        return ZStack(alignment: .topTrailing) {
            Button {
                previewingAttachment = ChatAttachment(
                    name: url.lastPathComponent,
                    path: url.path,
                    isImage: true
                )
            } label: {
                AttachmentThumbnail(space: viewModel.space, path: url.path, side: side)
                    .frame(width: side, height: side)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .help(url.lastPathComponent)
            .accessibilityLabel(url.lastPathComponent)

            Button {
                viewModel.removeAttachment(url)
            } label: {
                Image(systemName: "xmark")
                    .meetIcon(.micro, weight: .bold)
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
                    .background(Color.black.opacity(0.62), in: Circle())
            }
            .buttonStyle(.plain)
            .padding(3)
            .help(L.string("common.delete"))
            .accessibilityLabel(L.string("common.delete"))
        }
        .frame(width: side, height: side)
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

    /// 使用当前空间的轻量辅助模型（遵循会话数据策略）将口语化提问润色为清晰、结构化的提示词。
    private func polishPromptWithAuxiliaryModel() {
        let original = viewModel.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, !isPolishingPrompt else { return }
        let space = viewModel.space
        let sessionID = viewModel.activeSessionId
        let policy = activeSession?.dataPolicy ?? viewModel.preferredDataPolicy
        isPolishingPrompt = true
        Task {
            defer { isPolishingPrompt = false }
            do {
                guard let provider = try await spaceScope.makeAuxiliaryProvider(
                    source: "prompt-polish",
                    sessionID: sessionID,
                    dataPolicy: policy
                ) else {
                    viewModel.errorMessage = L.string("error.actionable.provider_missing")
                    return
                }
                let generator = AIAssistGenerator(provider: provider)
                let polished = try await generator.text(
                    system: """
                    You rewrite rough user prompts into clear, concise, well-structured prompts for an AI assistant.
                    Preserve the user's exact intent, constraints, and language.
                    Do not answer the prompt and do not add commentary or markdown fences.
                    Output ONLY the improved prompt text.
                    """,
                    user: original,
                    config: LLMConfig(maxTokens: 1024, temperature: 0.3)
                )
                let trimmed = polished.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, spaceScope.selectedSpace == space, !trimmed.isEmpty else { return }
                prePolishPrompt = viewModel.inputText
                viewModel.inputText = trimmed
                viewModel.saveDraftForActive()
                isComposerFocused = true
            } catch is CancellationError {
            } catch {
                if spaceScope.selectedSpace == space {
                    viewModel.errorMessage = L.actionableError(error, fallbackKey: "error.network")
                }
            }
        }
    }
}

// MARK: - Prompt Snippet Manager Sheet

struct ChatPromptSnippetManagerSheet: View {
    let space: AppSpace
    var preferencesService: ProductPreferencesService? = nil
    let onUse: ((String) -> Void)?
    let onChanged: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var items: [ChatPromptSnippet] = []
    @State private var editingID: UUID?
    @State private var trigger = ""
    @State private var title = ""
    @State private var content = ""

    private var canSave: Bool {
        !trigger.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L.string("chat.snippets.title"), systemImage: "text.badge.star")
                    .font(.title3.bold())
                Text(L.string(space.nameKey))
                    .font(.caption)
                    .foregroundStyle(space.tint)
                Spacer()
                Button(L.string("common.close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(L.string("chat.snippets.subtitle"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L.string("chat.snippets.backed_up_note"))
                .font(.caption2)
                .foregroundStyle(.tertiary)

            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    if items.isEmpty {
                        Text(L.string("chat.snippets.empty"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        List {
                            ForEach(items) { item in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 5) {
                                            Text("/" + item.trigger)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(Color.accentColor)
                                            Text(item.title)
                                                .font(.callout.weight(.medium))
                                                .lineLimit(1)
                                        }
                                        Text(item.content)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    if let onUse {
                                        Button(L.string("chat.snippets.use")) { onUse(item.content) }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                    }
                                    Button { beginEdit(item) } label: { Image(systemName: "pencil") }
                                        .buttonStyle(.plain)
                                    Button(role: .destructive) { remove(item.id) } label: {
                                        Image(systemName: "trash").foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                        .listStyle(.inset)
                    }
                }
                .frame(minWidth: 260)

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Text(L.string(editingID == nil ? "chat.snippets.new" : "chat.snippets.edit"))
                        .font(.headline)
                    TextField(L.string("chat.snippets.trigger_placeholder"), text: $trigger)
                        .textFieldStyle(.roundedBorder)
                    TextField(L.string("chat.snippets.title_placeholder"), text: $title)
                        .textFieldStyle(.roundedBorder)
                    TextEditor(text: $content)
                        .font(.system(size: 13))
                        .frame(minHeight: 160)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                    HStack {
                        if editingID != nil {
                            Button(L.string("common.cancel")) { resetForm() }
                        }
                        Spacer()
                        Button(L.string("common.save")) { saveForm() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!canSave)
                    }
                }
                .frame(minWidth: 260)
            }
        }
        .padding(20)
        .resizableSheet(minWidth: 580, idealWidth: 700, minHeight: 440, idealHeight: 520)
        .task { await loadItems() }
    }

    private func loadItems() async {
        if let service = preferencesService,
           let saved = try? await service.load([ChatPromptSnippet].self, key: ChatPromptSnippetStore.preferencesKey) {
            items = saved
            return
        }
        items = ChatPromptSnippetStore.load(space: space)
    }

    private func persist(_ updated: [ChatPromptSnippet]) {
        ChatPromptSnippetStore.save(updated, space: space)
        if let service = preferencesService {
            Task {
                try? await service.save(updated, key: ChatPromptSnippetStore.preferencesKey)
                onChanged()
            }
        } else {
            onChanged()
        }
    }

    private func beginEdit(_ item: ChatPromptSnippet) {
        editingID = item.id
        trigger = item.trigger
        title = item.title
        content = item.content
    }

    private func resetForm() {
        editingID = nil
        trigger = ""
        title = ""
        content = ""
    }

    private func saveForm() {
        let cleanTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: " ", with: "")
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTrigger.isEmpty, !cleanTitle.isEmpty, !cleanContent.isEmpty else { return }
        if let editingID, let idx = items.firstIndex(where: { $0.id == editingID }) {
            items[idx].trigger = cleanTrigger
            items[idx].title = cleanTitle
            items[idx].content = cleanContent
        } else {
            items.append(ChatPromptSnippet(trigger: cleanTrigger, title: cleanTitle, content: cleanContent))
        }
        persist(items)
        resetForm()
    }

    private func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        if editingID == id { resetForm() }
        persist(items)
    }
}

// MARK: - Structured Draft Reference Chip

/// 跨模块引用芯片：在输入区和已发用户气泡中以紧凑胶囊呈现，点击可预览节选，避免大段引用文字淹没用户输入。
struct DraftReferenceChip: View {
    let reference: ChatMessageReference
    var onRemove: (() -> Void)? = nil
    @State private var showingPreview = false

    static func iconName(for kind: String) -> String {
        switch kind {
        case "knowledge": return "books.vertical"
        case "note": return "note.text"
        case "mail": return "envelope"
        case "memory": return "brain.head.profile"
        case "file", "artifact": return "doc"
        case "database": return "cylinder.split.1x2"
        case "skill": return "wand.and.stars"
        case "scheduled": return "calendar.badge.clock"
        case "team": return "person.3"
        case "discussion": return "bubble.left.and.bubble.right"
        case "web": return "globe"
        case "app": return "square.grid.3x3"
        case "trace": return "list.bullet.rectangle"
        default: return "quote.bubble"
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Button {
                showingPreview.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: Self.iconName(for: reference.kind))
                        .meetIcon(.micro, weight: .regular)
                        .foregroundStyle(Color.accentColor)
                    Text(reference.title)
                        .font(.caption)
                        .lineLimit(1)
                        .frame(maxWidth: 160, alignment: .leading)
                }
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingPreview, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: Self.iconName(for: reference.kind))
                            .foregroundStyle(Color.accentColor)
                        Text(reference.title)
                            .font(.headline)
                            .lineLimit(2)
                        Spacer()
                    }
                    if reference.truncated {
                        Text(L.string("search.space.excerpt"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    ScrollView {
                        Text(reference.content)
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }
                .padding(12)
                .frame(width: 340)
            }
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .meetIcon(.inline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L.string("common.delete"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.accentColor.opacity(0.24), lineWidth: 0.75)
        )
    }
}
