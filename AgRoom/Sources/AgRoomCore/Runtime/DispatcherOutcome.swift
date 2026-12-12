import Foundation
import CryptoKit

// MARK: - Trace

/// 调度执行轨迹条目（每次工具调用一条）
public struct DispatcherTraceEntry: Codable, Equatable, Sendable {
    public let evidence: ToolExecutionEvidence?
    public let toolName: String
    /// 行内紧凑预览（200 字符、单行）：面板列表展示用
    public let argumentsPreview: String
    public let resultPreview: String
    /// 完整参数/结果（可选；16KB 上限）：记录详情 Sheet 展示与复制用。
    /// 可选字段兼容旧会话数据（旧数据无此字段解码后为 nil，回退展示预览）
    public let argumentsFull: String?
    public let resultFull: String?
    public let artifact: TaskArtifact?
    public let producedArtifacts: [TaskArtifact]?
    public var allArtifacts: [TaskArtifact] { producedArtifacts ?? artifact.map { [$0] } ?? [] }
    public let citations: [KnowledgeCitation]?
    public let duration: TimeInterval
    public let succeeded: Bool

    public init(
        toolName: String,
        argumentsPreview: String,
        resultPreview: String,
        argumentsFull: String? = nil,
        resultFull: String? = nil,
        artifact: TaskArtifact? = nil,
        artifacts: [TaskArtifact]? = nil,
        citations: [KnowledgeCitation]? = nil,
        duration: TimeInterval,
        succeeded: Bool,
        inferReferences: Bool = true,
        evidence: ToolExecutionEvidence? = nil
    ) {
        self.evidence = evidence
        self.toolName = toolName
        self.argumentsPreview = argumentsPreview
        self.resultPreview = resultPreview
        self.argumentsFull = argumentsFull
        self.resultFull = resultFull
        self.artifact = artifact ?? artifacts?.first ?? (inferReferences && succeeded ? TaskArtifact.from(toolName: toolName, result: resultFull ?? resultPreview) : nil)
        self.producedArtifacts = artifacts
        self.citations = citations ?? (inferReferences && succeeded && toolName == "knowledge_search" ? KnowledgeCitation.from(result: resultFull ?? resultPreview) : nil)
        self.duration = duration
        self.succeeded = succeeded
    }

    /// 详情展示用：优先全量，旧数据回退预览
    public var argumentsDisplay: String { argumentsFull ?? argumentsPreview }
    public var resultDisplay: String { resultFull ?? resultPreview }

    /// 换个工具名复制（子代理轨迹转发时加前缀用）
    public func withToolName(_ newName: String) -> DispatcherTraceEntry {
        DispatcherTraceEntry(
            toolName: newName,
            argumentsPreview: argumentsPreview,
            resultPreview: resultPreview,
            argumentsFull: argumentsFull,
            resultFull: resultFull,
            artifact: artifact,
            artifacts: producedArtifacts,
            citations: citations,
            duration: duration,
            succeeded: succeeded,
            inferReferences: false,
            evidence: evidence
        )
    }
}

// MARK: - Outcome

/// Host-readable termination cause, independent of model prose and artifact checks.
public enum DispatcherStopReason: String, Codable, Sendable {
    case modelFinished, stepLimit, noProgress, tokenBudget, toolBudget, deadline, recoveryRequired
    case executionError, cancelled, userDeclined
}

