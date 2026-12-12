import SwiftUI
import AgRoomCore

extension TurnModelSnapshot {
    @MainActor var chatModelHelp: String {
        chatModelHelp(heading: L.format(isResolved ? "chat.model.requested" : "chat.model.selected", modelID),
                      gatewayHelp: isResolved ? L.string("chat.model.gateway_help") : "")
    }

    func chatModelHelp(heading: String, gatewayHelp: String) -> String {
        let provider = [providerName, providerAlias].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return [heading, provider, gatewayHelp].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

// MARK: - Thought Section

/// 思维链区块：工具循环各轮中间叙述的可收起展示。
/// 展开/收起三态：nil = 默认折叠（不跟随流式状态），用户手动切换后固定
struct ThoughtSection: View {
    let text: String
    let isStreaming: Bool
    /// nil = 默认折叠；true/false = 用户手动固定
    @State private var expanded: Bool?

    private var isExpanded: Bool {
        expanded ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: { expanded = !isExpanded }) {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .meetIcon(.micro, weight: .semibold)
                    Label(L.string("chat.thoughts"), systemImage: "brain.head.profile")
                        .font(MeetTypography.secondary)
                    if isStreaming {
                        // 正在思考：闪烁指示
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                .foregroundColor(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L.string("chat.thoughts.hint"))

            if isExpanded {
                // 展开区高度封顶（固定上限 300pt）：超长思考过程在区块内滚动查看，
                // 不再无限撑长对话区
                ScrollView(.vertical) {
                    Text(text)
                        .readingBodyFont()
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 300)
                .background(Color.secondary.opacity(0.07))
                .cornerRadius(8)
                .overlay(
                    // 浅描边区分思考区块与正式回答
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
                )
            }
        }
    }
}

// MARK: - Context Compression Section

/// 轻量级上下文压缩展示条：与 ThoughtSection 保持一致的 Apple 折叠风格。
/// 默认收起为一行克制摘要，展开后展示前后 token 估算、精简条数与参考内容入口。
struct ContextCompressionSection: View {
    let report: RequestContextReport
    var onOpenReferences: (() -> Void)? = nil
    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var summary: ContextCompressionSummary? { report.contextCompression }
    private var trimmedTools: Int { max(summary?.trimmedToolResults ?? 0, report.compressedToolResults ?? 0) }
    private var nativeCount: Int { max(summary?.nativeCompactions ?? 0, report.nativeCompactions ?? 0) }
    private var hasTokenDelta: Bool {
        guard let summary else { return false }
        return summary.tokensBefore > 0 && summary.tokensAfter > 0 && summary.tokensBefore > summary.tokensAfter
    }

    static func shouldShow(for report: RequestContextReport?) -> Bool {
        guard let report else { return false }
        if report.contextCompression?.hasActivity == true { return true }
        if (report.compressedToolResults ?? 0) > 0 { return true }
        if (report.nativeCompactions ?? 0) > 0 { return true }
        if !report.omittedHistory.isEmpty { return true }
        return false
    }

    private var hasOmittedHistory: Bool {
        !report.omittedHistory.isEmpty
    }

    private var headlineText: String {
        var parts: [String] = []
        if hasOmittedHistory {
            parts.append(L.format("chat.context.omitted_badge", report.omittedHistory.count))
        }
        if hasTokenDelta, let summary {
            parts.append("\(compactTokenCount(summary.tokensBefore)) → \(compactTokenCount(summary.tokensAfter))")
        }
        if nativeCount > 0 {
            parts.append(L.string("model.parameters.native_compaction") + (nativeCount > 1 ? " ×\(nativeCount)" : ""))
        }
        if trimmedTools > 0 {
            parts.append(L.format("product.context.tool.truncated", trimmedTools))
        }
        if parts.isEmpty {
            return L.string("model.parameters.native_compaction")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAccessibleAnimation(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .meetIcon(.micro, weight: .semibold)
                    if hasOmittedHistory {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 6, height: 6)
                    } else {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .meetIcon(.micro, weight: .medium)
                    }
                    Text(headlineText)
                        .font(MeetTypography.secondary)
                        .lineLimit(1)
                }
                .foregroundStyle(hasOmittedHistory ? Color.orange : Color.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    if hasTokenDelta, let summary {
                        HStack(spacing: 6) {
                            Image(systemName: "gauge.with.dots.needle.33percent")
                                .meetIcon(.micro, weight: .regular)
                                .foregroundStyle(.secondary)
                            Text("≈ \(compactTokenCount(summary.tokensBefore)) → \(compactTokenCount(summary.tokensAfter)) tokens (−\(compactTokenCount(summary.savedTokens)))")
                                .monospacedDigit()
                        }
                    }
                    if trimmedTools > 0 {
                        Label(L.format("product.context.tool.truncated", trimmedTools), systemImage: "scissors")
                            .foregroundStyle(.orange)
                    }
                    if nativeCount > 0 {
                        Label(
                            L.string("model.parameters.native_compaction") + (nativeCount > 1 ? " ×\(nativeCount)" : ""),
                            systemImage: "sparkles"
                        )
                    }
                    if !report.omittedHistory.isEmpty || !report.truncatedHistory.isEmpty {
                        Label(
                            L.format("product.context.counts", report.includedHistory.count, report.omittedHistory.count, report.truncatedHistory.count),
                            systemImage: "text.badge.minus"
                        )
                        .foregroundStyle(.secondary)
                    }
                    if summary?.keptCheckpoint == true {
                        Label(L.string("model.parameters.native_compaction.help"), systemImage: "checkmark.shield")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let onOpenReferences {
                        Button {
                            onOpenReferences()
                        } label: {
                            Label(L.string("product.context.title"), systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(.link)
                        .padding(.top, 2)
                    }
                }
                .font(MeetTypography.secondary)
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.16), lineWidth: 0.5)
                )
            }
        }
    }
}

// MARK: - Live Execution Strip

/// 运行/流式期间的内联执行进度条：与 ThoughtSection、ContextCompressionSection 共用轻量折叠语言，
/// 让用户在多步工具调用或多智体协作时无需打开右侧面板即可感知当前进度与历史步骤。
struct LiveExecutionStrip: View {
    let trace: [DispatcherTraceEntry]
    var space: AppSpace? = nil
    var liveTeamTaskID: UUID? = nil
    var liveTeamTaskLoader: (@MainActor (UUID) async -> TeamTaskRecord?)? = nil
    var liveBudgetStatus: (spent: Int, max: Int)? = nil
    var liveBudgetProvider: (@MainActor () -> ExecutionBudgetCheckpoint?)? = nil
    var liveBackgroundStatusProvider: (@MainActor () -> ChatViewModel.BackgroundRunCapability?)? = nil
    var startedAt: Date? = nil
    var isThinking: Bool = false
    var localizedToolName: (String) -> String = { $0.replacingOccurrences(of: "_", with: " ") }
    var onOpenTrace: (() -> Void)? = nil
    var onOpenCollaboration: (() -> Void)? = nil
    @State private var isExpanded = false
    @State private var teamEntries: [TeamProgressEntry] = []
    @State private var teamSnapshot: TeamTaskRecord?
    @State private var teamSnapshotRevision = 0
    @State private var liveCheckpoint: ExecutionBudgetCheckpoint?
    @State private var elapsedSeconds: Int = 0
    @State private var fallbackStartDate = Date()

