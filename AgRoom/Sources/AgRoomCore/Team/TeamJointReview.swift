import CryptoKit
import Foundation

// MARK: - Mechanical Issue Ledger & Mutual Sign-off Models

/// A structured issue submitted by a reviewer or updated by a reviser/rechecker via `team_submit_result`.
public struct TeamReviewIssueDraft: Codable, Sendable, Equatable {
    public let id: String
    public let severity: TeamReviewIssue.Severity
    public let location: String?
    public let description: String
    public let status: TeamReviewIssue.Status
    public let resolutionNote: String?
    public let targetDigest: String?
    /// Optional owner tag for triage: e.g. `reviewer` (resolvable within team) vs `author` / `user` (requires escalation).
    public let decisionOwner: String?
    /// Optional canonical issue ID when this entry is consolidated as a duplicate during cross-review.
    public let duplicateOf: String?

    public init(
        id: String,
        severity: TeamReviewIssue.Severity,
        location: String? = nil,
        description: String,
        status: TeamReviewIssue.Status = .open,
        resolutionNote: String? = nil,
        targetDigest: String? = nil,
        decisionOwner: String? = nil,
        duplicateOf: String? = nil
    ) {
        self.id = id
        self.severity = severity
        self.location = location
        self.description = description
        self.status = status
        self.resolutionNote = resolutionNote
        self.targetDigest = targetDigest
        self.decisionOwner = decisionOwner
        self.duplicateOf = duplicateOf
    }
}

/// Host-tracked mechanical issue ledger entry. Preserves who raised the issue, its current
/// disposition, and which stage updated it.
public struct TeamReviewIssue: Codable, Sendable, Equatable, Identifiable {
    public enum Severity: String, Codable, Sendable, Equatable {
        case blocking
        case major
        case minor
        case nit
    }

    public enum Status: String, Codable, Sendable, Equatable {
        case open
        case resolved
        case disputed
        case wontFix
    }

    public let id: String
    public var severity: Severity
    public var location: String?
    public var description: String
    public var status: Status
    public let raisedBySubtaskID: UUID
    public let raisedBy: String
    public var updatedBySubtaskID: UUID?
    public var updatedBy: String?
    public var resolutionNote: String?
    public var targetDigest: String?
    public var decisionOwner: String?
    public var duplicateOf: String?

    public init(
        id: String,
        severity: Severity,
        location: String? = nil,
        description: String,
        status: Status = .open,
        raisedBySubtaskID: UUID,
        raisedBy: String,
        updatedBySubtaskID: UUID? = nil,
        updatedBy: String? = nil,
        resolutionNote: String? = nil,
        targetDigest: String? = nil,
        decisionOwner: String? = nil,
        duplicateOf: String? = nil
    ) {
        self.id = id
        self.severity = severity
        self.location = location
        self.description = description
        self.status = status
        self.raisedBySubtaskID = raisedBySubtaskID
        self.raisedBy = raisedBy
        self.updatedBySubtaskID = updatedBySubtaskID
        self.updatedBy = updatedBy
        self.resolutionNote = resolutionNote
        self.targetDigest = targetDigest
        self.decisionOwner = decisionOwner
        self.duplicateOf = duplicateOf
    }
}

/// Structured sign-off submitted by a reviewer via `team_submit_result`, pinned to a specific
/// deliverable or source SHA-256 version.
public struct TeamReviewSignoffDraft: Codable, Sendable, Equatable {
    public let targetDigest: String
    public let decision: TeamReviewSignoff.Decision
    public let resolvedIssueIDs: [String]
    public let openIssueIDs: [String]
    public let rationale: String

    public init(
        targetDigest: String,
        decision: TeamReviewSignoff.Decision,
        resolvedIssueIDs: [String] = [],
        openIssueIDs: [String] = [],
        rationale: String
    ) {
        self.targetDigest = targetDigest
        self.decision = decision
        self.resolvedIssueIDs = resolvedIssueIDs
        self.openIssueIDs = openIssueIDs
        self.rationale = rationale
    }
}

/// Host-recorded reviewer sign-off bound to the actual stage and assigned agent identity.
public struct TeamReviewSignoff: Codable, Sendable, Equatable {
    public enum Decision: String, Codable, Sendable, Equatable {
        case approved
        case changesRequested
        case blocked
    }

    public let subtaskID: UUID
    public let reviewer: String
    public let reviewerAgentID: UUID?
    public let targetDigest: String
    public let decision: Decision
    public let resolvedIssueIDs: [String]
    public let openIssueIDs: [String]
    public let rationale: String

    public init(
        subtaskID: UUID,
        reviewer: String,
        reviewerAgentID: UUID? = nil,
        targetDigest: String,
        decision: Decision,
        resolvedIssueIDs: [String] = [],
        openIssueIDs: [String] = [],
        rationale: String
    ) {
        self.subtaskID = subtaskID
        self.reviewer = reviewer
        self.reviewerAgentID = reviewerAgentID
        self.targetDigest = targetDigest
        self.decision = decision
        self.resolvedIssueIDs = resolvedIssueIDs
        self.openIssueIDs = openIssueIDs
        self.rationale = rationale
    }
}

