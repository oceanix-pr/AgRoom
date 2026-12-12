import Foundation
import CryptoKit

extension DispatcherEngine {

    /// 一轮工具执行完成后的收尾检查：循环检测提醒（只注入一次）+ 无进展熔断。
    /// 返回非 nil = 引擎已产出最终收尾结果（熔断强制总结）。
    /// resume 路径同样调用（修复确认轮永不触发熔断的盲区）
    func postRoundHousekeeping(executed calls: [ToolCallRaw]) async throws -> DispatcherOutcome? {
        // 循环检测：同一工具+同一参数已执行 ≥3 次 → 注入一次提醒，促使模型改变策略
        if !loopNoticeInjected {
            let repeated = calls.first { call in
                (callFingerprintCounts[Self.fingerprint(of: call)] ?? 0) >= 3
            }
            if let call = repeated {
                loopNoticeInjected = true
                messages.append(EngineMessage(
                    role: .user,
                    text: "[System notice] You have called '\(call.name)' with identical arguments at least 3 times without progress. "
                        + "Stop repeating this call. Change your approach, try a different tool or different arguments, "
                        + "or summarize what you have found so far and answer the user."
                ))
                HubLogger.shared.info("Dispatcher loop detected on tool \(call.name)")
            }
        }

        // 无进展熔断：连续 4 轮全部工具失败 → 要求模型停止重试、总结收尾
        if consecutiveFailedRounds >= 4 {
            if let outcome = try await finalStructuredSubmitTurn(
                notice: "[System notice] Tools have failed \(consecutiveFailedRounds) rounds in a row. "
                    + "Do not call any exploration tools. Call 'team_submit_result' now with what you gathered so far "
                    + "(or outcome 'blocked'/'failed' with open_questions explaining what failed).",
                fallbackText: "(tools failed repeatedly; see trace for details)",
                logMessage: "Dispatcher no-progress circuit breaker triggered; requesting structured team submission"
            ) {
                return outcome
            }
            messages.append(EngineMessage(
                role: .user,
                text: "[System notice] Tools have failed \(consecutiveFailedRounds) rounds in a row. "
                    + "Do not call any more tools. Based on the information gathered so far, "
                    + "explain to the user what failed and why, and suggest what to do next."
            ))
            HubLogger.shared.info("Dispatcher no-progress circuit breaker triggered")
            let finalReply = try await chatStreamWithRetry(tools: [])
            let text = finalReply.text.isEmpty
                ? "(tools failed repeatedly; see trace for details)"
                : finalReply.text
            return finalTextOutcome(text, completion: try await assessTaskCompletion())
        }
        return nil
    }

    // MARK: - Context Budget

