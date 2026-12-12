import Foundation
import CryptoKit

// MARK: - Tool Suspension

/// 挂起恢复输入：确认流（批准/拒绝）、表单作答（答案 JSON）、取消作答
public enum ResumeInput: Sendable, Equatable {
    /// 确认流：approved=批准/拒绝；alwaysAllow=「本轮允许此范围」，
    /// 批准后本轮内同一「工具 + 范围」的后续调用不再询问（含子代理内的同名同范围工具）；
    /// persistRule=「始终允许 …」——把该调用的命令前缀写成持久规则（跨轮、跨重启生效）
    case approved(approved: Bool, alwaysAllow: Bool, persistRule: Bool)
    /// UI 批准绑定所展示的挂起项；旧卡片、重复提交不能批准新的队首。
    case confirmed(approvalID: UUID, approved: Bool, alwaysAllow: Bool, persistRule: Bool)
    /// 自动审核放行：仅当队首调用 ID 与资格复核通过时执行，否则退回人工确认（不执行）
    case autoApproved(callId: String, generation: UInt64? = nil, digest: String? = nil)
    /// 规则拒绝（区别于用户拒绝），保留调用身份与原因。
    case autoRejected(callId: String, reason: String)
    /// ask_user 表单作答（QuestionFormAnswer 编码后的 JSON）
    case answered(String)
    case cancelled
}

/// 工具内部挂起请求：把子流程（如子代理引擎）的确认需求透传给宿主对话的用户；
/// form 非 nil 时为结构化提问（GUI 表单作答，而非批准/拒绝）
public struct ToolSuspensionRequest: Sendable {
    public let toolName: String
    public let argumentsDisplay: String
    /// 结构化提问表单（ask_user）；普通确认为 nil
    public let form: QuestionForm?
    /// 确认需求（子流程内层工具的判定结果）：非表单挂起时透传，供 UI 呈现按钮语义
    public let requirement: ConfirmationRequirement?

    public init(
        toolName: String,
        argumentsDisplay: String,
        form: QuestionForm? = nil,
        requirement: ConfirmationRequirement? = nil
    ) {
        self.toolName = toolName
        self.argumentsDisplay = argumentsDisplay
        self.form = form
        self.requirement = requirement
    }
}

/// 工具挂起句柄：宿主引擎收到 ToolSuspensionError 后据此在用户决定后恢复子流程。
/// resume 返回 ResumeResult；next 非 nil 表示多阶段确认链（子流程再次挂起）
public struct ToolSuspension: Sendable {
    public struct ResumeResult: Sendable {
        /// 最终结果文本（next 非 nil 时只是占位说明）
        public let text: String
        public let next: ToolSuspension?
        public let delegation: DelegatedRunResult?

        public init(text: String, next: ToolSuspension? = nil, delegation: DelegatedRunResult? = nil) {
            self.text = text
            self.next = next
            self.delegation = delegation
        }
    }

    public let request: ToolSuspensionRequest
    public let resume: @Sendable (ResumeInput) async throws -> ResumeResult
    /// 只透传内层真实调用；不把外层工具整体授权。
    public let autoReviewRequest: (@Sendable () -> AutoReviewRequest?)?

    public init(
        request: ToolSuspensionRequest,
        autoReviewRequest: (@Sendable () -> AutoReviewRequest?)? = nil,
        resume: @escaping @Sendable (ResumeInput) async throws -> ResumeResult
    ) {
        self.request = request
        self.autoReviewRequest = autoReviewRequest
        self.resume = resume
    }
}

/// 工具执行中主动抛出以挂起：宿主引擎拦截后把确认转交给用户，再经 resume 恢复
public struct ToolSuspensionError: Error, Sendable {
    public let suspension: ToolSuspension

    public init(suspension: ToolSuspension) {
        self.suspension = suspension
    }
}

/// 工具“已经执行完，但命令本身失败”的结果：保留完整输出，同时让引擎把轨迹标记为失败。
/// `python_execute` / `skill_run_script` / `python_package_manage` 使用它，避免非零退出码
/// 被 UI 和模型当成成功。
public struct ToolExecutionFailure: Error, LocalizedError, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

// MARK: - Confirmation Requirement

/// 确认需求：引擎对某次工具调用的判定结果，供 UI 决定按钮语义与说明文案。
/// 只携带稳定标识（类型/范围/原因），具体三语文案由 UI 层负责，避免两侧各自判断。
public struct ConfirmationRequirement: Codable, Sendable, Equatable {
    /// 确认类型：普通确认支持「本轮允许此范围」；硬确认逐次必问
    public enum Kind: String, Codable, Sendable {
        case normal
        case hard
    }