/// Dedicated mechanical consensus state computed deterministically by the host.
public enum TeamConsensusStatus: String, Codable, Sendable, Equatable {
    /// All required reviewers approved the exact same deliverable/source version with zero unresolved issues.
    case reached
    /// Reviewers submitted sign-offs, but changes were requested or open/disputed issues remain.
    case disputed
    /// Required sign-offs are missing, target versions disagree, or target digests are unverified.
    case incomplete
    /// One or more required review stages were blocked or could not complete.
    case blocked
}

/// Complete mechanical consensus report attached to `TeamTaskReport`.
public struct TeamConsensusReport: Codable, Sendable, Equatable {
    public let status: TeamConsensusStatus
    public let targetDigest: String?
    public let issues: [TeamReviewIssue]
    public let signoffs: [TeamReviewSignoff]
    public let blockingIssues: [String]

    public init(
        status: TeamConsensusStatus,
        targetDigest: String?,
        issues: [TeamReviewIssue],
        signoffs: [TeamReviewSignoff],
        blockingIssues: [String]
    ) {
        self.status = status
        self.targetDigest = targetDigest
        self.issues = issues
        self.signoffs = signoffs
        self.blockingIssues = blockingIssues
    }
}

// MARK: - Mechanical Issue Ledger

/// Deterministic, order-preserving issue ledger maintained by `TeamCoordinator`.
struct TeamIssueLedger: Sendable {
    private var orderedIDs: [String] = []
    private var entries: [String: TeamReviewIssue] = [:]

    var issues: [TeamReviewIssue] {
        orderedIDs.compactMap { entries[$0] }
    }

    var isEmpty: Bool { orderedIDs.isEmpty }

    mutating func merge(drafts: [TeamReviewIssueDraft], subtaskID: UUID, producer: String) {
        for draft in drafts {
            let key = draft.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            let normalizedDuplicate = draft.duplicateOf?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveDuplicate = (normalizedDuplicate?.isEmpty ?? true) ? nil : normalizedDuplicate
            let normalizedOwner = draft.decisionOwner?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveOwner = (normalizedOwner?.isEmpty ?? true) ? nil : normalizedOwner
            if var existing = entries[key] {
                existing.status = effectiveDuplicate != nil && draft.status == .open ? .wontFix : draft.status
                existing.severity = draft.severity
                if let location = draft.location, !location.isEmpty {
                    existing.location = location
                }
                if !draft.description.isEmpty {
                    existing.description = draft.description
                }
                if let note = draft.resolutionNote, !note.isEmpty {
                    existing.resolutionNote = note
                }
                if let digest = draft.targetDigest, !digest.isEmpty {
                    existing.targetDigest = digest.lowercased()
                }
                if let effectiveOwner {
                    existing.decisionOwner = effectiveOwner
                }
                if let effectiveDuplicate {
                    existing.duplicateOf = effectiveDuplicate
                }
                existing.updatedBySubtaskID = subtaskID
                existing.updatedBy = producer
                entries[key] = existing
            } else {
                orderedIDs.append(key)
                entries[key] = TeamReviewIssue(
                    id: key,
                    severity: draft.severity,
                    location: draft.location,
                    description: draft.description,
                    status: effectiveDuplicate != nil && draft.status == .open ? .wontFix : draft.status,
                    raisedBySubtaskID: subtaskID,
                    raisedBy: producer,
                    resolutionNote: draft.resolutionNote,
                    targetDigest: draft.targetDigest?.lowercased(),
                    decisionOwner: effectiveOwner,
                    duplicateOf: effectiveDuplicate
                )
            }
        }
    }
}

// MARK: - Deterministic Consensus Evaluator

