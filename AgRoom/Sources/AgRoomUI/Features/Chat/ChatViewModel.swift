import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

@MainActor
@Observable
final class ChatViewModel: MenuBarActivitySource {
    let spaceScope: SpaceScope
    let sessionService: SessionService?
    let goalCoordinator: GoalCoordinator?
    var goalsBySession: [UUID: ExecutionGoal] = [:]
    @ObservationIgnored var isPreparingToQuit = false
    var preparingGoalSessions: Set<UUID> = []
    var requestedGoalStops: [UUID: GoalStopReason] = [:]
    var pendingGoalReceipts: [UUID: (UUID, GoalRunReceipt)] = [:]
    var committingGoalReceiptSessions: Set<UUID> = []
    /// 工作区注册表（全局：名称↔目录，供列表分组与会话写入根解析）
    let workspaceRegistry: WorkspaceRegistry
    let draftDefaults: UserDefaults?
    let observesHostServices: Bool
    let makeEngine: (@MainActor (ChatEngineRequest) async throws -> DispatcherEngine)?
    let generateTitle: (@MainActor ([EngineMessage], LLMConfig) async throws -> String)?
    var titleRequests: Set<UUID> = []
    var chatModels: [ChatModelChoice] = []
    @ObservationIgnored var chatModelsLoadID = UUID()
    var pendingProviderIDs: [UUID: UUID] = [:]
    var pendingReasoning: [UUID: (provider: LLMProviderConfig, effort: ReasoningEffort)] = [:]
    let attachmentStore: ConversationAttachmentStore
    var attachmentPreparations: [UUID: Task<Bool, Never>] = [:]
    // nil identifies the composer before its first session is created.
    var loadingAttachmentBatches: [UUID?: Int] = [:]
    @ObservationIgnored var attachmentPruneTask: Task<Void, Never>?
    var importingURLs: [UUID: [URL]] = [:] {
        didSet { scheduleAttachmentPrune() }
    }
    let importAttachment: @Sendable (URL, String) throws -> URL
    let saveGeneratedImages: @Sendable ([EngineImage], AppSpace) throws -> [ChatAttachment]
    var preparingFirstTaskSessionID: UUID?
    var startingFirstTask = false
    var firstTaskPreparationID = UUID()