    /// 授权范围：决定「本轮允许…」按钮文案与授权键粒度
    public enum Scope: String, Codable, Sendable {
        /// 同名工具（无更细粒度）
        case tool
        /// Shell 脚本（脚本 + 工作目录 + 空间 + 会话工作区）
        case script
        /// 浏览器站点（host）
        case domain
        /// 文件写入工作区
        case fileArea
    }

    /// 硬确认原因（稳定标识，UI 负责本地化展示）
    public enum HardReason: String, Codable, Sendable {
        /// 无头上下文（守护进程）逐次确认
        case headlessContext
        /// Shell 高风险命令
        case highRiskCommand
        case directoryWrite
        /// 不能在已授权范围内证明只读；不代表程序一定会改文件。
        case readOnlyUnverified
        case outputOverwrite
        case outputAppend
        /// 显式宿主执行：不受 App Sandbox 保护，不能记住或复用批准。
        case hostExecution
        /// 浏览器页面写脚本
        case pageMutationScript
        case arbitraryScript
        /// Browser submission or a page handler whose effects cannot be proven by the host.
        case browserAction
        case desktopInteraction
        /// 不可逆操作（删除 / 覆盖）
        case irreversible
        case unspecified

        /// Stable audit category, also used to avoid repeating the same reason on the card.
        public var manualReviewCode: String {
            switch self {
            case .hostExecution: "host_execution"
            case .desktopInteraction: "desktop_interaction"
            case .directoryWrite: "directory_write"
            case .readOnlyUnverified: "unverified_shell"
            case .outputOverwrite: "output_overwrite"
            case .outputAppend: "output_append"
            case .highRiskCommand: "high_risk_command"
            case .irreversible: "irreversible"
            default: "hard_confirmation"
            }
        }
    }

    /// 授权有效期选项：确认卡按该顺序展示互斥选择。
    public enum ApprovalDuration: String, Codable, Sendable, CaseIterable {
        /// 仅这一次
        case once
        /// 本轮相同执行
        case round
        /// 记住这条精确命令（持久规则）
        case persistent
    }

    public let kind: Kind
    public let scope: Scope
    /// 硬确认原因；普通确认为 nil
    public let hardReason: HardReason?
    /// 「本轮允许此范围」将写入的授权键；硬确认或不可授权时为 nil
    public let roundKey: String?
    /// 「始终允许 …」按钮候选（展示用命令前缀标签，如 ["git status"]）；
    /// nil / 空 = 该调用不出持久授权按钮（硬确认恒为 nil）
    public let persistentRuleCandidates: [String]?
    /// 自动审核保留人工确认的原因；可选以兼容旧快照。
    public let autoReviewReason: String?
    /// 可信执行摘要（资源范围、执行档与能力）；旧快照或未接入工具为 nil。
    public let presentation: ToolApprovalPresentation?

    public init(
        kind: Kind,
        scope: Scope,
        hardReason: HardReason? = nil,
        roundKey: String? = nil,
        persistentRuleCandidates: [String]? = nil,
        autoReviewReason: String? = nil,
        presentation: ToolApprovalPresentation? = nil
    ) {
        self.kind = kind
        self.scope = scope
        self.hardReason = hardReason
        self.roundKey = roundKey
        self.persistentRuleCandidates = persistentRuleCandidates
        self.autoReviewReason = autoReviewReason
        self.presentation = presentation
    }

    public func withAutoReviewReason(_ reason: String?) -> Self {
        Self(kind: kind, scope: scope, hardReason: hardReason, roundKey: roundKey,
             persistentRuleCandidates: persistentRuleCandidates, autoReviewReason: reason,
             presentation: presentation)
    }

    public func withPresentation(_ presentation: ToolApprovalPresentation?) -> Self {
        Self(kind: kind, scope: scope, hardReason: hardReason, roundKey: roundKey,
             persistentRuleCandidates: persistentRuleCandidates, autoReviewReason: autoReviewReason,
             presentation: presentation)
    }

    /// 当前调用可展示的授权有效期；硬确认恒为仅一次。
    public var availableApprovalDurations: [ApprovalDuration] {
        guard kind != .hard else { return [.once] }
        var durations: [ApprovalDuration] = [.once]
        if roundKey != nil { durations.append(.round) }
        if let persistentRuleCandidates, !persistentRuleCandidates.isEmpty {
            durations.append(.persistent)
        }
        return durations
    }
}