/// Computes `TeamConsensusReport` mechanically from ledger entries, sign-offs, and artifact/source digests.
/// Never relies on prose claims of agreement.
enum TeamConsensusEvaluator {
    static func evaluate(
        plan: TeamPlan,
        artifacts: [TeamArtifact],
        subtasks: [TeamSubtaskReport],
        ledger: [TeamReviewIssue],
        signoffs: [TeamReviewSignoff]
    ) -> TeamConsensusReport? {
        let sinkIDs = plan.deliverableSubtaskIDs
        let sinkReviewers = plan.subtasks.filter { sinkIDs.contains($0.id) && $0.role == .reviewer }
        let requiresConsensus = plan.requireConsensus == true
        let hasJointReviewActivity = requiresConsensus || !ledger.isEmpty || !signoffs.isEmpty || sinkReviewers.count >= 2
        guard hasJointReviewActivity else { return nil }

        // Determine which stages are required to submit final sign-offs.
        let requiredSignoffStages: [TeamSubtask]
        if !sinkReviewers.isEmpty {
            requiredSignoffStages = sinkReviewers
        } else {
            let allReviewers = plan.subtasks.filter { $0.role == .reviewer }
            requiredSignoffStages = allReviewers.isEmpty
                ? plan.subtasks.filter { sinkIDs.contains($0.id) }
                : allReviewers
        }

        let reportsByID = Dictionary(subtasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let signoffsBySubtaskID = Dictionary(signoffs.map { ($0.subtaskID, $0) }, uniquingKeysWith: { _, latest in latest })

        // Collect all valid SHA-256 digests representing the final reviewable version:
        // 1. Direct upstream non-reviewer artifacts of the final reviewer stages (e.g. Revision stage)
        // 2. Or prepared source file SHA-256s if reviewing source documents directly without a revision stage.
        let directUpstreamIDs = Set(requiredSignoffStages.flatMap(\.dependsOn))
        let upstreamArtifacts = artifacts.filter { directUpstreamIDs.contains($0.subtaskID) }
        var validDigests = Set<String>()
        for artifact in upstreamArtifacts {
            let digest = (artifact.contentDigest ?? Self.sha256(artifact.content)).lowercased()
            validDigests.insert(digest)
        }
        if validDigests.isEmpty {
            for source in plan.subtasks.flatMap({ $0.preparedInputs ?? [] }) {
                validDigests.insert(source.sha256.lowercased())
            }
        }

        var blockingReasons: [String] = []
        var anyBlocked = false
        var anyDisputed = false
        var anyIncomplete = false
        var agreedDigests = Set<String>()

        for stage in requiredSignoffStages {
            let report = reportsByID[stage.id]
            let signoff = signoffsBySubtaskID[stage.id]
            if report?.outcome != .succeeded {
                anyBlocked = true
                if let signoff, signoff.decision == .blocked {
                    blockingReasons.append("Reviewer '\(signoff.reviewer)' blocked ('\(stage.title)'): \(signoff.rationale)")
                } else {
                    blockingReasons.append("Reviewer stage '\(stage.title)' did not succeed (outcome: \(report?.outcome.rawValue ?? "missing")).")
                }
                continue
            }
            guard let signoff else {
                anyIncomplete = true
                blockingReasons.append("Reviewer stage '\(stage.title)' did not submit a structured sign-off.")
                continue
            }
            let normalizedDigest = signoff.targetDigest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !Self.isValidSHA256(normalizedDigest) || (!validDigests.isEmpty && !validDigests.contains(normalizedDigest)) {
                anyIncomplete = true
                blockingReasons.append("Reviewer '\(signoff.reviewer)' signed off against an invalid, unrecognized, or stale target digest '\(signoff.targetDigest)'.")
            } else {
                agreedDigests.insert(normalizedDigest)
            }
            switch signoff.decision {
            case .approved:
                if !signoff.openIssueIDs.isEmpty {
                    anyDisputed = true
                    blockingReasons.append("Reviewer '\(signoff.reviewer)' approved while still listing open issues: \(signoff.openIssueIDs.joined(separator: ", ")).")
                }
            case .changesRequested:
                anyDisputed = true
                blockingReasons.append("Reviewer '\(signoff.reviewer)' requested changes: \(signoff.rationale)")
            case .blocked:
                anyBlocked = true
                blockingReasons.append("Reviewer '\(signoff.reviewer)' reported blocked: \(signoff.rationale)")
            }
        }

        if agreedDigests.count > 1 {
            anyIncomplete = true
            blockingReasons.append("Reviewers did not sign off on the exact same deliverable version (\(agreedDigests.count) distinct digests observed).")
        }

        // Check mechanical issue ledger: all non-duplicate open or disputed issues block consensus.
        let unresolvedIssues = ledger.filter { ($0.status == .open || $0.status == .disputed) && $0.duplicateOf == nil }
        for issue in unresolvedIssues {
            anyDisputed = true
            let loc = issue.location.map { " [\($0)]" } ?? ""
            let owner = issue.decisionOwner.map { " [owner: \($0)]" } ?? ""
            blockingReasons.append("Issue \(issue.id)\(loc)\(owner) (\(issue.severity.rawValue)) remains \(issue.status.rawValue): \(issue.description)")
        }

        // Also ensure any openIssueIDs referenced by signoffs that aren't resolved in the ledger are flagged.
        let resolvedIDs = Set(ledger.filter { $0.status == .resolved || $0.status == .wontFix || $0.duplicateOf != nil }.map(\.id))
        for signoff in signoffs {
            for openID in signoff.openIssueIDs where !resolvedIDs.contains(openID) {
                anyDisputed = true
            }
        }

        let status: TeamConsensusStatus
        if anyBlocked {
            status = .blocked
        } else if anyIncomplete {
            status = .incomplete
        } else if anyDisputed {
            status = .disputed
        } else if requiredSignoffStages.isEmpty {
            status = .incomplete
            blockingReasons.append("No reviewer stages were configured to establish consensus.")
        } else {
            status = .reached
        }

        var seenReasons = Set<String>()
        let uniqueBlockingReasons = blockingReasons.filter { seenReasons.insert($0).inserted }

        return TeamConsensusReport(
            status: status,
            targetDigest: agreedDigests.count == 1 ? agreedDigests.first : nil,
            issues: ledger,
            signoffs: signoffs,
            blockingIssues: uniqueBlockingReasons
        )
    }

    static func isValidSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 102)
        }
    }

    private static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