    @ObservationIgnored var messageLocations: [UUID: (session: UUID, si: Int, mi: Int)] = [:]
    let turnIndex = ChatTurnIndex()
    var sessions: [ChatSession] = []
    /// 本空间工作区列表快照（注册表读取，界面分组与下拉用）
    var workspaces: [ChatWorkspace] = []
    @ObservationIgnored var markdownSnapshot: (sessionID: UUID, workspace: ChatWorkspace?, policy: TaskDataPolicy, context: MarkdownSourceContext)?
    /// 本空间的工作区列表折叠状态；切换功能页时跟随模型保留。
    var collapsedWorkspaceIds: Set<UUID> = []
    /// 目录已不存在的本空间工作区（下拉/分组标记「失效」，避免静默回退）
    var brokenWorkspaceIds: Set<UUID> = []
    /// 会话列表筛选（当前 / 已归档）：与选择状态一起按空间保留。
    /// 切功能页返回时列表与详情看向同一份筛选，不再出现「列表回到当前、详情仍是已归档」；
    /// 完整重启后模型重建，默认「当前对话」
    var sessionFilter: SessionFilter = .active
    /// 「显示隐藏对话」设置的同步快照（进入页面 / 设置变化时写入）：
    /// 列表过滤与选择规则共同读取同一份，避免两处各持一份而分歧
    var showHiddenSessions = false
    /// 新建会话继承的工作区（用户最近选择；随会话切换同步）
    var preferredWorkspaceId: UUID?
    /// 新建会话继承的模式（聊天 / 编码；随会话切换同步）
    var preferredMode: ChatMode = .chat
    /// Auto is a current-session choice; only an unassigned draft may preselect it.
    var preferredAutoReview = false
    /// Future sessions use the default, with an optional one-draft preset override.
    var preferredHostExecution = false
    var preferredDataPolicy: TaskDataPolicy = .configuredServices
    var preferredPermissionMode: PermissionMode = DispatcherSettings.defaultPermissionMode
    private(set) var foregroundChatVisible = false
    func setChatPresented(_ presented: Bool) {
        guard presented != foregroundChatVisible else { return }
        foregroundChatVisible = presented
        if !presented {
            revokeForegroundInteractions()
        } else if isLoaded, let id = activeSessionId, session(id: id)?.isMessagesLoaded == false {
            // 切回原空间时选中项未变，不会再次触发 activeSessionId 的 didSet。
            Task { [weak self] in await self?.loadMessagesIfNeeded() }
        }
    }
    func revokeForegroundInteractions() {
        for run in runState.allRuns { run.endInteractions() }
    }
    var activeSessionId: UUID? {
        didSet {
            if oldValue != activeSessionId {
                if let oldValue { runState.current(for: oldValue)?.endInteractions() }
                folderDraftSessionGeneration &+= 1
                turnIndex.invalidate()
                sourceMessageFocus = nil
                arrangementEditor = nil
                isComposingGoal = false
                if let old = oldValue, sessions.contains(where: { $0.id == old }) {
                    draftAttachments[old] = pendingAttachments.isEmpty ? nil : pendingAttachments
                    draftReferences[old] = pendingReferences.isEmpty ? nil : pendingReferences
                }
                if let current = activeSessionId {
                    if oldValue != nil || pendingAttachments.isEmpty {
                        pendingAttachments = draftAttachments.removeValue(forKey: current) ?? []
                    }
                    if oldValue != nil || pendingReferences.isEmpty {
                        pendingReferences = draftReferences.removeValue(forKey: current) ?? []
                    }
                } else {
                    pendingAttachments = []
                    pendingReferences = []
                }
            }
            // 输入草稿按会话保存/恢复（切走存当前，切回载目标）
            if let old = oldValue, sessions.contains(where: { $0.id == old }) {
                drafts[old] = inputText.isEmpty ? nil : inputText
                persistDrafts()
            }
            inputText = activeSessionId.flatMap { drafts[$0] } ?? ""
            // 新建会话继承当前会话的工作区与模式
            if let current = activeSessionId,
               let session = sessions.first(where: { $0.id == current }) {
                preferredWorkspaceId = resolvedWorkspaceId(session.workspaceId)
                preferredMode = session.mode
                // 权限模式不随当前会话继承：新会话始终用设置页的默认值（或用户在
                // 无活跃会话时的显式选择），避免“点开一个扩展访问会话后新会话也全开”。
            }
            // 右侧轨迹面板同步为该会话最近一轮的工具轨迹；消息按需加载
            if let activeSessionId { lastMessageAccess[activeSessionId] = Date() }
            trimLoadedSessions()
            loadActiveTrace()
            // 切会话保留各会话自己的出队预留：续发绑定的是会话身份，不因切换而丢
            Task { await loadMessagesForActiveIfNeeded() }
        }
    }
    /// A → B → A invalidates pending folder picks and goal submissions even if IDs match again.
    var folderDraftSessionGeneration = 0
    var inputText = ""
    var nextMemoryExclusions: Set<UUID> = []
    private var unassignedMemoryExclusion = false
    var excludesMemoryForNextTurn: Bool {
        get { activeSessionId.map { nextMemoryExclusions.contains($0) } ?? unassignedMemoryExclusion }
        set {
            if let id = activeSessionId {
                if newValue { nextMemoryExclusions.insert(id) } else { nextMemoryExclusions.remove(id) }
            } else { unassignedMemoryExclusion = newValue }
        }
    }
    func memoryExclusion(for sessionID: UUID?) -> Bool {
        sessionID.map { nextMemoryExclusions.contains($0) } ?? unassignedMemoryExclusion
    }
    func consumeMemoryExclusion(for sessionID: UUID?) {
        if let sessionID { nextMemoryExclusions.remove(sessionID) } else { unassignedMemoryExclusion = false }
    }
    func claimUnassignedMemoryChoice() {
        guard unassignedMemoryExclusion, let id = activeSessionId else { return }
        nextMemoryExclusions.insert(id); unassignedMemoryExclusion = false
    }
    var isMemoryExcludedInCurrentRun: Bool {
        activeSessionId.flatMap { runState.current(for: $0) }?.memoryExcluded == true
    }
    struct MessageFocus: Equatable {
        let id = UUID()
        let sessionID: UUID
        let messageID: UUID
    }
    var sourceMessageFocus: MessageFocus?
    var sourceNavigationID = UUID()
    var sourceLoadingSessionID: UUID?
    /// 各会话的输入草稿（持久化到 UserDefaults，重启恢复）
    var drafts: [UUID: String] = [:]
    var arrangements: [UUID: SessionArrangementDraft] = [:]
    var arrangementEditor: ArrangementPresentation?
    /// 输入草稿持久化键前缀；实际键按空间拼接，两空间不再共用一份完整字典
    private static let draftsKeyPrefix = "agroom.chat.drafts"
    /// 升级前的共享草稿键（迁移来源：按会话归属分流后清空已认领项；
    /// 归属未知/已删会话的条目留在原键，作为隔离恢复区，不猜测归属）
    static let legacyDraftsKey = "agroom.chat.drafts"
    /// 本空间草稿持久化键（物理隔离：A/B 空间各写各的键，不再互相覆盖）
    var draftsKey: String { "\(Self.draftsKeyPrefix).\(space.rawValue)" }
    /// 消息按需加载中的会话（期间禁止该会话发送，防止把摘要会话当空会话覆盖入库）。
    /// 按会话记录：切换会话时在途加载的宿主仍是原会话，不能拿来挡住其他会话的发送
    var loadingMessageSessionIds: Set<UUID> = []
    /// 消息按需加载失败的会话（读取抛错；期间不置 loaded，避免以空历史覆盖库内原数据）。
    /// 界面据此提示「尚未加载成功」并提供重试
    var loadingEditHistory: Set<UUID> = []
    var pendingBranchSources: [UUID: SessionRestoreVersion] = [:]
    var failedMessageLoadSessionIds: Set<UUID> = []
    /// 模式落库的按会话串行链：快速连续切换时保证最后一次成功写入最后落库
    var modeWriteTasks: [UUID: Task<Void, Never>] = [:]
    /// A pending preset is published only after both knobs have been saved.
    var permissionWriteTasks: [UUID: Task<Void, Never>] = [:]
    /// 消息补载请求世代：跨 await 只携带会话 ID 与世代号，返回后世代不匹配即放弃写回，
    /// 避免并发补载/删除后的旧结果覆盖新内容
    @ObservationIgnored var messageLoadGenerations: [UUID: UUID] = [:]
    var savingCounts: [UUID: Int] = [:]
    /// A successful daemon handoff owns this session's next write. Queued App
    /// saves must not replace the daemon's newer answer or suspension state.
    var handedOffSessionIds: Set<UUID> = []
    var handedOffRecordIDs: [UUID: UUID] = [:]
    /// An indeterminate disk result keeps the original claimed snapshot in
    /// memory. It cannot count as a successful handoff or permit App exit.
    var uncertainHandoffs: [UUID: (run: ChatRunContext, record: DaemonRunRecord)] = [:]
    var metadataMutationSessionIds: Set<UUID> = []
    var sessionWriteGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored var pendingPinTargets: [UUID: Bool] = [:]
    var endingInterruptedSessionIds: Set<UUID> = []
    @ObservationIgnored var lastMessageAccess: [UUID: Date] = [:]
    var bodySearchMatches: Set<UUID> = []
    var bodySearchQuery = ""