// MARK: - Round Authorization Store

/// 一轮运行内的授权记录（「工具 + 范围」键集合）。
/// 宿主引擎与子代理引擎共享同一实例：同一轮内的授权对子代理同样生效；
/// 授权归属发起该轮任务的引擎，任务结束（引擎释放）即失效，不跨轮、不跨重启静默生效。
public final class RoundAuthorizationStore: @unchecked Sendable {
    private let lock = NSLock()
    private var keys: Set<String>

    public init(_ keys: Set<String> = []) {
        self.keys = keys
    }

    public var all: Set<String> { lock.withLock { keys } }

    public func contains(_ key: String) -> Bool { lock.withLock { keys.contains(key) } }

    public func insert(_ key: String) { lock.withLock { _ = keys.insert(key) } }

    public func formUnion(_ newKeys: Set<String>) { lock.withLock { keys.formUnion(newKeys) } }

    public func replace(with newKeys: Set<String>) { lock.withLock { keys = newKeys } }
}

// MARK: - Dispatcher Tool Protocol

/// 调度 Agent 可调用工具的统一协议
public protocol DispatcherTool: Sendable {
    var definition: ToolDefinition { get }
    /// Bounded structured readers can preserve complete continuation receipts beyond the legacy cap.
    /// The engine still enforces a hard ceiling; implementations must fit their response inside it.
    func modelResultCharacterLimit(argumentsJSON: String) -> Int
    /// 无副作用的前置校验。只可拒绝无效参数；不得创建执行环境、联网或授予权限。
    /// 引擎在确认前和执行前调用，执行器仍须自行复核其执行计划。
    func validateArguments(argumentsJSON: String) throws
    /// 破坏性/写外部状态的操作必须为 true：执行前向用户展示计划并请求确认
    var requiresConfirmation: Bool { get }
    /// 按参数动态判定是否需要确认（默认沿用静态属性；如 SQL 读免确认/写需确认）
    /// 必须是协议要求才能在 existential 调用上动态派发（否则实现会被扩展默认值遮蔽）
    func requiresConfirmation(argumentsJSON: String) -> Bool
    /// 即使权限模式允许读取，也保留工具声明的人工确认与有限本轮授权。
    func requiresReadConfirmation(argumentsJSON: String) -> Bool
    /// 硬确认优先于所有授权池，必须逐次由用户批准。
    func requiresHardConfirmation(argumentsJSON: String) -> Bool
    /// 审批路由：明确声明该调用只能人工、可由确定性规则批准，还是可交给模型审核。
    /// 默认 `.manualOnly`；新增工具必须显式接入。
    /// 必须是协议要求才能在 existential 调用上动态派发（同 `requiresConfirmation`）
    func approvalRoute(argumentsJSON: String) -> ApprovalRoute
    /// 宿主核验过的审核证据（脚本正文、依赖摘要、执行档等）。
    /// 只能由可信宿主代码生成；执行 Agent 的自述不能作为授权证据。
    func autoReviewEvidence(argumentsJSON: String) -> [String: String]
    /// 权限能力分类（模式判定用）。默认从副作用分类推导：只读 → `.readOnly`，
    /// 其余 → `.externalEffect`（只读模式因此默认拒绝未声明的写类工具）。
    var permissionClass: PermissionClass { get }
    /// 按实际参数给出能力分类（如 SQL 读/写、Shell 只读脚本/任意脚本）。
    /// 必须是协议要求才能动态派发；默认沿用静态分类。
    func permissionClass(argumentsJSON: String) -> PermissionClass
    /// 本次调用实际会写入的绝对路径（只声明会产生用户可见写入的参数）。
    /// 文件范围校验以这个声明为准；不再按工具名维护全局参数白名单。
    /// 空数组 = 该调用不写文件（读操作、外部副作用或非文件工具）。
    func writeTargets(argumentsJSON: String) -> [String]
    /// Files a mutation will copy from the task read scope.
    func readTargets(argumentsJSON: String) -> [String]
    /// 工具执行成功后是否应结束本轮工具循环。默认 false；
    /// 结构化结果提交等“已经完成出口”的工具用它由引擎强制收口，而不是只靠提示词。
    func shouldEndTurnAfterExecution(argumentsJSON: String) -> Bool
    /// 授权范围：普通确认「本轮允许…」的粒度（默认按同名工具）
    var confirmationScope: ConfirmationRequirement.Scope { get }
    /// 「本轮允许此范围」写入的授权键：默认不支持，工具必须显式声明安全范围；
    /// 返回 nil 表示该调用不支持本轮授权
    func roundAuthorizationKey(argumentsJSON: String) -> String?
    /// 一次执行也需绑定身份；不代表可以复用授权。
    func executionAuthorizationKey(argumentsJSON: String) -> String?
    /// 持久规则覆盖判定：命中则免确认（跨轮、跨重启，见 `ShellApprovalRuleStore`）。
    /// 默认 false——只有声明了规则库的工具参与
    func isCoveredByPersistentRule(argumentsJSON: String) -> Bool
    /// 「始终允许 …」候选（展示用命令前缀标签）；nil / 空 = 不出持久授权按钮
    func persistentApprovalCandidates(argumentsJSON: String) -> [String]?
    /// 把该调用写成持久规则；返回是否落盘成功
    func persistApprovalRule(argumentsJSON: String) -> Bool
    /// 硬确认原因（稳定标识，UI 本地化展示）
    func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason
    /// 可信执行摘要：由工具按实际参数给出确认卡所需的资源范围与能力。
    /// 默认 nil（旧工具回退到现有摘要）；UI 不得从模型自然语言推导权限。
    func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation?
    /// 副作用分类：决定退出移交 / 守护进程恢复时能否重放。
    /// 保守默认「非幂等写」——未声明的工具不会被自动重放；只读工具应显式声明为 .readOnly
    var sideEffectClass: ToolSideEffectClass { get }
    /// 同一工具可按本次参数区分读写；未知参数必须回退到保守分类。
    func sideEffectClass(argumentsJSON: String) -> ToolSideEffectClass
    func execute(argumentsJSON: String) async throws -> String
    /// 执行器再次核验审批时捕获的身份；带异步准备步骤的工具须在准备后继续核验。
    func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String
    /// 调度器冻结写 intent 判定时的副作用级别；动态分类工具在实际执行时
    /// 必须拒绝从冻结的只读级别升级为写入。
    func execute(argumentsJSON: String, authorizationKey: String?, permittedSideEffectClass: ToolSideEffectClass) async throws -> String
}