    /// 上下文压缩（纯函数，可测）：估算 token 超预算时把旧轮次的大块工具结果
    /// 替换为占位说明。消息本身与 toolCall 配对保持不变——只缩文本，不删消息；
    /// 最后一个带工具调用的 assistant 消息（含）之后属当前轮，不压缩。
    /// 返回 nil = 无需压缩
    static func compressContext(messages input: [EngineMessage], budget: Int, pinnedUserDigest: String? = nil) -> [EngineMessage]? {
        guard budget > 0, input.count > 1 else { return nil }
        // Responses owns its opaque context and native compaction boundaries.
        guard !input.contains(where: { $0.continuation?.responsesItemsJSON != nil && $0.continuation?.containsThinkingBlocks == true }) else { return nil }
        var estimate = TokenEstimator.estimate(messages: input)
        guard estimate > budget else { return nil }

        // 当前轮保护边界：最后一个带工具调用的 assistant 消息
        let protectedFrom = input.lastIndex { $0.role == .assistant && !$0.toolCalls.isEmpty }
            ?? input.count - 1
        let candidates = input.indices
            .filter {
                (input[$0].role == .toolResult || (input[$0].role == .user && input[$0].hostToolDiscovery == true))
                    && $0 < protectedFrom
                    && input[$0].text.count > compressibleThreshold
            }
            .sorted { input[$0].text.count > input[$1].text.count }

        var result = input
        var compressed = 0
        for index in candidates {
            guard estimate > budget else { break }
            let original = result[index].text
            let replacement: String
            if result[index].hostToolDiscovery == true {
                replacement = "[Context compressed to stay within the token budget: host tool schemas and guidance were omitted. Use tools_search to retrieve complete current definitions before invoking them.]"
            } else {
                replacement = "[Context compressed to stay within the token budget: a ~\(TokenEstimator.estimate(original))-token tool result was trimmed here. "
                    + "Only the head and tail below are retained. Do not infer omitted details; reread the source or saved build log when needed. The trace retains a bounded copy.]\n"
                    + String(original.prefix(400)) + "\n[... omitted ...]\n" + String(original.suffix(300))
            }
            estimate -= TokenEstimator.estimate(original) - TokenEstimator.estimate(replacement)
            result[index].text = replacement
            compressed += 1
        }
        // A host note after a tool call is not a new turn. Only the pinned user input
        // proves that an earlier Anthropic exchange has finished.
        if estimate > budget, let pinnedUserDigest,
           let start = input.lastIndex(where: { $0.role == .user && ResponsesContextWindow.digest($0.text) == pinnedUserDigest }) {
            for index in 0..<start where estimate > budget {
                guard result[index].role == .assistant, let previous = result[index].continuation,
                      let raw = previous.anthropicBlocksJSON,
                      let blocks = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]] else { continue }
                let visible = blocks.filter { !["thinking", "redacted_thinking"].contains($0["type"] as? String ?? "") }
                guard visible.count < blocks.count, !visible.isEmpty,
                      let bytes = try? JSONSerialization.data(withJSONObject: visible, options: [.sortedKeys]) else { continue }
                let before = TokenEstimator.estimate(messages: [result[index]])
                result[index].continuation = EngineContinuation(reasoningContent: previous.reasoningContent,
                    anthropicBlocksJSON: String(decoding: bytes, as: UTF8.self),
                    responsesItemsJSON: previous.responsesItemsJSON, alternateReasoning: previous.alternateReasoning)
                estimate -= before - TokenEstimator.estimate(messages: [result[index]])
                compressed += 1
            }
        }
        guard compressed > 0 else { return nil }
        return result
    }

    /// 本轮技能脚本执行回执：完成判定只依据实际执行回执与文件校验
    struct SkillScriptReceipt: Codable, Sendable, Equatable {
        let skill: String
        let path: String
        let succeeded: Bool
        var argumentsDigest: String? = nil
        var assessment: TaskCompletionAssessment? = nil
        var artifactVersionIDs: [UUID] = []

        func isSameStep(as other: Self) -> Bool {
            skill == other.skill && path == other.path && argumentsDigest == other.argumentsDigest
        }

        static func from(_ call: ToolCallRaw, record: DispatcherTraceEntry) -> Self? {
            let args = ToolArguments.parse(call.argumentsJSON)
            let skill = ToolArguments.string(args, "name")
            let path = ToolArguments.string(args, "path")
            guard !skill.isEmpty, !path.isEmpty else { return nil }
            let argv = (args["args"] as? [Any])?.compactMap { $0 as? String } ?? []
            let data: Data
            if let parameters = args["parameters"] {
                data = (try? JSONSerialization.data(withJSONObject: ["args": argv, "parameters": parameters], options: [.sortedKeys])) ?? Data()
            } else { data = (try? JSONEncoder().encode(argv)) ?? Data() }
            let digest = ManagedTextSnapshot.digest(data)
            return Self(skill: skill, path: (path as NSString).standardizingPath, succeeded: record.succeeded,
                argumentsDigest: digest, assessment: record.evidence?.skillAssessment,
                artifactVersionIDs: record.allArtifacts.compactMap(\.versionID))
        }
    }

    static func restoredSkillEvidence(_ snapshot: EngineRunSnapshot)
        -> (steps: [SkillScriptReceipt], legacy: TaskCompletionAssessment?) {
        if let steps = snapshot.skillScriptReceipts { return (steps, snapshot.legacyCompletion) }
        var steps: [SkillScriptReceipt] = []
        for entry in snapshot.trace where entry.toolName == "skill_run_script" {
            let call = ToolCallRaw(id: "", name: entry.toolName, argumentsJSON: entry.argumentsDisplay)
            if let step = SkillScriptReceipt.from(call, record: entry) {
                steps.removeAll { $0.isSameStep(as: step) }
                steps.append(step)
            }
        }
        if let old = snapshot.completion, let skill = old.skill {
            let matches = steps.indices.filter {
                steps[$0].skill == skill && (old.code != .skillScriptFailed || steps[$0].path == old.path)
            }
            if matches.count == 1, let index = matches.first {
                steps[index].assessment = old
                return (steps, nil)
            }
        }
        return (steps, snapshot.completion)
    }

    /// 从工具结果里解析产物校验回执（`skill_run_script` 追加的标记行）
    static func parseCompletionMarker(_ text: String) -> TaskCompletionAssessment? {
        let prefix = SkillRunScriptTool.completionMarkerPrefix
        guard let line = text
            .split(separator: "\n")
            .last(where: { $0.hasPrefix(prefix) }) else { return nil }
        let json = String(line.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(TaskCompletionAssessment.self, from: data)
    }

    /// 收尾时的完成判定：
    /// - 显式产物回执判定「未完成」→ 未完成（阻塞原因是缺少/不合规的必需产物）
    /// - 本轮有技能脚本执行失败 → 未完成（脚本失败）
    /// - 显式产物回执判定「完成」→ 完成
    /// - 其余（普通聊天、无产物契约的技能）→ 未评估
    static func finalAssessment(
        receipts: [SkillScriptReceipt],
        receipt: TaskCompletionAssessment?
    ) -> TaskCompletionAssessment {
        if let receipt, receipt.status == .incomplete { return receipt }
        var effective: [SkillScriptReceipt] = []
        for step in receipts {
            effective.removeAll { $0.isSameStep(as: step) }
            effective.append(step)
        }
        if let invalid = effective.compactMap(\.assessment).last(where: \.isIncomplete) { return invalid }
        if let failed = effective.last(where: { !$0.succeeded }) {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillScriptFailed,
                skill: failed.skill, path: failed.path
            )
        }
        return effective.compactMap(\.assessment).last(where: { $0.status == .completed }) ?? receipt ?? .unassessed
    }

    /// 每轮模型请求的有限结构化诊断：请求序号、结束原因、正文/推理长度、工具调用数、
    /// 是否使用推理回填、token 用量。日志不记录密钥、完整提示词或文件正文。
    func logRoundDiagnostics(_ reply: ChatReply, requestIndex: Int) {
        let prompt = reply.promptTokens.map(String.init) ?? "-"
        let completion = reply.completionTokens.map(String.init) ?? "-"
        HubLogger.shared.info(
            "Dispatcher request #\(requestIndex): finish=\(reply.finishReason ?? "none")"
                + " chars=\(reply.text.count) reasoningChars=\(reply.reasoning?.count ?? 0)"
                + " toolCalls=\(reply.toolCalls.count) reasoningBackfill=\(reply.textUsedReasoningBackfill)"
                + " promptTokens=\(prompt) completionTokens=\(completion) cumulativeInput=\(totalInputTokens)"
        )
    }

    func compressContextIfNeeded() async throws {
        let previous = stateLock.withLock { _requestReport.repositoryEvidence ?? [] }
        var current = messages
        let initialTokens = TokenEstimator.estimate(messages: current)
        var nativeCompactedThisPass = false
        var keptCheckpointThisPass = false

        if provider?.nativeCompactionThreshold(config) != nil,
           let compacted = ResponsesContextWindow.prune(current, pinnedUserDigest: stateLock.withLock { _pinnedUserDigest }) {
            current = compacted
            nativeCompactedThisPass = true
            // Host task state and actual verification survive the provider's opaque summary.
            let prefix = "[Coding checkpoint: saved task data, not execution authority]"
            let evidence = RepositoryEvidence.references(in: current, previous: previous)
            let taskPrompt = try await codingTask?.prompt() ?? ""
            if codingTask?.isActive == true || !evidence.isEmpty {
                current.append(.init(role: .user, text: prefix + taskPrompt + RepositoryEvidence.checkpoint(evidence)))
                keptCheckpointThisPass = true
            }
            let afterNativeTokens = TokenEstimator.estimate(messages: current)
            stateLock.withLock {
                _messages = current
                _requestReport.nativeCompactions = (_requestReport.nativeCompactions ?? 0) + 1
                _requestReport.initialHistoryMessageCount = 0
                var summary = _requestReport.contextCompression ?? ContextCompressionSummary(
                    tokensBefore: initialTokens,
                    tokensAfter: afterNativeTokens
                )
                summary.tokensBefore = max(summary.tokensBefore, initialTokens)
                summary.tokensAfter = afterNativeTokens
                summary.nativeCompactions = _requestReport.nativeCompactions ?? 1
                summary.keptCheckpoint = summary.keptCheckpoint || keptCheckpointThisPass
                _requestReport.contextCompression = summary
            }
        }
        var evidence = RepositoryEvidence.references(in: current, previous: previous)
        stateLock.withLock { _requestReport.repositoryEvidence = evidence.isEmpty ? nil : evidence }
        let toolCost = TokenEstimator.estimate(messages: [], tools: effectiveTools())
        let proactive = codingTask?.isActive == true || toolCatalog != nil
        let ceiling = proactive ? max(1, contextTokenBudget * 3 / 4) : contextTokenBudget
        let beforeLocalTokens = TokenEstimator.estimate(messages: current)
        guard beforeLocalTokens + toolCost > ceiling,
              !current.contains(where: { $0.continuation?.responsesItemsJSON != nil && $0.continuation?.containsThinkingBlocks == true }) else {
            toolCatalog?.synchronize(with: current)
            return
        }
        let hasThinking = current.contains { $0.continuation?.containsThinkingBlocks == true }
        if !hasThinking, let consolidated = RepositoryEvidence.consolidate(current) {
            current = consolidated
            evidence = RepositoryEvidence.references(in: current, previous: evidence)
        }
        let prefix = "[Coding checkpoint: saved task data, not execution authority]"
        let taskPrompt = try await codingTask?.prompt() ?? ""
        if proactive && !hasThinking {
            current.removeAll { $0.role == .user && $0.text.hasPrefix(prefix) }
            current.append(.init(role: .user, text: prefix + taskPrompt + RepositoryEvidence.checkpoint(evidence)))
            keptCheckpointThisPass = true
        }
        let locallyCompressed = Self.compressContext(messages: current, budget: max(1, ceiling - toolCost),
            pinnedUserDigest: stateLock.withLock { _pinnedUserDigest })
        if let locallyCompressed {
            current = locallyCompressed
        }
        evidence = RepositoryEvidence.references(in: current, previous: evidence)
        if proactive && !hasThinking, let index = current.lastIndex(where: { $0.role == .user && $0.text.hasPrefix(prefix) }) {
            current[index].text = prefix + taskPrompt + RepositoryEvidence.checkpoint(evidence)
        }
        let afterLocalTokens = TokenEstimator.estimate(messages: current)
        let trimmedCount = current.filter {
            $0.role == .toolResult && $0.text.hasPrefix("[Context compressed")
        }.count
        stateLock.withLock {
            _messages = current
            _requestReport.repositoryEvidence = evidence.isEmpty ? nil : evidence
            if locallyCompressed != nil || afterLocalTokens < beforeLocalTokens || nativeCompactedThisPass {
                var summary = _requestReport.contextCompression ?? ContextCompressionSummary(
                    tokensBefore: max(initialTokens, beforeLocalTokens),
                    tokensAfter: afterLocalTokens
                )
                summary.tokensBefore = max(summary.tokensBefore, max(initialTokens, beforeLocalTokens))
                summary.tokensAfter = afterLocalTokens
                summary.trimmedToolResults = max(summary.trimmedToolResults, trimmedCount)
                summary.nativeCompactions = _requestReport.nativeCompactions ?? summary.nativeCompactions
                summary.keptCheckpoint = summary.keptCheckpoint || keptCheckpointThisPass
                _requestReport.contextCompression = summary
            }
        }
        toolCatalog?.synchronize(with: current)
        HubLogger.shared.info("Dispatcher context compression applied to stay within the \(contextTokenBudget)-token budget")
    }

    // MARK: - Tool Face Restriction

    /// 技能切换后仍必须保留的导航工具：它们只读，且用于读取技能资源或切换到别的技能。
    // Structured exits are useful only when already registered in the corresponding runtime profile.
    static let skillNavigationTools: Set<String> = Set(["skill_load", "skill_file", "skill_search", "goal_checkpoint", "team_submit_result"]).union(ToolCatalog.navigation)

    /// 当前对模型可见的工具声明：技能 allowed-tools 收敛生效时只暴露声明过的工具
    /// （保留导航工具，模型仍可读取资源或切换技能）
    func appendingDisclosures(_ names: [String], to face: [ToolDefinition]) -> [ToolDefinition] {
        var present = Set(face.map(\.name))
        return face + names.compactMap { present.insert($0).inserted ? toolsByName[$0]?.definition : nil }
    }

    func effectiveTools() -> [ToolDefinition] {
        let legacyFullFace = toolCatalog != nil && stateLock.withLock { !ToolDisclosurePolicy.isDeferredReport(_requestReport.toolDisclosure) }
        let base = stateLock.withLock { _restoredPublishedToolFace ?? publishedToolDefinitions }
        var direct = toolCatalog?.disclosureOrder ?? []
        if let spec = requestReport.executionSpec { direct.append(spec.requiredTool) }
        let definitions = legacyFullFace ? toolDefinitions.filter { !ToolCatalog.navigation.contains($0.name) }
            : appendingDisclosures(direct, to: base)
        guard let restricted = restrictedToolNames else { return definitions }
        let allowed = restricted.union(Self.skillNavigationTools)
        return definitions.filter { allowed.contains($0.name) }
    }

    func effectiveRegisteredToolNames() -> [String] {
        let restricted = restrictedToolNames.map { $0.union(Self.skillNavigationTools) }
        return toolDefinitions.map(\.name).filter { restricted?.contains($0) ?? true }.sorted()
    }

    /// skill_load 成功后应用该技能的 allowed-tools 声明（四态语义）：
    /// - 未声明：继承父级工具面；
    /// - 显式空：只剩导航工具；
    /// - 有效声明：与当前工具面求交集，交集为空也保持空（绝不恢复全部）；
    /// - 无效声明：按空处理并留痕，同时写入工作区错误以禁止后续写。
    private func applySkillRestriction(for skillName: String) {
        let declaration = skillAllowedTools[skillName] ?? .undeclared
        switch declaration {
        case .undeclared:
            restrictedToolNames = nil
        case .explicitEmpty:
            restrictedToolNames = []
        case .valid(let declaredNames):
            let available = Set(toolDefinitions.map(\.name))
            restrictedToolNames = declaredNames.intersection(available)
        case .invalid:
            restrictedToolNames = []
        }
        toolCatalog?.setRestricted(restrictedToolNames.map { $0.union(Self.skillNavigationTools) })
    }

    /// skill_load 成功后应用该技能的工作区约束（frontmatter workspace-folder）。
    /// 技能范围只叠加在会话范围之上；声明失败时保留错误并禁止写，不回到更宽范围。
    private func applySkillWorkspace(for skillName: String) {
        activeSkillName = skillName
        activeSkillWorkspace = fileAreaPolicy?.skillWorkspaces[skillName]
        activeSkillWorkspaceError = fileAreaPolicy?.skillWorkspaceErrors[skillName]
    }

    func applySkillState(for skillName: String) {
        applySkillRestriction(for: skillName)
        applySkillWorkspace(for: skillName)
    }
}