    func protectsLocalState(_ id: UUID) -> Bool {
        attachmentPreparations[id] != nil || runState.current(for: id) != nil || pendingConfirmations[id] != nil ||
            pendingQuestions[id] != nil || permissionWriteTasks[id] != nil ||
            persistFailuresBySession[id] != nil || savingCounts[id, default: 0] > 0
    }

    func suspendInactiveSpaceMemory() {
        revokeForegroundInteractions()
        turnIndex.invalidate()
        messageLocations.removeAll()
        messageLoadGenerations.removeAll()
        loadingMessageSessionIds.removeAll()
        for index in sessions.indices {
            let id = sessions[index].id
            guard sessions[index].isMessagesLoaded, !protectsLocalState(id),
                  !sendQueue.hasPending(for: id) else { continue }
            unloadHistory(at: index)
        }
    }

    func unloadHistory(at index: Int) {
        let id = sessions[index].id
        if messageLoadGenerations[id] != nil { invalidateMessageLoad(id) }
        sessions[index].messages = []
        sessions[index].isMessagesLoaded = false
        sessions[index].messageOffset = 0
        tracePanelBySession[id] = nil
        messageLocations.removeAll()
    }

    func trimLoadedSessions() {
        let maxCount = 6, maxBytes = 16 * 1024 * 1024
        var bytes = 0
        var loaded: [(index: Int, bytes: Int)] = []
        for (index, session) in sessions.enumerated() where session.isMessagesLoaded {
            let size = Self.messageBytes(session.messages)
            bytes += size
            loaded.append((index, size))
        }
        var count = loaded.count
        guard count > maxCount || bytes > maxBytes else { return }
        // 同步卸载只清空正文，数组次序不变。复用首次扫描的下标和大小。
        loaded.sort {
            lastMessageAccess[sessions[$0.index].id, default: .distantPast]
                < lastMessageAccess[sessions[$1.index].id, default: .distantPast]
        }
        for candidate in loaded {
            guard count > maxCount || bytes > maxBytes else { break }
            let id = sessions[candidate.index].id
            guard id != activeSessionId, !protectsLocalState(id), !sendQueue.hasPending(for: id) else { continue }
            unloadHistory(at: candidate.index)
            bytes -= candidate.bytes
            count -= 1
        }
    }
    private static func messageBytes(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { total, message in
            total + message.content.utf8.count + (message.thoughts?.utf8.count ?? 0) +
                (message.trace ?? []).reduce(0) { $0 + ($1.argumentsFull?.utf8.count ?? 0) + ($1.resultFull?.utf8.count ?? 0) } +
                (message.variations ?? []).reduce(0) { $0 + $1.content.utf8.count + ($1.thoughts?.utf8.count ?? 0) }
        }
    }
    /// 活跃会话是否正在按需加载消息
    var isActiveSessionLoading: Bool {
        activeSessionId.map { loadingMessageSessionIds.contains($0) || loadingEditHistory.contains($0) || sourceLoadingSessionID == $0 || preparingFirstTaskSessionID == $0 } ?? false
    }
    /// 活跃会话是否消息加载失败（读取抛错、未置 loaded）：界面提示并提供重试
    var isActiveSessionLoadFailed: Bool {
        activeSessionId.map(failedMessageLoadSessionIds.contains) ?? false
    }
    /// 活跃会话的消息读取健康态
    var activeSessionMessageHealth: MessageLoadHealth {
        guard let id = activeSessionId,
              let session = sessions.first(where: { $0.id == id }) else { return .healthy }
        return session.messageLoadHealth
    }
    /// 活跃会话是否存在损坏消息（非 healthy）。
    /// 此时禁止发送：内存 messages 是跳过坏行后的压缩数组，按此覆盖保存会丢内容
    var isActiveSessionCorrupted: Bool { activeSessionMessageHealth != .healthy }
    /// 指定会话是否正在流式执行（挂起与空闲都为 false）
    func isSessionRunning(_ sessionId: UUID) -> Bool {
        runState.current(for: sessionId)?.isStreaming ?? false
    }
    /// 执行与最终保存收尾都保持忙碌；确认/提问的稳定挂起仍属于等待状态。
    var isAnyRunning: Bool { runState.allRuns.contains { $0.isStreaming || $0.hasFinalResponse || $0.isFinishing } }
    /// 仅输出活动标记；自动审核仍算工作，转为人工处理后才显示等待。
    var menuBarActivity: MenuBarRobotActivity {
        MenuBarRobotActivity(
            isWorking: isAnyRunning || !stoppingSessionIds.isEmpty || !autoReviewingSessionIds.isEmpty,
            needsAttention: pendingConfirmations.keys.contains { !autoReviewingSessionIds.contains($0) }
                || !pendingQuestions.isEmpty
        )
    }
    /// 活跃会话是否正在跑自己的运行轮（其他会话后台运行时为 false）
    var isRunningHere: Bool {
        activeSessionId.map(isSessionRunning) ?? false
    }
    /// 活跃会话是否已发出停止请求、仍在等待收尾
    var isStoppingHere: Bool {
        guard let activeSessionId else { return false }
        return stoppingSessionIds.contains(activeSessionId)
    }
    var errorMessage: String?
    /// 各会话最近一次写库失败的原因（写失败保留内存版本不丢，界面提示「尚未保存」并可重试）
    var persistFailuresBySession: [UUID: String] = [:]
    /// 活跃会话是否有未保存的更改（上次写库失败）
    var isActiveSessionPersistFailed: Bool {
        guard let id = activeSessionId else { return false }
        return persistFailuresBySession[id] != nil
    }
    var activeSessionPersistFailureReason: String? {
        activeSessionId.flatMap { persistFailuresBySession[$0] }
    }
    /// 危险操作等待用户确认（按会话归属：切换会话只展示本会话的卡）
    var pendingConfirmations: [UUID: PendingConfirmation] = [:]
    /// 活跃会话的待确认卡（其他会话的挂起卡不闯入当前会话）
    var pendingConfirmation: PendingConfirmation? {
        activeSessionId.flatMap { pendingConfirmations[$0] }
    }
    /// 列表标记已经挂起、可由用户批准的工具调用或团队文件写审批。
    func isAwaitingApproval(_ sessionId: UUID) -> Bool {
        if pendingTeamApprovalSessionIDs.contains(sessionId) { return true }
        return pendingConfirmations[sessionId]?.approvalID != nil
            && !isAutoReviewing(sessionId: sessionId)
            && runState.current(for: sessionId)?.isStreaming == false
    }
    /// 结构化提问等待用户作答（表单卡；按会话归属）
    var pendingQuestions: [UUID: PendingQuestion] = [:]
    /// 活跃会话的待作答表单（其他会话的表单不闯入当前会话）
    var pendingQuestion: PendingQuestion? {
        activeSessionId.flatMap { pendingQuestions[$0] }
    }
    /// 正在自动审核中的会话（审核在途；期间保留原确认卡与运行身份，转人工时卡片重新可见）
    var autoReviewingSessionIds: Set<UUID> = []
    /// 已选择未发送的附件（原始路径；发送时按约定落地）
    var pendingAttachments: [URL] = [] {
        didSet { scheduleAttachmentPrune() }
    }
    @ObservationIgnored var managedPastes: Set<URL> = []
    var artifactAttachmentOrigins: [URL: TaskArtifact] = [:]
    var artifactAttachmentPins: [URL: TaskArtifactPreviewPin] = [:]
    var draftAttachments: [UUID: [URL]] = [:] {
        didSet { scheduleAttachmentPrune() }
    }
    /// 待发送的结构化资料引用芯片（按会话隔离保存，发送时与用户输入一并提交给模型）
    var pendingReferences: [ChatMessageReference] = []
    var draftReferences: [UUID: [ChatMessageReference]] = [:]
    var artifactContinuationID = UUID()
    var productDraftPreparationID = UUID()
    /// 各会话的右侧轨迹面板内容（运行中逐步追加）。
    /// 内容是否存在本身就是「内容状态」：为空即无内容，入口提示与页签据此显隐，
    /// 但**不**据此决定是否插入固定分栏（见 `rightPanelMode`）。
    /// 按会话归属：A 的轨迹继续写入 A，不会覆盖正在查看的 B 的面板
    var tracePanelBySession: [UUID: TracePanelContent] = [:]
    /// 活跃会话的轨迹面板工具轨迹
    var liveTrace: [DispatcherTraceEntry] {
        activeSessionId.flatMap { tracePanelBySession[$0]?.trace } ?? []
    }
    /// 轨迹面板当前展示轮的请求上下文报告（按关联消息实时读取；纯文本轮次无轨迹也可展示）
    var liveContextReport: RequestContextReport? {
        guard let messageID = activeSessionId.flatMap({ tracePanelBySession[$0]?.messageID }),
              let loc = locate(messageID) else { return nil }
        return sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport
    }
    /// 浏览器页签内容状态：是否已有打开的标签（与轨迹内容相互独立，可同时存在）
    var showBrowserPanel = false
    // The workspace's collaboration entry is available even before the first tool call.
    var showCollaborationTab = true
    /// 右侧面板显示形态：关闭 / 浮层 / 固定分栏。后台事件只改内容态，
    /// 只有用户主动操作才改变显示形态与三栏宽度（见 `RightPanelMode`）
    var rightPanelMode: RightPanelMode = .closed
    /// 右侧面板当前展示的页签（轨迹/浏览器）
    var rightTab: RightPanelTab = .trace
    /// 面板内容是否存在——工具轨迹或本轮请求上下文（入口提示与页签显隐的依据）
    var hasTraceContent: Bool { !liveTrace.isEmpty || liveContextReport != nil }
    var availableRightTabs: [RightPanelTab] {
        let hidden = activeSessionId.flatMap { tracePanelBySession[$0]?.hiddenTabs } ?? []
        var tabs: [RightPanelTab] = hasTraceContent ? [.trace] : []
        if showCollaborationTab { tabs.append(.collaboration) }
        if liveContextReport != nil { tabs.append(.references) }
        tabs.removeAll { hidden.contains($0) }
        if showBrowserPanel { tabs.append(.browser) }
        return tabs
    }
    /// 面板是否需要渲染（浮层或固定栏；固定栏内容为空时显示空态而非消失）
    var isRightPanelVisible: Bool { rightPanelMode != .closed }
    /// 当前流式输出中的消息 id（正文按完整累计快照后台解析 Markdown）。
    /// 取活跃会话自己的运行：其他会话后台运行时本会话不显示打字指示
    var streamingMessageId: UUID? {
        guard let run = activeRun, run.isStreaming else { return nil }
        return run.messageID
    }