extension DispatcherTool {
    public func validateArguments(argumentsJSON: String) throws {}
    public func modelResultCharacterLimit(argumentsJSON: String) -> Int { 6000 }

    public func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        if let authorizationKey, executionAuthorizationKey(argumentsJSON: argumentsJSON) != authorizationKey {
            throw ToolExecutionFailure(message: "The approved operation changed. Nothing was executed; request a fresh approval.")
        }
        return try await execute(argumentsJSON: argumentsJSON)
    }
    public func execute(argumentsJSON: String, authorizationKey: String?, permittedSideEffectClass: ToolSideEffectClass) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: authorizationKey)
    }
    public func requiresConfirmation(argumentsJSON: String) -> Bool {
        requiresConfirmation
    }

    public func requiresReadConfirmation(argumentsJSON: String) -> Bool { false }
    public func requiresHardConfirmation(argumentsJSON: String) -> Bool { false }

    public func approvalRoute(argumentsJSON: String) -> ApprovalRoute { .manualOnly }

    public func autoReviewEvidence(argumentsJSON: String) -> [String: String] { [:] }

    public var permissionClass: PermissionClass {
        sideEffectClass == .readOnly ? .readOnly : .externalEffect
    }

    public func permissionClass(argumentsJSON: String) -> PermissionClass {
        permissionClass
    }

    public func writeTargets(argumentsJSON: String) -> [String] { [] }
    public func readTargets(argumentsJSON: String) -> [String] { [] }

    public func shouldEndTurnAfterExecution(argumentsJSON: String) -> Bool { false }

    public var confirmationScope: ConfirmationRequirement.Scope { .tool }

    public func roundAuthorizationKey(argumentsJSON: String) -> String? { nil }
    public func executionAuthorizationKey(argumentsJSON: String) -> String? {
        roundAuthorizationKey(argumentsJSON: argumentsJSON)
    }

    public func isCoveredByPersistentRule(argumentsJSON: String) -> Bool { false }

    public func persistentApprovalCandidates(argumentsJSON: String) -> [String]? { nil }

    public func persistApprovalRule(argumentsJSON: String) -> Bool { false }

    public func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason {
        .unspecified
    }

    public func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? { nil }

    public var sideEffectClass: ToolSideEffectClass { .nonIdempotentWrite }

    public func sideEffectClass(argumentsJSON: String) -> ToolSideEffectClass {
        sideEffectClass
    }
}
