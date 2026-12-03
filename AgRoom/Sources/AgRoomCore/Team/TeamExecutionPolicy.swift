import Foundation

public struct TeamAutomationPolicy: Codable, Sendable, Equatable {
    public var maxRevisionRounds: Int
    public init(maxRevisionRounds: Int = 0) { self.maxRevisionRounds = maxRevisionRounds }
}

public struct TeamBranchCondition: Codable, Sendable, Equatable {
    public let subtaskID: UUID
    public let artifactTitle: String
    public let jsonPointer: String
    public let equalsJSON: String

    public init(subtaskID: UUID, artifactTitle: String, jsonPointer: String, equalsJSON: String) {
        self.subtaskID = subtaskID; self.artifactTitle = artifactTitle
        self.jsonPointer = jsonPointer; self.equalsJSON = equalsJSON
    }

    func evaluate(artifacts: [TeamArtifact]) throws -> Bool {
        let matches = artifacts.filter { $0.subtaskID == subtaskID && $0.title == artifactTitle }
        guard matches.count == 1, let artifact = matches.first,
              let document = try? JSONSerialization.jsonObject(with: Data(artifact.content.utf8), options: .fragmentsAllowed),
              let expected = try? JSONSerialization.jsonObject(with: Data(equalsJSON.utf8), options: .fragmentsAllowed)
        else { throw TeamError.invalidArguments("branch condition requires exactly one named JSON artifact and a valid expected JSON value") }
        let actual = try TeamJSONPointer.value(in: document, pointer: jsonPointer)
        return try JSONSerialization.data(withJSONObject: actual, options: [.sortedKeys, .fragmentsAllowed])
            == JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys, .fragmentsAllowed])
    }
}

enum TeamJSONPointer {
    static func value(in document: Any, pointer: String) throws -> Any {
        if pointer.isEmpty { return document }
        guard pointer.hasPrefix("/"), pointer.count <= 1_000,
              pointer.range(of: "~(?![01])", options: .regularExpression) == nil else {
            throw TeamError.invalidArguments("invalid JSON pointer")
        }
        var current = document
        for raw in pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false) {
            let key = String(raw).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
            if let object = current as? [String: Any], let next = object[key] { current = next }
            else if let array = current as? [Any], let index = Int(key), index >= 0, index < array.count,
                    String(index) == key { current = array[index] }
            else { throw TeamError.invalidArguments("branch JSON pointer does not identify a value") }
        }
        return current
    }
}

public struct TeamAcceptanceCheck: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case jsonSchema, textContains, evidenceCount, artifactCount, projectCheck }
    public let kind: Kind
    public var subtaskID: UUID?
    public var artifactTitle: String?
    public var value: String?
    public var minimum: Int?

    public init(kind: Kind, subtaskID: UUID? = nil, artifactTitle: String? = nil, value: String? = nil, minimum: Int? = nil) {
        self.kind = kind; self.subtaskID = subtaskID; self.artifactTitle = artifactTitle; self.value = value; self.minimum = minimum
    }

    func validate() throws {
        guard (minimum ?? 1) > 0, (minimum ?? 1) <= 100, (value?.count ?? 0) <= 8_000 else {
            throw TeamError.invalidArguments("acceptance check exceeds its bounds")
        }
        switch kind {
        case .jsonSchema:
            guard let value else { throw TeamError.invalidArguments("JSON acceptance requires a schema") }
            try SkillJSONContract.validateDefinition(value)
        case .textContains, .projectCheck:
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TeamError.invalidArguments("acceptance check requires a nonempty value")
            }
        case .evidenceCount, .artifactCount: break
        }
    }
}

public struct TeamCheckResult: Codable, Sendable, Equatable {
    public let index: Int
    public let kind: TeamAcceptanceCheck.Kind
    public let passed: Bool
    public let detail: String
}

enum TeamDeterministicAcceptance {
    static func evaluate(plan: TeamPlan, artifacts: [TeamArtifact], subtasks: [TeamSubtaskReport]) -> [TeamCheckResult] {
        (plan.checks ?? []).enumerated().compactMap { index, check in
            guard check.kind != .projectCheck else { return nil }
            let ids = check.subtaskID.map { Set([$0]) } ?? plan.deliverableSubtaskIDs
            let outputs = artifacts.filter { ids.contains($0.subtaskID) && $0.kind != "file-change"
                && (check.artifactTitle == nil || $0.title == check.artifactTitle) }
            let passed: Bool
            switch check.kind {
            case .artifactCount: passed = outputs.count >= (check.minimum ?? 1)
            case .evidenceCount:
                passed = Set(subtasks.filter { ids.contains($0.id) }.flatMap(\.evidence).filter { !$0.isEmpty }).count >= (check.minimum ?? 1)
            case .textContains: passed = check.value.map { text in outputs.contains { $0.content.contains(text) } } ?? false
            case .jsonSchema:
                passed = !outputs.isEmpty && outputs.allSatisfy { artifact in
                    guard let schema = check.value,
                          let json = try? JSONSerialization.jsonObject(with: Data(artifact.content.utf8), options: .fragmentsAllowed) else { return false }
                    do { try SkillJSONContract.validate(json, schema: schema); return true } catch { return false }
                }
            case .projectCheck: passed = false
            }
            return TeamCheckResult(index: index, kind: check.kind, passed: passed, detail: check.artifactTitle ?? "")
        }
    }
}

/// Host-only checkpoint. Tool payloads cannot supply cached results or source versions.
struct TeamReuseCheckpoint: Codable, Sendable, Equatable {
    let sourceTaskID: UUID
    let sourceVersion: String?
    let observedAt: Date
    let subtasks: [TeamSubtaskReport]
    let artifacts: [TeamArtifact]

    func reusableSubtaskIDs(in plan: TeamPlan) -> Set<UUID> {
        var reusable = Set<UUID>()
        for stage in plan.subtasks {
            guard let report = subtasks.first(where: { $0.id == stage.id && $0.outcome == .succeeded }),
                  stage.assigneeID == nil || stage.assigneeID == report.assignment?.agentID else { continue }
            let outputs = artifacts.filter { $0.subtaskID == stage.id }
            guard !outputs.isEmpty, outputs.allSatisfy({ artifact in
                artifact.taskID == sourceTaskID && artifact.writeRecordID == nil && artifact.kind != "file-change"
                    && artifact.contentDigest == ManagedTextSnapshot.digest(Data(artifact.content.utf8))
            }) else { continue }
            reusable.insert(stage.id)
        }
        var changed = true
        while changed {
            changed = false
            for stage in plan.subtasks where reusable.contains(stage.id) && !Set(stage.dependsOn).isSubset(of: reusable) {
                reusable.remove(stage.id); changed = true
            }
        }
        return reusable
    }
}