    // MARK: - 对话技能生成与沉淀提示
    /// 按会话保留的“是否生成技能”确认；切换会话时不串台。
    var skillGenerationOffers: [UUID: PendingSkillGenerationOffer] = [:] {
        didSet { scheduleAttachmentPrune() }
    }
    var activeSkillGenerationOffer: PendingSkillGenerationOffer? {
        activeSessionId.flatMap { skillGenerationOffers[$0] }
    }
    /// 完成足够问答轮次后弹出的「总结成技能」询问，按会话归属避免切换后串台。
    var pendingDistillPromptSessionIds: Set<UUID> = []
    var skillDistillPrompt: Bool {
        activeSessionId.map { pendingDistillPromptSessionIds.contains($0) } ?? false
    }
    /// 已提示过「总结成技能」的会话（每会话只提示一次，拒绝/确认后不再打扰）
    var distillPromptedSessionIds: Set<UUID> = []
    /// 同一会话完成 10 个用户↔助手问答轮次后，才建议沉淀技能。
    static let distillRoundThreshold = 10
    /// 自动提炼长期记忆的轮次间隔：每跨过该间隔（第 5/10/15…轮）后台提炼一次
    static let memoryDistillRoundInterval = 5
    /// 在途请求按会话互斥，已处理的消息位置持久保存在该空间数据库。
    var extractingMemorySessions: Set<UUID> = []
    var undoingMemorySessions: Set<UUID> = []
    var undoneMemoryCounts: [UUID: Int] = [:]
    var recentlyAddedMemories: [UUID: [MemoryItem]] = [:]
    var isSummarizing = false

