import CryptoKit
import Foundation

public struct ScheduledTaskBudget: Codable, Sendable, Equatable {
    public var maxTokens: Int
    public var maxToolCalls: Int
    public var seconds: Int
    public var maxOutputTokens: Int
    public var maxSteps: Int

    public init(
        maxTokens: Int = 100_000,
        maxToolCalls: Int = 64,
        seconds: Int = ScheduledCapabilityProfile.defaultWallClockSeconds,
        maxOutputTokens: Int = ScheduledCapabilityProfile.defaultMaxOutputTokens,
        maxSteps: Int = ScheduledCapabilityProfile.defaultMaxSteps
    ) {
        self.maxTokens = maxTokens
        self.maxToolCalls = maxToolCalls
        self.seconds = seconds
        self.maxOutputTokens = maxOutputTokens
        self.maxSteps = maxSteps
    }

    private enum CodingKeys: String, CodingKey {
        case maxTokens, maxToolCalls, seconds, maxOutputTokens, maxSteps
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.maxTokens = try container.decode(Int.self, forKey: .maxTokens)
        self.maxToolCalls = try container.decode(Int.self, forKey: .maxToolCalls)
        self.seconds = try container.decode(Int.self, forKey: .seconds)
        self.maxOutputTokens = try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
            ?? ScheduledCapabilityProfile.defaultMaxOutputTokens
        self.maxSteps = try container.decodeIfPresent(Int.self, forKey: .maxSteps)
            ?? ScheduledCapabilityProfile.defaultMaxSteps
    }

    public var isValid: Bool {
        (1_000...500_000).contains(maxTokens)
            && (1...128).contains(maxToolCalls)
            && (1...Int(ScheduledCapabilityProfile.wallClockSeconds)).contains(seconds)
            && (256...ScheduledCapabilityProfile.maxOutputTokens).contains(maxOutputTokens)
            && (2...ScheduledCapabilityProfile.maxSteps).contains(maxSteps)
    }

    public func checkpoint(now: Date) -> ExecutionBudgetCheckpoint {
        .init(maxTokens: maxTokens, maxToolCalls: maxToolCalls, spentTokens: 0, toolCalls: 0,
            deadline: now.addingTimeInterval(Double(seconds)))
    }
}

public struct ScheduledTaskOptions: Codable, Sendable, Equatable {
    public var budget: ScheduledTaskBudget
    public var notifyOnlyOnChange: Bool {
        didSet { if oldValue != notifyOnlyOnChange { comparisonRevision = UUID() } }
    }
    public var comparisonInstructions: String
    public var comparisonRevision: UUID?
    /// 执行智体 ID；nil 表示使用空间默认调度员。
    public var agentID: UUID?
    /// 任务级模型供应商覆盖；nil 表示自动跟随（已选智体的绑定模型 → 全局默认模型）。
    public var providerID: UUID?
    /// 任务级模型名覆盖（仅在 providerID 非空时生效；空值则使用该供应商默认模型）。
    public var modelName: String?

    public init(
        budget: ScheduledTaskBudget = .init(),
        notifyOnlyOnChange: Bool = false,
        comparisonInstructions: String = "",
        comparisonRevision: UUID? = nil,
        agentID: UUID? = nil,
        providerID: UUID? = nil,
        modelName: String? = nil
    ) {
        self.budget = budget
        self.notifyOnlyOnChange = notifyOnlyOnChange
        self.comparisonInstructions = comparisonInstructions
        self.comparisonRevision = comparisonRevision ?? (notifyOnlyOnChange ? UUID() : nil)
        self.agentID = agentID
        self.providerID = providerID
        let trimmedModel = modelName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelName = (providerID != nil && trimmedModel?.isEmpty == false) ? trimmedModel : nil
    }