/// A model answer can accompany a partial result. The engine supplies the verdict and version IDs.
public struct DelegatedRunResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case finished, partial, failed, recoveryRequired }
    public struct Step: Codable, Equatable, Sendable {
        public let tool: String
        public let succeeded: Bool
    }
    public let childRunID: UUID
    public let agentID: UUID
    public let status: Status
    public let stopReason: DispatcherStopReason
    public let completion: TaskCompletionAssessment
    public let artifactVersionIDs: [UUID]
    public let answer: String
    public var answerTruncated: Bool? = nil
    public var recentSteps: [Step]? = nil
    public var stepCount: Int? = nil
    public var loadedSkill: String? = nil

    static func status(reason: DispatcherStopReason, completion: TaskCompletionAssessment,
                       steps: [DispatcherTraceEntry], hasVersions: Bool) -> Status {
        switch reason {
        case .recoveryRequired: return .recoveryRequired
        case .executionError, .cancelled: return hasVersions ? .partial : .failed
        case .modelFinished:
            let allFailed = !steps.isEmpty && steps.allSatisfy { !$0.succeeded }
            return completion.isIncomplete || (completion.status == .unassessed && allFailed) ? .partial : .finished
        default: return .partial
        }
    }

    /// Represent large version sets explicitly while keeping the tool message valid JSON.
    func modelText() throws -> String {
        struct Report: Encodable {
            let childRunID: UUID, agentID: UUID
            let status: Status, stopReason: DispatcherStopReason, completion: TaskCompletionAssessment
            let artifactVersionIDs: [UUID], artifactVersionCount: Int, answer: String
            let answerTruncated: Bool?
            let recentSteps: [Step]?, stepCount: Int?
        }
        return try CodingJSON.encode(Report(childRunID: childRunID, agentID: agentID, status: status,
            stopReason: stopReason, completion: completion, artifactVersionIDs: Array(artifactVersionIDs.prefix(32)),
            artifactVersionCount: artifactVersionIDs.count, answer: answer, answerTruncated: answerTruncated,
            recentSteps: recentSteps, stepCount: stepCount))
    }
}

public struct ToolExecutionEvidence: Codable, Equatable, Sendable {
    public var loadedSkill: String?
    public var teamRun: ArrangedTeamReceipt?
    public var skillAssessment: TaskCompletionAssessment?
    public var delegation: DelegatedRunResult?
    public var requiresManualRecovery: Bool?
    public var sourceReceipt: ToolSourceReceipt?
    public var savedMailDraftID: UUID?
    /// The host stopped this call before approval, journaling or execution.
    var awaitingReadSource: ToolSourceReceipt.Source?
    /// The model response hit its token limit before this tool call's arguments were complete, so it was not executed.
    var notExecutedBecauseTruncated: Bool?
}

/// Stored inside the same space-bound, atomically replaced parent checkpoint.
/// A child snapshot carries stable inner call IDs and paired results, never live approvals.
struct ChildRunCheckpoint: Codable, Sendable {
    var formatVersion: Int? = 1
    let parent: OperationJournal.Binding
    let parentSessionID: UUID?
    let parentStep: Int
    let parentCallID: String
    let parentToolName: String
    let wireToolName: String
    let wireArgumentsDigest: String
    let parentArgumentsDigest: String
    let agentID: UUID
    let childRunID: UUID
    let snapshot: EngineRunSnapshot
    let result: DelegatedRunResult?
}

/// 调度执行结果：完成，或停在需要用户确认的工具调用上
public enum DispatcherOutcome: Sendable {
    /// text：给用户的最终回答；thoughts：工具循环各轮的中间叙述（思维链，按轮次收集）
    /// tokens：本轮全部模型请求消耗的 token 总数（提示 + 补全）；
    /// inputTokens/outputTokens：输入（提示）与输出（补全）分开累计；
    /// completion：完成评估（依据实际执行回执与产物文件校验；普通聊天为 .unassessed）
    case finished(
        text: String,
        thoughts: [String],
        trace: [DispatcherTraceEntry],
        tokens: Int,
        inputTokens: Int,
        outputTokens: Int,
        completion: TaskCompletionAssessment
    )
    /// argumentsDisplay：完整参数文本（用户确认的就是将要执行的全量内容）；
    /// changePreview：写类文件工具的变更预览（dry-run diff，非写类为 nil）；
    /// requirement：确认类型/授权范围/硬确认原因/本轮授权键（UI 据此决定按钮语义）
    case needsConfirmation(
        toolName: String,
        argumentsDisplay: String,
        changePreview: FileChangePreview?,
        requirement: ConfirmationRequirement
    )
    /// 调度 Agent 以结构化表单向用户提问：GUI 渲染（按钮/单选/复选/下拉/日期），
    /// 作答经 resume(.answered) 回灌，取消经 resume(.cancelled) 回灌
    case waitingForInput(form: QuestionForm)
}