    /// 运行槽：本轮引擎/任务/流式缓冲的唯一所有者（按会话持有，空闲会话无条目）。
    /// 每次发送（或挂起后原地续跑）建立新上下文并分配新 runID；
    /// 旧运行的收尾只能清理自己会话的上下文，不能清零其他会话的运行
    let runState = ChatRunState()
    let handoffStore: DaemonHandoffStore
    /// 已发出停止请求但收尾尚未完成的会话。停止不是瞬时动作：
    /// 进程/网络请求可能还在退出，界面必须显示“正在停止”，不能提前宣称已结束。
    var stoppingSessionIds: Set<UUID> = []
    /// 活跃会话的当前运行上下文（并按会话查看其他会话的运行）
    var activeRun: ChatRunContext? {
        activeSessionId.flatMap { runState.current(for: $0) }
    }
    var activeTaskRunIDs: Set<UUID> { Set(runState.allRuns.map { $0.id.value }) }
    /// Agent 浏览器工具活动订阅（窗体跟随调用变化：自动弹出并切到浏览器页签）
    private var browserActivityCancellable: AnyCancellable?
    /// 已加载标志：视图模型由 RootView 持久持有（页签切换不重建），
    /// 重复 load 会用数据库快照覆盖正在流式生成中的会话
    var isLoaded = false
    /// 各会话当前运行引擎已累计的用量（输入/输出）快照：随流式增量、工具轨迹与轮次收尾刷新。
    /// 未落库的部分靠它计入「本轮对话累计 Token」，使计数在流式过程中持续累加。
    /// 按会话归属：A、B 同时运行各自的计数互不干扰
    var liveTokenUsageBySession: [UUID: (input: Int, output: Int)] = [:]
    var generationMetricsBySession: [UUID: ChatGenerationMeasurement] = [:]
    /// 运行中的多智体任务 ID（按消息 ID 索引）：`team_run` 启动时即刻写入，驱动气泡实时进度与右侧协作面板刷新。
    var liveTeamTaskIDByMessage: [UUID: UUID] = [:]
    /// 当前存在待处理团队写审批的会话 ID 集合（由空间审批流同步，驱动会话侧栏标记与快筛）。
    var pendingTeamApprovalSessionIDs: Set<UUID> = []