    public var isValid: Bool {
        let modelLengthOK = (modelName?.count ?? 0) <= 200
        return budget.isValid && comparisonInstructions.count <= 2_000 && modelLengthOK &&
            (!notifyOnlyOnChange || !comparisonInstructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

public enum ScheduledComparisonState: String, Codable, Sendable { case baseline, unchanged, changed, unavailable }

public enum ScheduledSuccessCondition: String, Codable, Sendable { case always, attention }

/// Submission is a system receipt, never proof that the user saw a banner.
public enum ScheduledNotificationState: String, Codable, Sendable {
    case pending, submitting, submitted, notNeeded, policyDisabled, categoryDisabled
    case foregroundSuppressed, permissionDenied, failed

    public var canRetry: Bool {
        switch self {
        case .pending, .categoryDisabled, .permissionDenied, .failed: true
        default: false
        }
    }
}

public struct ScheduledAttentionAssessment: Codable, Sendable, Equatable {
    public enum Severity: String, Codable, Sendable { case critical, attention, info }
    public struct Item: Codable, Sendable, Equatable {
        public let severity: Severity
        public let summary: String
        public let evidence: String
    }
    public let items: [Item]
    public var needsAttention: Bool { items.contains { $0.severity != .info } }
    public var criticalCount: Int { items.filter { $0.severity == .critical }.count }
    public var attentionCount: Int { items.filter { $0.severity == .attention }.count }

    public static func parse(_ text: String) throws -> (assessment: Self, result: String) {
        struct Output: Decodable { let result: String; let items: [Item] }
        guard text.utf8.count <= 512 * 1024,
              let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              Set(object.keys) == ["result", "items"],
              let rows = object["items"] as? [[String: Any]], rows.count <= 100,
              rows.allSatisfy({ Set($0.keys) == ["severity", "summary", "evidence"] }) else {
            throw ScheduledExperienceError.invalidAttention
        }
        let output = try JSONDecoder().decode(Output.self, from: Data(text.utf8))
        guard !output.result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              output.result.utf8.count <= ScheduledCapabilityProfile.outputTextLimit,
              output.items.allSatisfy({
                  !$0.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.summary.count <= 1_000 &&
                  !$0.evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.evidence.count <= 2_000
              }) else { throw ScheduledExperienceError.invalidAttention }
        return (Self(items: output.items), output.result)
    }
}

/// Facts captured for this execution, independent of later edits to its task.
public struct ScheduledRunExperience: Codable, Sendable, Equatable {
    public var budget: ScheduledTaskBudget
    public var usageKnown = false
    public var budgetSpentTokens: Int?
    public var providerID: UUID?
    public var model: String?
    public var agentID: UUID?
    public var agentName: String?
    public var outputTruncated = false
    public var definitionFingerprint: String?
    public var comparisonValue: String?
    public var comparisonState: ScheduledComparisonState?
    public var baselineRunID: UUID?
    public var attentionAssessment: ScheduledAttentionAssessment?
    public var notificationState: ScheduledNotificationState?
    public init(budget: ScheduledTaskBudget) { self.budget = budget }
}

extension ScheduledTask {
    public var effectiveOptions: ScheduledTaskOptions { options ?? .init() }
    public var usesAttentionNotifications: Bool { notificationPolicy.successCondition == .attention }
    public var hasNotificationCapabilityConflict: Bool {
        // Warn about legacy tool-based instructions; never infer authorization from prose.
        prompt.range(of: "notify_user", options: .caseInsensitive) != nil && !usesAttentionNotifications
    }
    public var comparisonFingerprint: String {
        // A changed definition starts a fresh baseline. Run state and budget do
        // not change the meaning of an observation.
        struct Definition: Encodable {
            let prompt: String
            let profile: String
            let schedule: ScheduledTaskSchedule
            let comparison: String
            let revision: UUID?
            let agentID: UUID?
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let value = Definition(prompt: prompt, profile: profileVersion, schedule: schedule,
            comparison: effectiveOptions.comparisonInstructions, revision: effectiveOptions.comparisonRevision,
            agentID: effectiveOptions.agentID)
        return SHA256.hash(data: (try? encoder.encode(value)) ?? Data()).map { String(format: "%02x", $0) }.joined()
    }
}

public enum ScheduledComparison {
    public struct Observation: Codable, Sendable, Equatable {
        public let comparison_value: String
        public let result: String
    }
    /// Only an explicit, bounded observation is comparable. Free prose, missing
    /// fields and truncated JSON never silently become a changed observation.
    public static func parse(_ text: String) throws -> Observation {
        guard text.utf8.count <= 512 * 1024 else { throw ScheduledExperienceError.invalidComparison }
        let value = try StructuredModelOutput.decode(Observation.self, from: text)
        guard !value.comparison_value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.comparison_value.count <= 4_096, !value.result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScheduledExperienceError.invalidComparison
        }
        return value
    }
    public static func canonical(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }
    public static func shouldNotify(_ run: ScheduledRun) -> Bool {
        run.status == .succeeded && (run.experience?.comparisonState == nil || run.experience?.comparisonState == .changed)
    }
}

public enum ScheduledExperienceError: String, Error, Sendable {
    case invalidDraft, invalidComparison, invalidAttention, missing, changed, resultSaveFailed
}

public enum ScheduledExecutionError: Error, LocalizedError, Sendable, Equatable {
    case agentUnavailable
    case providerUnavailable

    public var code: String {
        switch self {
        case .agentUnavailable: return "agent_unavailable"
        case .providerUnavailable: return "provider_unavailable"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .agentUnavailable:
            return "The selected agent is disabled or no longer exists in this space."
        case .providerUnavailable:
            return "The selected model provider is disabled or no longer exists."
        }
    }
}