    private struct TeamSnapshotLoadKey: Equatable {
        let id: UUID?
        let revision: Int
    }

    private var teamStageProgress: (completed: Int, total: Int, isVerifying: Bool, estimatedTokens: Int)? {
        guard let snapshot = teamSnapshot, snapshot.id == liveTeamTaskID else { return nil }
        let total = snapshot.plan.subtasks.count
        guard total > 0 else { return nil }
        let completed = (snapshot.report?.subtasks ?? []).filter { $0.outcome == .succeeded }.count
        let est = snapshot.report?.estimatedTokens ?? snapshot.plan.estimatedTokens ?? 0
        return (completed: completed, total: total, isVerifying: snapshot.status == .verifying, estimatedTokens: est)
    }

    private var latestEntry: DispatcherTraceEntry? { trace.last }
    private var completedCount: Int { trace.filter(\.succeeded).count }
    private var totalDuration: TimeInterval { trace.reduce(0) { $0 + max(0, $1.duration) } }

    private var elapsedText: String {
        let minutes = elapsedSeconds / 60
        let seconds = elapsedSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    private var effectiveBudget: (spent: Int, max: Int)? {
        if let checkpoint = liveCheckpoint, let maxTokens = checkpoint.maxTokens, maxTokens > 0 {
            return (spent: checkpoint.spentTokens, max: maxTokens)
        }
        return liveBudgetStatus
    }

    private var liveToolCallsText: String? {
        guard let checkpoint = liveCheckpoint, checkpoint.maxToolCalls > 0, checkpoint.toolCalls > 0 else { return nil }
        return L.format("chat.budget.live_tools", checkpoint.toolCalls, checkpoint.maxToolCalls)
    }

    private var liveRemainingTimeText: String? {
        guard let deadline = liveCheckpoint?.deadline else { return nil }
        let remaining = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
        let minutes = remaining / 60
        let seconds = remaining % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard !trace.isEmpty else { return }
                withAccessibleAnimation(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    if !trace.isEmpty {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .meetIcon(.micro, weight: .semibold)
                    }
                    ProgressView()
                        .controlSize(.mini)
                    if let stage = teamStageProgress, stage.isVerifying {
                        Text(L.string("team.verifying.live"))
                            .font(MeetTypography.secondary.weight(.semibold))
                            .foregroundStyle(.purple)
                            .lineLimit(1)
                    } else if let activeTeam = teamEntries.last {
                        Text("\(activeTeam.agentName) · \(L.teamMessage(activeTeam.subtaskTitle))")
                            .font(MeetTypography.secondary.weight(.medium))
                            .lineLimit(1)
                    } else if liveTeamTaskID != nil {
                        Text(L.string("team.progress.running_summary"))
                            .font(MeetTypography.secondary.weight(.medium))
                            .lineLimit(1)
                    } else if let latest = latestEntry {
                        Text(localizedToolName(latest.toolName))
                            .font(MeetTypography.secondary.weight(.medium))
                            .lineLimit(1)
                    } else if isThinking {
                        Text(L.string("chat.live.thinking"))
                            .font(MeetTypography.secondary.weight(.medium))
                            .lineLimit(1)
                    } else {
                        Text(L.format("chat.dispatching", L.dispatcherName()))
                            .font(MeetTypography.secondary.weight(.medium))
                            .lineLimit(1)
                    }
                    if let stage = teamStageProgress {
                        Text("· \(L.format("team.progress.stage_count", stage.completed, stage.total))")
                            .font(MeetTypography.secondary.monospacedDigit())
                            .foregroundStyle(stage.isVerifying ? Color.purple : Color.accentColor)
                    }
                    Text("· \(elapsedText)")
                        .font(MeetTypography.secondary.monospacedDigit())
                        .foregroundStyle(NavigationAppearance.supportingText)
                    if !trace.isEmpty {
                        Text(String(format: "· %d/%d", completedCount, trace.count))
                            .font(MeetTypography.secondary.monospacedDigit())
                            .foregroundStyle(NavigationAppearance.supportingText)
                    }
                    if let budget = effectiveBudget, budget.max > 0 {
                        let ratio = Double(budget.spent) / Double(budget.max)
                        Text("· " + L.format("chat.budget.live_tokens", compactTokenCount(budget.spent), compactTokenCount(budget.max)))
                            .font(MeetTypography.secondary.monospacedDigit())
                            .foregroundStyle(ratio >= 0.80 ? Color.orange : NavigationAppearance.supportingText)
                    }
                    if let toolsText = liveToolCallsText {
                        Text("· " + toolsText)
                            .font(MeetTypography.secondary.monospacedDigit())
                            .foregroundStyle(NavigationAppearance.supportingText)
                    }
                    if let remaining = liveRemainingTimeText {
                        Label(remaining, systemImage: "timer")
                            .font(MeetTypography.secondary.monospacedDigit())
                            .foregroundStyle(NavigationAppearance.supportingText)
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !teamEntries.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(teamEntries) { entry in
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(Color.accentColor)
                                    .frame(width: 5, height: 5)
                                Text(entry.agentName)
                                    .font(.caption2.weight(.medium))
                                Text(entry.toolName == "starting" ? L.string("team.progress.starting") : localizedToolName(entry.toolName))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.08), in: Capsule())
                        }
                        if let onOpenCollaboration {
                            Button(L.string("nav.team"), action: onOpenCollaboration)
                                .buttonStyle(.link)
                                .font(.caption2)
                        }
                    }
                }
            }

            if let capability = liveBackgroundStatusProvider?(), (elapsedSeconds >= 15 || isExpanded) {
                HStack(spacing: 4) {
                    switch capability {
                    case .handoffSupported:
                        Image(systemName: "arrow.trianglehead.2.clockwise")
                            .meetIcon(.micro, weight: .regular)
                        Text(L.string("daemon.live.handoff_ready"))
                            .font(.caption2)
                    case .foregroundOnly(let reasonKey):
                        Image(systemName: "macwindow")
                            .meetIcon(.micro, weight: .regular)
                        Text(L.format("daemon.live.foreground_only", L.string(reasonKey)))
                            .font(.caption2)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(trace.suffix(8).enumerated()), id: \.offset) { _, entry in
                        HStack(spacing: 6) {
                            Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .meetIcon(.micro, weight: .regular)
                                .foregroundStyle(entry.succeeded ? Color.green : Color.orange)
                            Text(localizedToolName(entry.toolName))
                                .font(MeetTypography.secondary)
                                .lineLimit(1)
                            Text(String(format: "%.1fs", max(0, entry.duration)))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 4)
                            if !entry.resultPreview.isEmpty {
                                Text(entry.localizedResultPreview)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: 180, alignment: .trailing)
                            }
                        }
                    }
                    if let onOpenTrace {
                        Button {
                            onOpenTrace()
                        } label: {
                            Label(L.string("chat.trace.open"), systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(.link)
                        .font(MeetTypography.secondary)
                        .padding(.top, 2)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.16), lineWidth: 0.5)
                )
            }
        }
        .task(id: liveTeamTaskID) {
            guard let space, let taskID = liveTeamTaskID else {
                teamEntries = []
                teamSnapshot = nil
                return
            }
            let run = TeamProgressCenter.Run(space: space, taskID: taskID)
            await TeamProgressCenter.shared.observe(run) { @MainActor snapshot in
                guard !Task.isCancelled else { return }
                teamEntries = snapshot
            }
        }
        .task(id: TeamSnapshotLoadKey(id: liveTeamTaskID, revision: teamSnapshotRevision)) {
            guard let taskID = liveTeamTaskID, let loader = liveTeamTaskLoader else {
                teamSnapshot = nil
                return
            }
            let loaded = await loader(taskID)
            guard !Task.isCancelled, liveTeamTaskID == taskID else { return }
            teamSnapshot = loaded
        }
        .onReceive(NotificationCenter.default.publisher(for: TeamTaskStore.didChange)) { notification in
            guard let id = notification.object as? UUID, id == liveTeamTaskID else { return }
            teamSnapshotRevision &+= 1
        }
        .task {
            let origin = startedAt ?? fallbackStartDate
            while !Task.isCancelled {
                elapsedSeconds = max(0, Int(Date().timeIntervalSince(origin)))
                if let liveBudgetProvider {
                    liveCheckpoint = liveBudgetProvider()
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

// MARK: - Message Bubble

struct MessageBubble: View {
    let message: ChatMessage
    let space: AppSpace
    var streamingBuffer: StreamingMessageBuffer? = nil
    private var visibleText: String { streamingBuffer?.content ?? message.content }
    private var visibleThoughts: String? { streamingBuffer?.thoughts ?? message.thoughts }
    var isRunning: Bool = false
    /// 流式输出使用同一 Markdown 解析链路，后台解析完整累计快照
    var isStreaming: Bool = false
    /// 本轮测速：流式中为实时速率，本轮结束后为本轮加权平均（无有效流式区间时为空）
    var generationRate: (rate: TokenGenerationRate, isAverage: Bool)? = nil
    var markdownContext = MarkdownSourceContext()
    /// 会话内搜索命中：气泡黄色描边高亮
    var isSearchHit: Bool = false
    /// 引擎运行中（禁用重试/编辑等操作）
    var isBusy: Bool = false
    /// 问句显示覆盖：显示激活版本对应的问句原文（编辑重发场景各版本问句不同）
    var questionOverride: String? = nil
    /// 技能 alias 查找闭包（ChatView 注入 viewModel 查询）：参与方徽章 alias 优先显示
    var skillAliasProvider: ((String) -> String?)? = nil
    /// 智体显示名查找闭包（ChatView 注入 viewModel 查询）：参与方徽章显示昵称
    var agentDisplayNameProvider: ((String) -> String?)? = nil
    /// 打开轨迹面板：携带消息 ID 与该版本工具轨迹（纯文本轮次轨迹为空，仅展示参考内容）
    var onOpenTrace: ((UUID, [DispatcherTraceEntry]) -> Void)? = nil
    var onRetryAnswer: ((UUID) -> Void)? = nil
    var onResendEdited: ((UUID, String) -> Void)? = nil
    /// 切换回答版本（‹ 1/2 ›）
    var onSwitchVariation: ((UUID, Int) -> Void)? = nil
    /// 一键将助手回答沉淀为当前空间笔记
    var onSaveAsNote: ((String) -> Void)? = nil
    /// 一键将助手回答预览后存入当前空间知识库
    var onSaveAsKnowledge: ((String) -> Void)? = nil
    /// 一键将当前轮次转为定时任务草稿
    var onCreateSchedule: ((UUID) -> Void)? = nil
    /// 从当前消息节点分叉新对话
    var onForkFromHere: ((UUID) -> Void)? = nil
    /// 基于当前回答一键封装为原生小应用
    var onCreateApp: ((String) -> Void)? = nil
    /// 当前运行中的团队任务 ID（用于在气泡内展示实时多智体进展）
    var liveTeamTaskID: UUID? = nil
    var liveTeamTaskLoader: (@MainActor (UUID) async -> TeamTaskRecord?)? = nil
    /// 当前轮次开启任务预算时的实时 Token 水位
    var liveBudgetStatus: (spent: Int, max: Int)? = nil
    /// 运行期无锁预算快照读取器（提供实时 Token / 工具调用数 / 剩余时间）
    var liveBudgetProvider: (@MainActor () -> ExecutionBudgetCheckpoint?)? = nil
    /// 运行期退出续跑能力读取器（用于长任务超过 15s 时透明展示后台移交边界）
    var liveBackgroundStatusProvider: (@MainActor () -> ChatViewModel.BackgroundRunCapability?)? = nil
    /// 基于已配置模型单价估算的本轮参考费用（悬停详情与行内紧凑展示）
    var estimatedCostText: String? = nil
    var compactCostText: String? = nil
    /// 打开右侧协作面板
    var onOpenCollaboration: (() -> Void)? = nil
    /// 错误气泡情境化恢复动作
    var onOpenBudget: (() -> Void)? = nil
    var onOpenProviderSettings: (() -> Void)? = nil
    var onSummarizeAndNewChat: (() -> Void)? = nil
    var onReauthorizeWorkspace: (() -> Void)? = nil
    var onSwitchModelAndRetry: (() -> Void)? = nil
    @AppStorage(ReadingTypography.preferenceKey) private var readingPointSize = ReadingTypography.defaultSize

    private var typography: ReadingTypography { ReadingTypography(pointSize: readingPointSize) }

    /// 问句气泡实际显示文本（覆盖优先，与复制行为一致）
    private var displayedQuestion: String {
        questionOverride ?? visibleText
    }

    /// 图片浏览器当前展示的附件
    @State private var viewingAttachment: ChatAttachment?
    /// 普通文件附件 QuickLook 预览目标
    @State private var previewingFileURL: URL?
    /// 参与方（智体/技能）超过 3 个时的「+N」浮窗
    @State private var showingAllParties = false
    /// 复制成功后的短暂视觉反馈
    @State private var copiedFeedback = false
    /// 问句编辑模式（编辑后重试）
    @State private var isEditing = false
    @State private var editText = ""

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 60) }

            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: MeetSpacing.xs) {
                contentBubble
                if message.role == .assistant, let completion = message.completion,
                   [.codeUnverified, .codeRevisionChanged, .codeVerificationFailed, .codeChecksPassed].contains(completion.code) {
                    Label(ChatViewModel.localizedCompletionReason(completion),
                        systemImage: completion.code == .codeChecksPassed ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(completion.code == .codeChecksPassed ? Color.green : Color.orange)
                }
                if !isEditing {
                    involvedPartiesRow
                    actionBar
                }
            }

            if message.role != .user { Spacer(minLength: 60) }
        }
        .sheet(item: $viewingAttachment) { attachment in
            ImageViewerSheet(attachment: attachment)
        }
        .sheet(isPresented: Binding(get: { previewingFileURL != nil }, set: { if !$0 { previewingFileURL = nil } })) {
            if let url = previewingFileURL {
                FilePreviewSheet(url: url, onClose: { previewingFileURL = nil })
            }
        }
        // 悬停显示消息时间戳（格式化结果按消息缓存，body 重算不再重复格式化）
        .help(Self.cachedTimestamp(message.id, message.timestamp))
    }

    /// 时间戳格式化缓存（主线程访问）：key = 消息 id
    @MainActor private static var timestampCache: [UUID: (Date, String)] = [:]

    @MainActor private static var timestampOrder: [UUID] = []

    @MainActor private static func cachedTimestamp(_ id: UUID, _ date: Date) -> String {
        if let cached = timestampCache[id], cached.0 == date {
            return cached.1
        }
        let text = AppDate.string(from: date)
        if timestampCache[id] == nil {
            if timestampOrder.count >= 512 {
                for old in timestampOrder.prefix(256) { timestampCache.removeValue(forKey: old) }
                timestampOrder.removeFirst(256)
            }
            timestampOrder.append(id)
        }
        timestampCache[id] = (date, text)
        return text
    }

    // MARK: - Content

    /// 是否渲染气泡主体：无输出内容时不画空白气泡（如中止后只有思考、没有回答的轮次）。
    /// 思维链区块独立于气泡主体，照常显示
    private var shouldShowBubble: Bool {
        // 调度中占位（旋转指示器）由 LiveExecutionStrip 承载；有文本/附件/引用时绘制气泡主体
        if isRunning && visibleText.isEmpty { return false }
        if message.role == .user {
            return !displayedQuestion.isEmpty || !(message.attachments ?? []).isEmpty || !(message.references ?? []).isEmpty
        }
        return !visibleText.isEmpty || !(message.attachments ?? []).isEmpty
    }

    @ViewBuilder
    private var contentBubble: some View {
        if isEditing {
            editEditor
        } else {
            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: MeetSpacing.sm) {
                // 模型返回的推理文本与工具轮叙述可展开；没有文本时不显示空区块。
                if let thoughts = visibleThoughts, !thoughts.isEmpty {
                    ThoughtSection(text: thoughts, isStreaming: isStreaming)
                }
                if message.role == .assistant, (isRunning || isStreaming) {
                    let trace = message.trace ?? []
                    LiveExecutionStrip(
                        trace: trace,
                        space: space,
                        liveTeamTaskID: liveTeamTaskID,
                        liveTeamTaskLoader: liveTeamTaskLoader,
                        liveBudgetStatus: liveBudgetStatus,
                        liveBudgetProvider: liveBudgetProvider,
                        liveBackgroundStatusProvider: liveBackgroundStatusProvider,
                        startedAt: message.timestamp,
                        isThinking: !(visibleThoughts ?? "").isEmpty && visibleText.isEmpty,
                        localizedToolName: { ChatView.localizedToolName($0, agentDisplayName: agentDisplayNameProvider) },
                        onOpenTrace: { onOpenTrace?(message.id, trace) },
                        onOpenCollaboration: onOpenCollaboration
                    )
                }
                if message.role == .assistant, let report = message.contextReport,
                   ContextCompressionSection.shouldShow(for: report) {
                    ContextCompressionSection(report: report) {
                        onOpenTrace?(message.id, message.trace ?? [])
                    }
                }
                if message.role != .user { desktopFailureNotice }
                if shouldShowBubble {
                    if message.role == .user {
                        userContent
                    } else {
                        bubbleSurface {
                            if visibleText.isEmpty && isRunning {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(L.format("chat.dispatching", L.dispatcherName()))
                                        .font(MeetTypography.secondary)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.vertical, 2)
                            } else if message.role == .assistant {
                                // 同一个视图身份贯穿流式与终态，保留文档上下文和测量缓存。
                                MarkdownView(text: visibleText, streaming: isStreaming, documentID: message.id.uuidString, sourceContext: markdownContext)
                                if let attachments = message.attachments, !attachments.isEmpty {
                                    attachmentRow(attachments)
                                }
                            } else {
                                if !displayedQuestion.isEmpty {
                                    Text(displayedQuestion)
                                        .font(.system(size: typography.bodySize))
                                }
                                if let attachments = message.attachments, !attachments.isEmpty {
                                    attachmentRow(attachments)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var desktopFailureNotice: some View {
        if let entry = message.trace?.last(where: { $0.toolName.hasPrefix("computer_") }),
           let summary = entry.desktopFailureSummary {
            VStack(alignment: .leading, spacing: 4) {
                Label(ChatView.localizedToolName(entry.toolName, agentDisplayName: agentDisplayNameProvider),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                Text(summary).font(.callout).textSelection(.enabled)
            }
            .foregroundStyle(.orange)
            .padding(10)
            .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// 用户消息按引用芯片、图片、文字、普通文件排列；图片与引用独立于文字气泡，整组靠右对齐。
    private var userContent: some View {
        let attachments = message.attachments ?? []
        let references = message.references ?? []
        let images = attachments.filter(\.isImage)
        let files = attachments.filter { !$0.isImage }
        let imageRowMaxWidth: CGFloat = images.count == 1
            ? 160
            : CGFloat(images.count) * 108 + CGFloat(images.count - 1) * MeetSpacing.sm
        return VStack(alignment: .trailing, spacing: MeetSpacing.sm) {
            if !references.isEmpty {
                WrappingControlsLayout(alignment: .trailing, spacing: 6, rowSpacing: 6) {
                    ForEach(references) { reference in
                        DraftReferenceChip(reference: reference)
                    }
                }
            }
            if !images.isEmpty {
                imageAttachmentRow(images)
                    // 宫格宽度不超过实际图片所需宽度，避免少量图片占满一行后偏左。
                    .frame(maxWidth: imageRowMaxWidth, alignment: .trailing)
                    .overlay(searchHighlight)
            }
            if !displayedQuestion.isEmpty {
                bubbleSurface {
                    Text(displayedQuestion)
                        .font(.system(size: typography.bodySize))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !files.isEmpty {
                bubbleSurface {
                    fileAttachmentRow(files)
                }
            }
        }
    }

    private func bubbleSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            // 用户问句和附件名开启选取；助手正文沿用原生富文本的选取能力。
            .textSelection(.enabled)
            .padding(10)
            .background(background)
            .cornerRadius(MeetRadius.message)
            .overlay(searchHighlight)
            .foregroundColor(message.role == .error ? .red : .primary)
    }

    private var searchHighlight: some View {
        RoundedRectangle(cornerRadius: MeetRadius.message)
            .stroke(Color.yellow.opacity(isSearchHit ? 0.9 : 0), lineWidth: 2)
    }

    // MARK: - Involved Parties（智体/技能调用徽章）

    /// 参与方类型：按主体去重（同一智体调用多个内层工具不再重复渲染徽章）
    @MainActor enum InvolvedParty: Hashable {
        /// 智体基础工具名（去掉 ` > tool` / ` → tool` 内层工具后缀）
        case agent(toolName: String)
        case skill(name: String)
    }

    /// 参与方汇总：记录主体、成功调用次数以及智体内层工具名列表（用于悬停提示与浮窗）
    @MainActor struct InvolvedPartySummary: Hashable {
        let party: InvolvedParty
        var callCount: Int
        var innerTools: [String]
    }

    /// 从轨迹按主体去重汇总本轮调用的智体与技能（按首次出现顺序；失败调用不计）。
    @MainActor static func summarizeInvolvedParties(from trace: [DispatcherTraceEntry]) -> [InvolvedPartySummary] {
        var result: [InvolvedPartySummary] = []
        var indexByParty: [InvolvedParty: Int] = [:]
        for entry in trace where entry.succeeded {
            if entry.toolName.hasPrefix("agent_") {
                let baseName = ChatView.agentToolBaseName(entry.toolName) ?? entry.toolName
                let innerTool = extractAgentInnerTool(from: entry.toolName, baseName: baseName)
                let party = InvolvedParty.agent(toolName: baseName)
                if let idx = indexByParty[party] {
                    result[idx].callCount += 1
                    if let innerTool, !result[idx].innerTools.contains(innerTool) {
                        result[idx].innerTools.append(innerTool)
                    }
                } else {
                    indexByParty[party] = result.count
                    result.append(InvolvedPartySummary(
                        party: party,
                        callCount: 1,
                        innerTools: innerTool.map { [$0] } ?? []
                    ))
                }
            } else if entry.toolName == "skill_load" {
                // 从完整参数（旧数据回退预览）解析 {"name": "..."}
                let args = entry.argumentsFull ?? entry.argumentsPreview
                guard let data = args.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let name = json["name"] as? String, !name.isEmpty else { continue }
                let party = InvolvedParty.skill(name: name)
                if let idx = indexByParty[party] {
                    result[idx].callCount += 1
                } else {
                    indexByParty[party] = result.count
                    result.append(InvolvedPartySummary(party: party, callCount: 1, innerTools: []))
                }
            }
        }
        return result
    }

    private static func extractAgentInnerTool(from fullName: String, baseName: String) -> String? {
        guard fullName.count > baseName.count else { return nil }
        let suffix = fullName.dropFirst(baseName.count)
        for separator in [" > ", " → "] {
            if suffix.hasPrefix(separator) {
                let inner = String(suffix.dropFirst(separator.count)).trimmingCharacters(in: .whitespaces)
                return inner.isEmpty ? nil : inner
            }
        }
        return nil
    }

    /// 参与方显示名：技能 alias 优先（无 alias 回退技术名）；智体昵称优先（无昵称回退名称）
    private func partyDisplayText(_ party: InvolvedParty) -> String {
        switch party {
        case .agent(let toolName):
            return L.format(
                "chat.trace.agent_format",
                ChatView.agentDisplayText(toolName, displayName: agentDisplayNameProvider)
            )
        case .skill(let name):
            if let alias = skillAliasProvider?(name), !alias.isEmpty {
                return L.format("chat.party.skill_format", alias)
            }
            return L.format("chat.party.skill_format", name.replacingOccurrences(of: "_", with: " "))
        }
    }

    /// 参与方悬停详情：含主体名称及该智体在本轮调用的本地化子工具清单
    private func partyHelpText(_ summary: InvolvedPartySummary) -> String {
        let title = partyDisplayText(summary.party)
        guard !summary.innerTools.isEmpty else { return title }
        let tools = summary.innerTools.map {
            ChatView.localizedToolName($0, agentDisplayName: agentDisplayNameProvider)
        }.joined(separator: " · ")
        return "\(title)\n\(tools)"
    }

    /// 结果按消息 id 记忆化（trace 终态写入后不可变，条数一致即命中）：
    /// 避免每次 body 都重扫 trace + JSON 解析 skill_load 参数
    private var involvedParties: [InvolvedPartySummary] {
        guard message.role == .assistant, let trace = message.trace else { return [] }
        if let cached = Self.partiesCache[message.id], cached.count == trace.count {
            return cached.parties
        }
        let result = Self.summarizeInvolvedParties(from: trace)
        if Self.partiesCache.count > 256 { Self.partiesCache.removeAll() }
        Self.partiesCache[message.id] = (trace.count, result)
        return result
    }

    /// 参与方缓存（主线程访问，无需加锁）：key = 消息 id，value = (trace 条数, 结果)
    @MainActor private static var partiesCache: [UUID: (count: Int, parties: [InvolvedPartySummary])] = [:]

    /// 参与方徽章行：按主体去重，最多 3 个，超出显示「+N」按钮，点击浮窗列出全部
    @ViewBuilder
    private var involvedPartiesRow: some View {
        let parties = involvedParties
        if !parties.isEmpty {
            WrappingControlsLayout(alignment: .leading, spacing: 6, rowSpacing: 4) {
                Image(systemName: "person.2.crop.square.stack")
                    .meetIcon(.inline)
                    .foregroundStyle(NavigationAppearance.supportingText)
                ForEach(parties.prefix(3), id: \.self) { summary in
                    partyChip(summary)
                }
                if parties.count > 3 {
                    Button(action: { showingAllParties = true }) {
                        Text(L.format("chat.party.more", parties.count - 3))
                            .font(MeetTypography.caption)
                            .foregroundStyle(NavigationAppearance.supportingText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.05), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showingAllParties, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L.string("chat.party.all"))
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                            ForEach(parties, id: \.self) { summary in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Image(systemName: partyChipIcon(summary.party))
                                            .meetIcon(.inline)
                                            .foregroundColor(.accentColor)
                                        Text(partyDisplayText(summary.party))
                                            .font(MeetTypography.secondary)
                                        if summary.callCount > 1 {
                                            Text("×\(summary.callCount)")
                                                .font(MeetTypography.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if !summary.innerTools.isEmpty {
                                        Text(summary.innerTools.map {
                                            ChatView.localizedToolName($0, agentDisplayName: agentDisplayNameProvider)
                                        }.joined(separator: " · "))
                                            .font(MeetTypography.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.leading, 20)
                                    }
                                }
                            }
                        }
                        .padding(12)
                        .frame(minWidth: 180, maxWidth: 320, alignment: .leading)
                    }
                }
            }
        }
    }

    private func partyChipIcon(_ party: InvolvedParty) -> String {
        switch party {
        case .agent: return "person.crop.circle"
        case .skill: return "wand.and.stars"
        }
    }

    @ViewBuilder
    private func partyChip(_ summary: InvolvedPartySummary) -> some View {
        let label = HStack(spacing: 4) {
            Image(systemName: partyChipIcon(summary.party))
                .meetIcon(.inline)
            Text(partyDisplayText(summary.party))
                .font(MeetTypography.caption)
                .lineLimit(1)
            if summary.callCount > 1 {
                Text("×\(summary.callCount)")
                    .font(MeetTypography.caption.monospacedDigit())
                    .foregroundStyle(.secondary.opacity(0.75))
            }
        }
        .foregroundStyle(NavigationAppearance.supportingText)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.055), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )

        if let onOpenTrace, let trace = message.trace, !trace.isEmpty {
            Button(action: { onOpenTrace(message.id, trace) }) { label }
                .buttonStyle(.plain)
                .help(partyHelpText(summary))
        } else {
            label
                .help(partyHelpText(summary))
        }
    }

    // MARK: - Action Bar

    private var hasAssistantTelemetry: Bool {
        generationRate != nil
            || (message.inputTokens != nil && message.outputTokens != nil)
            || message.tokenCount != nil
            || message.modelSnapshot != nil
    }

    /// 操作与运行元信息分簇排列：左侧中性操作按钮统一高度与悬停态，右侧以小号等宽字展示只读统计与模型。
    /// 无输出但带思考/轨迹的轮次（中止场景）同样显示：用量、轨迹、重试均可用
    @ViewBuilder
    private var actionBar: some View {
        if !visibleText.isEmpty
            || !(message.attachments ?? []).isEmpty
            || (message.role == .assistant
                && (!(visibleThoughts ?? "").isEmpty || !(message.trace ?? []).isEmpty))
            || ((message.role == .assistant || message.role == .error) && message.modelSnapshot != nil) {
            WrappingControlsLayout(
                alignment: message.role == .user ? .trailing : .leading,
                spacing: 8,
                rowSpacing: 4
            ) {
                if message.role == .assistant {
                    HStack(spacing: 2) {
                        variationSwitcher
                        answerCopyButton
                        Button(action: { onRetryAnswer?(message.id) }) {
                            Label(L.string("chat.action.retry"), systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.iconOnly)
                        .help(L.string("chat.action.retry"))
                        .disabled(isBusy)
                        if let trace = message.trace, !trace.isEmpty {
                            Button(action: { onOpenTrace?(message.id, trace) }) {
                                Label(L.format("chat.trace.label", trace.count), systemImage: "list.bullet.rectangle")
                            }
                            .labelStyle(.iconOnly)
                            .help(L.format("chat.trace.label", trace.count))
                            .accessibilityLabel(Text(L.format("chat.trace.label", trace.count)))
                        } else if message.contextReport != nil {
                            Button(action: { onOpenTrace?(message.id, []) }) {
                                Label(L.string("chat.trace.context"), systemImage: "list.bullet.rectangle")
                            }
                            .labelStyle(.iconOnly)
                            .help(L.string("chat.trace.context"))
                        }
                        if !visibleText.isEmpty && (onSaveAsNote != nil || onSaveAsKnowledge != nil || onCreateSchedule != nil) {
                            Menu {
                                if let onSaveAsKnowledge {
                                    Button {
                                        onSaveAsKnowledge(visibleText)
                                    } label: {
                                        Label(L.string("chat.session.save_to_knowledge"), systemImage: "books.vertical")
                                    }
                                }
                                if let onSaveAsNote {
                                    Button {
                                        onSaveAsNote(visibleText)
                                    } label: {
                                        Label(L.string("chat.action.save_to_note"), systemImage: "note.text.badge.plus")
                                    }
                                }
                                if let onCreateSchedule {
                                    Divider()
                                    Button {
                                        onCreateSchedule(message.id)
                                    } label: {
                                        Label(L.string("chat.action.create_schedule"), systemImage: "calendar.badge.clock")
                                    }
                                }
                            } label: {
                                Label(L.string("chat.action.save_menu"), systemImage: "tray.and.arrow.down")
                                    .labelStyle(.iconOnly)
                            }
                            .menuStyle(.button)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help(L.string("chat.action.save_menu.help"))
                            .accessibilityLabel(L.string("chat.action.save_menu"))
                        }
                        if !visibleText.isEmpty && (onForkFromHere != nil || onCreateApp != nil) {
                            Menu {
                                if let onForkFromHere {
                                    Button {
                                        onForkFromHere(message.id)
                                    } label: {
                                        Label(L.string("chat.action.fork"), systemImage: "arrow.triangle.branch")
                                    }
                                    .disabled(isBusy)
                                }
                                if let onCreateApp {
                                    Button {
                                        onCreateApp(visibleText)
                                    } label: {
                                        Label(L.string("chat.action.create_app"), systemImage: "square.grid.3x3")
                                    }
                                }
                            } label: {
                                Label(L.string("chat.action.more"), systemImage: "ellipsis")
                                    .labelStyle(.iconOnly)
                            }
                            .menuStyle(.button)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help(L.string("chat.action.more"))
                            .accessibilityLabel(L.string("chat.action.more"))
                        }
                    }
                    // 操作区右侧：只读运行元信息（模型紧跟在更多按钮后，其后为速率、Token、估算费用）统一退居次级字号
                    if hasAssistantTelemetry {
                        modelLabel
                        generationUsage
                    }
                } else if message.role == .user {
                    copyButton(displayedQuestion)
                    Button(action: startEditing) {
                        Label(L.string("chat.action.edit"), systemImage: "pencil")
                    }
                    .labelStyle(.iconOnly)
                    .help(L.string("chat.action.edit"))
                    .disabled(isBusy)
                } else if message.role == .error {
                    variationSwitcher
                    copyButton(visibleText)
                    Button(action: { onRetryAnswer?(message.id) }) {
                        Label(L.string("chat.action.retry"), systemImage: "arrow.clockwise")
                    }
                    .labelStyle(.iconOnly)
                    .help(L.string("chat.action.retry"))
                    .disabled(isBusy)
                    errorRecoveryButtons
                }
                if message.role == .error { modelLabel }
            }
            .font(MeetTypography.secondary)
            .foregroundColor(.secondary)
            .buttonStyle(HoverHighlightButtonStyle())
            .padding(.top, 1)
        }
    }


    static func resolvedErrorKind(for message: ChatMessage, visibleText: String) -> ChatErrorKind {
        if let kind = message.errorKind {
            return kind
        }
        let lower = visibleText.lowercased()
        if lower.contains("budget") || visibleText.contains("预算") || visibleText.contains("額度") || visibleText.contains("额度") {
            return .budgetExceeded
        }
        if lower.contains("429") || lower.contains("rate limit") || visibleText.contains("限流") || visibleText.contains("频率") {
            return .rateLimited
        }
        if lower.contains("api key") || lower.contains("401") || lower.contains("403")
            || lower.contains("provider") || lower.contains("endpoint") || visibleText.contains("密钥")
            || visibleText.contains("金鑰") || visibleText.contains("鉴权") || visibleText.contains("提供者") || visibleText.contains("服务商") {
            return .providerAuth
        }
        if lower.contains("context") || lower.contains("token limit") || lower.contains("too long")
            || visibleText.contains("上下文") {
            return .contextOverflow
        }
        return .other
    }

    @ViewBuilder
    private var errorRecoveryButtons: some View {
        let kind = Self.resolvedErrorKind(for: message, visibleText: visibleText)
        switch kind {
        case .budgetExceeded:
            if let onOpenBudget {
                Button(action: onOpenBudget) {
                    Label(L.string("chat.error.action.budget"), systemImage: "gauge.with.dots.needle.50percent")
                }
                .disabled(isBusy)
            }
        case .providerAuth, .localPolicyMismatch:
            if let onOpenProviderSettings {
                Button(action: onOpenProviderSettings) {
                    Label(L.string("chat.error.action.providers"), systemImage: "server.rack")
                }
            }
        case .rateLimited:
            if let onSwitchModelAndRetry {
                Button(action: onSwitchModelAndRetry) {
                    Label(L.string("chat.error.action.switch_model"), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isBusy)
            }
            if let onOpenProviderSettings {
                Button(action: onOpenProviderSettings) {
                    Label(L.string("chat.error.action.providers"), systemImage: "server.rack")
                }
            }
        case .contextOverflow:
            if let onSummarizeAndNewChat {
                Button(action: onSummarizeAndNewChat) {
                    Label(L.string("product.context.summary"), systemImage: "text.badge.minus")
                }
                .disabled(isBusy)
            }
        case .workspaceBroken:
            if let onReauthorizeWorkspace {
                Button(action: onReauthorizeWorkspace) {
                    Label(L.string("workspace.reauthorize"), systemImage: "folder.badge.gear")
                }
            }
        case .network, .other:
            EmptyView()
        }
    }

    @ViewBuilder
    private var modelLabel: some View {
        if let model = message.modelSnapshot {
            Text(verbatim: model.isResolved ? model.modelID : L.format("chat.model.selected", model.modelID))
                .font(MeetTypography.caption)
                .foregroundStyle(NavigationAppearance.supportingText)
                .fixedSize(horizontal: false, vertical: true)
                .help(model.chatModelHelp)
                .accessibilityLabel(Text(model.chatModelHelp))
                .accessibilityIdentifier("chat.answer.model")
        }
    }

    // MARK: Generation Usage

    /// 操作区右侧的只读生成指标：统一小号等宽字，视觉退居交互按钮之后。
    @ViewBuilder
    private var generationUsage: some View {
        if let rate = generationRate?.rate {
            generationRateLabel(rate, isAverage: generationRate?.isAverage ?? false)
        }
        tokenUsageLabel
    }

    /// 测速标签仅显示图标与速率；悬停提示和辅助功能名称区分实时与本轮平均。
    private func generationRateLabel(_ rate: TokenGenerationRate, isAverage: Bool) -> some View {
        let number = rate.tokensPerSecond.formatted(.number.precision(.fractionLength(1)))
        let speed = (rate.isEstimated ? "≈" : "") + number
        let description = L.format(isAverage ? "chat.generation.average" : "chat.generation.speed", speed)
        return HStack(spacing: 2) {
            Image(systemName: "bolt.fill")
            Text(speed)
        }
        .font(MeetTypography.caption.monospacedDigit())
        .foregroundStyle(NavigationAppearance.supportingText)
        .help(description + "\n" + L.string("chat.generation.help"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(description))
        .accessibilityIdentifier("chat.generation.speed")
    }

    /// 本轮输入/输出 Token；仅有总数（旧数据或提供方未返回用量拆分）时回退到总量。
    @ViewBuilder
    private var tokenUsageLabel: some View {
        if let input = message.inputTokens, let output = message.outputTokens {
            ChatTokenUsageLabel(input: input, output: output, estimatedCostText: estimatedCostText, compactCostText: compactCostText)
                .font(MeetTypography.caption)
                .foregroundStyle(NavigationAppearance.supportingText)
        } else if let tokens = message.tokenCount {
            let count = compactTokenCount(tokens)
            let description = L.format("chat.tokens", count)
            HStack(spacing: 2) {
                Image(systemName: "number")
                Text(count)
            }
            .font(MeetTypography.caption.monospacedDigit())
            .foregroundStyle(NavigationAppearance.supportingText)
            .help(description)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(description))
        }
    }

    // MARK: Variation Switcher

    /// 版本切换器（‹ 1/2 ›）：重试/编辑重发产生多个版本时显示，
    /// 左右箭头切换查看不同尝试的问答
    @ViewBuilder
    private var variationSwitcher: some View {
        if let variations = message.variations, variations.count > 1 {
            let active = min(max(message.activeVariationIndex, 0), variations.count - 1)
            HStack(spacing: 2) {
                Button(action: { onSwitchVariation?(message.id, active - 1) }) {
                    Image(systemName: "chevron.left")
                }
                .disabled(active <= 0 || isBusy)
                Text("\(active + 1)/\(variations.count)")
                    .font(MeetTypography.secondary.monospaced())
                    .foregroundStyle(.secondary)
                Button(action: { onSwitchVariation?(message.id, active + 1) }) {
                    Image(systemName: "chevron.right")
                }
                .disabled(active >= variations.count - 1 || isBusy)
            }
            .help(L.string("chat.variation.hint"))
        }
    }

    private func copyButton(_ text: String) -> some View {
        Button(action: {
            copyText(text)
        }) {
            Label(
                L.string("common.copy"),
                systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
            )
            .foregroundStyle(copiedFeedback ? Color.green : Color.secondary)
        }
        .labelStyle(.iconOnly)
        .help(L.string("common.copy"))
    }

    /// 与参考入口共用普通按钮样式，复制当前回答版本的 Markdown 原文。
    private var answerCopyButton: some View {
        copyButton(visibleText)
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedFeedback = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            copiedFeedback = false
        }
    }

    // MARK: - Edit Mode

    private var editEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $editText)
                .font(.system(size: typography.bodySize))
                .frame(minHeight: 60)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.accentColor.opacity(0.5), lineWidth: 1)
                )
            HStack {
                Text(L.string("chat.action.edit.hint"))
                    .font(MeetTypography.secondary)
                    .foregroundColor(.secondary)
                Spacer()
                Button(L.string("common.cancel")) {
                    isEditing = false
                }
                Button(action: submitEdit) {
                    Label(L.string("chat.action.resend"), systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(maxWidth: 420)
    }

    private func startEditing() {
        editText = visibleText
        isEditing = true
    }

    private func submitEdit() {
        let newText = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newText.isEmpty else { return }
        isEditing = false
        onResendEdited?(message.id, newText)
    }

    // MARK: - Attachments

    /// 附件区：图片和普通文件分别布局。
    private func attachmentRow(_ attachments: [ChatAttachment]) -> some View {
        let images = attachments.filter(\.isImage)
        let others = attachments.filter { !$0.isImage }
        return VStack(alignment: .leading, spacing: MeetSpacing.sm) {
            imageAttachmentRow(images)
            if !others.isEmpty {
                fileAttachmentRow(others)
            }
        }
    }

    /// 多图沿用自适应宫格；单图保留紧凑缩略图与点击浏览入口。
    @ViewBuilder
    private func imageAttachmentRow(_ images: [ChatAttachment]) -> some View {
        if images.count >= 2 {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 108), spacing: MeetSpacing.sm,
                                   alignment: message.role == .user ? .trailing : .leading)],
                alignment: message.role == .user ? .trailing : .leading,
                spacing: MeetSpacing.sm
            ) {
                ForEach(images) { attachment in
                    imageThumb(attachment, side: 108)
                }
            }
        } else {
            ForEach(images) { attachment in
                imageThumb(attachment, side: 160)
            }
        }
    }

    private func fileAttachmentRow(_ files: [ChatAttachment]) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: MeetSpacing.sm) {
            ForEach(files.filter { [.video, .audio].contains($0.mediaKind) }) { attachment in
                ConversationMediaCard(attachment: attachment)
            }
            let documents = files.filter { ![.video, .audio].contains($0.mediaKind) }
            if !documents.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: MeetSpacing.sm) {
                        ForEach(documents) { attachment in fileChip(attachment) }
                    }
                }
            }
        }
    }

    /// 图片缩略图（点击进图片浏览器）
    private func imageThumb(_ attachment: ChatAttachment, side: CGFloat) -> some View {
        Button(action: { viewingAttachment = attachment }) {
            AttachmentThumbnail(space: space, path: attachment.path, side: side)
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.3), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .help(attachment.name)
    }

    /// 非图片附件 chip：支持点击原生预览与右键在访达中定位
    private func fileChip(_ attachment: ChatAttachment) -> some View {
        let fileURL = URL(fileURLWithPath: attachment.path)
        let exists = FileManager.default.fileExists(atPath: attachment.path)
        return Button {
            guard exists else { return }
            previewingFileURL = fileURL
        } label: {
            HStack(spacing: 4) {
                Image(systemName: AttachmentService.isAudio(url: fileURL)
                    ? "waveform" : "doc")
                    .font(MeetTypography.secondary)
                Text(attachment.name)
                    .font(MeetTypography.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.12))
            .cornerRadius(6)
        }
        .buttonStyle(.plain)
        .disabled(!exists)
        .help(exists ? L.string("chat.attachment.preview") + " · " + attachment.name : attachment.name)
        .contextMenu {
            if exists {
                Button {
                    previewingFileURL = fileURL
                } label: {
                    Label(L.string("chat.attachment.preview"), systemImage: "eye")
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } label: {
                    Label(L.string("chat.attachment.reveal"), systemImage: "folder")
                }
            }
        }
    }

    private var background: Color {
        switch message.role {
        case .user: return Color.accentColor.opacity(0.15)
        case .assistant: return Color.gray.opacity(0.1)
        case .error: return Color.red.opacity(0.1)
        }
    }
}

struct ChatTokenUsageLabel: View {
    let input: Int
    let output: Int
    var isSessionTotal = false
    var estimatedCostText: String? = nil
    var compactCostText: String? = nil

    var body: some View {
        let inputText = compactTokenCount(input)
        let outputText = compactTokenCount(output)
        let usage = L.format("chat.tokens.io", inputText, outputText)
        let baseHelp = isSessionTotal ? L.string("chat.session.tokens.io.help") : usage
        let fullHelp = estimatedCostText.map { baseHelp + "\n" + $0 } ?? baseHelp
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                Image(systemName: "arrow.up")
                Text(inputText)
            }
            HStack(spacing: 2) {
                Image(systemName: "arrow.down")
                Text(outputText)
            }
            if let compactCostText {
                Text("·")
                    .foregroundStyle(.secondary.opacity(0.45))
                Text(compactCostText)
                    .foregroundStyle(.secondary.opacity(0.85))
            }
        }
        .monospacedDigit()
        .help(fullHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(isSessionTotal ? L.string("product.usage.total") + " " + usage : usage))
    }
}

func compactTokenCount(_ value: Int) -> String {
    if value >= 1000 {
        return String(format: "%.1fk", Double(value) / 1000)
    }
    return "\(value)"
}