    convenience init(hub: Hub,
         space: AppSpace? = nil,
         workspaceRegistry: WorkspaceRegistry = .shared,
         observeHostServices: Bool = true,
         handoffStore: DaemonHandoffStore = .standard,
         draftDefaults: UserDefaults? = .standard,
         makeEngine: (@MainActor (ChatEngineRequest) async throws -> DispatcherEngine)? = nil,
         generateTitle: (@MainActor ([EngineMessage], LLMConfig) async throws -> String)? = nil,
         attachmentStore: ConversationAttachmentStore? = nil,
         importAttachment: (@Sendable (URL, String) throws -> URL)? = nil,
         saveGeneratedImages: (@Sendable ([EngineImage], AppSpace) throws -> [ChatAttachment])? = nil) {
        self.init(spaceScope: hub.scope(for: space ?? hub.spaceStore.current),
                  workspaceRegistry: workspaceRegistry,
                  observeHostServices: observeHostServices,
                  handoffStore: handoffStore,
                  draftDefaults: draftDefaults,
                  makeEngine: makeEngine,
                  generateTitle: generateTitle,
                  attachmentStore: attachmentStore, importAttachment: importAttachment,
                  saveGeneratedImages: saveGeneratedImages)
    }

    init(spaceScope: SpaceScope, workspaceRegistry: WorkspaceRegistry = .shared, observeHostServices: Bool = true,
         handoffStore: DaemonHandoffStore = .standard,
         draftDefaults: UserDefaults? = .standard,
         makeEngine: (@MainActor (ChatEngineRequest) async throws -> DispatcherEngine)? = nil,
         generateTitle: (@MainActor ([EngineMessage], LLMConfig) async throws -> String)? = nil,
         attachmentStore: ConversationAttachmentStore? = nil,
         importAttachment: (@Sendable (URL, String) throws -> URL)? = nil,
         saveGeneratedImages: (@Sendable ([EngineImage], AppSpace) throws -> [ChatAttachment])? = nil) {
        let resolvedSpace = spaceScope.space
        self.spaceScope = spaceScope
        self.space = resolvedSpace
        self.workspaceRegistry = workspaceRegistry
        self.handoffStore = handoffStore
        self.draftDefaults = draftDefaults
        self.observesHostServices = observeHostServices
        self.makeEngine = makeEngine
        self.generateTitle = generateTitle
        self.attachmentStore = attachmentStore ?? ConversationAttachmentStore(space: resolvedSpace)
        self.importAttachment = importAttachment ?? { try AttachmentService.importFile(at: $0, space: $1) }
        self.saveGeneratedImages = saveGeneratedImages ?? { try AttachmentService.storeGeneratedImages($0, space: $1) }
        // 会话服务与空间绑定：显式用解析后的空间构造，不依赖可变的 current
        self.sessionService = spaceScope.makeSessionService()
        self.goalCoordinator = spaceScope.makeGoalStore().map { GoalCoordinator(store: $0) }
        workspaceCancellable = NotificationCenter.default.publisher(for: WorkspaceRegistry.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                guard let self, change.object as? WorkspaceRegistry === self.workspaceRegistry,
                      change.userInfo?["space"] as? String == self.space.rawValue, !self.workspaces.isEmpty else { return }
                self.reloadWorkspaces()
            }
        guard observeHostServices else { return }
        // 浏览器窗体跟随：Agent 调用浏览器工具时右侧面板自动弹出浏览器页签。
        // 订阅**本空间**的浏览器服务：另一空间的 Agent 活动不会弹出这里的面板
        browserActivityCancellable = BrowserService.forSpace(resolvedSpace).$agentActiveTabId
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tabId in
                guard let self, tabId != nil, BrowserService.forSpace(resolvedSpace).followsAgent else { return }
                // 内容态：已有浏览器标签。显示态：自动打开浮层让用户看见工具活动，
                // 但不插入固定分栏——后台事件不再改变聊天区宽度。
                // 用户已主动固定时保持固定，只切换页签
                self.showBrowserPanel = true
                self.rightTab = .browser
                if self.rightPanelMode != .docked {
                    self.rightPanelMode = .floating
                }
            }
        // 守护进程后台任务全部完成 → 从库刷新（后台完成的正文/挂起卡即时可见）
        daemonFinishCancellable = NotificationCenter.default
            .publisher(for: DaemonSupervisor.daemonRunsDidFinish)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { await self?.refreshFromDatabase() }
            }
        restoreCancellable = NotificationCenter.default.publisher(for: .agroomSpaceRestored)
            .receive(on: DispatchQueue.main).sink { [weak self] notification in
                guard let self, notification.object as? String == self.space.rawValue else { return }
                Task { await self.refreshAfterRestore() }
            }
        ChatRunRegistry.shared.registerActivitySource(self)
    }

    /// 模型归属空间（按空间缓存模型；移交守护进程时指明写回哪个空间库）
    var space: AppSpace
    /// 守护进程完成通知订阅
    private var daemonFinishCancellable: AnyCancellable?
    private var restoreCancellable: AnyCancellable?
    private var workspaceCancellable: AnyCancellable?

    var hasProviderService: Bool { spaceScope.providerService != nil }

    var isComposingGoal = false
    var submittingGoalComposerSessions: Set<UUID> = []

    /// 模型侧的非本地化协议标记：告知 Agent 宿主已获得本次生成意愿，
    /// 仍需由 skill_create 的工具确认卡保护最终写入。
    static let confirmedSkillGenerationInstruction = """
        [Skill generation confirmed by the user]
        The app already asked whether to generate the requested skill, and the user confirmed. Create a reusable skill package for this request in the current conversation. Ask a concise clarification only if essential; otherwise prepare the package and call skill_create. Do not merely explain how to create it. The skill_create write confirmation policy still applies.
        """

    /// 待发送队列（每个会话独立，出队按会话绑定）
    var sendQueue = ChatSendQueue() {
        didSet { scheduleAttachmentPrune() }
    }

    // MARK: - 技能 alias 查找（参与方徽章显示 alias，无 alias 回退技术名）

    /// name → alias 缓存（TTL 失效：技能新建/改名后无需重启即生效）
    var skillAliasCache: (map: [String: String], loadedAt: Date)?
    static let skillAliasCacheTTL: TimeInterval = 60

    // MARK: - 智体显示名查找（调用智体时显示昵称，无昵称回退名称）

    /// 智体工具名 → 显示名缓存（TTL 失效：改昵称、新增或改名后无需重启即生效）
    var agentDisplayNameCache: (map: [String: String], loadedAt: Date)?
    @ObservationIgnored var loadingAgentDisplayNames = false
    static let agentDisplayNameCacheTTL: TimeInterval = 60
}
