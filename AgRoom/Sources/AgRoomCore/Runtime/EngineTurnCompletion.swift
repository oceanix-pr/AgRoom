import Foundation
import CryptoKit

extension DispatcherEngine {

    /// 普通收尾与预算收尾使用同一份实际证据，快照不能丢掉源码验证状态。
    func assessTaskCompletion() async throws -> TaskCompletionAssessment {
        if isJournalUnavailable {
            let mail = trace.last { $0.toolName == "mail_send" && $0.evidence?.requiresManualRecovery == true }?.evidence?.sourceReceipt
            let code: TaskCompletionAssessment.Code
            switch mail?.status {
            case .unknown: code = .mailDeliveryUncertain
            case .partial, .found: code = .mailDeliveredCheckCopy
            default: code = .operationNeedsReview
            }
            let review = TaskCompletionAssessment(status: .incomplete, code: code)
            stateLock.withLock { _skillCompletionReceipt = review }
            return review
        }
        if let spec = requestReport.executionSpec {
            if spec.terminalFailure(in: trace) != nil {
                let assessment = TaskCompletionAssessment(status: .incomplete, code: .arrangedTeamFailed)
                stateLock.withLock { _skillCompletionReceipt = assessment }
                return assessment
            }
            if !spec.isFulfilled(by: trace) { throw TurnArrangementError.missingReceipt }
        }
        let (receipts, receipt) = stateLock.withLock { (_skillScriptReceipts, _legacyCompletion) }
        var completion = Self.finalAssessment(receipts: receipts, receipt: receipt)
        if let codingTask {
            let codingCompletion = try await codingTask.assessment()
            let skillFailure = completion.isIncomplete
                && [.skillScriptFailed, .skillArtifactMissing, .skillArtifactInvalid].contains(completion.code)
            if !skillFailure, codingCompletion.status != .unassessed { completion = codingCompletion }
        }
        if !completion.isIncomplete, missingReadSource() != nil {
            completion = .init(status: .incomplete, code: .requestedSourceMissing)
        }
        if !completion.isIncomplete {
            var pending = Set<String>()
            for entry in trace {
                if entry.evidence?.awaitingReadSource != nil { pending.insert(entry.toolName) }
                else if entry.succeeded { pending.remove(entry.toolName) }
            }
            if !pending.isEmpty { completion = .init(status: .incomplete, code: .sourceActionIncomplete) }
        }
        if taskExecutionScope?.mailTarget == .needsClarification,
           !completion.isIncomplete || [.requestedSourceMissing, .sourceActionIncomplete].contains(completion.code) {
            completion = .init(status: .incomplete, code: .mailSelectionAmbiguous)
        } else if !completion.isIncomplete, stateLock.withLock({ _expectsSavedMailDraft }),
           !trace.contains(where: { $0.succeeded && $0.toolName == "mail_save_draft" && $0.evidence?.savedMailDraftID != nil }) {
            completion = .init(status: .incomplete, code: .mailDraftNotSaved)
        }
        stateLock.withLock { _skillCompletionReceipt = completion }
        return completion
    }

    private func missingReadSource(includingFailedAttempts: Bool = true) -> ToolSourceReceipt.Source? {
        let (expected, trace) = stateLock.withLock { (_requestedReadSource, _trace) }
        guard let expected else { return nil }
        var otherRead = false
        for entry in trace {
            let source = ToolSourceReceipt.source(for: entry.toolName)
            if entry.succeeded, source == expected, let receipt = entry.evidence?.sourceReceipt,
               receipt.source == expected, receipt.status != .failed, receipt.status != .unknown { return nil }
            if entry.evidence?.awaitingReadSource == expected { otherRead = true }
            if includingFailedAttempts, source == expected, let receipt = entry.evidence?.sourceReceipt, [.failed, .unknown].contains(receipt.status) {
                otherRead = true
            }
            guard entry.succeeded else { continue }
            if let source, source != expected { otherRead = true }
            else if ["web_search", "web_fetch", "browser_read", "files_read", "files_read_range", "memory_search",
                     "memory_list", "repo_search", "notes_search"].contains(entry.toolName) { otherRead = true }
        }
        return otherRead ? expected : nil
    }

    func sourcePrerequisite(for call: ToolCallRaw) -> ToolSourceReceipt.Source? {
        guard ["mail_mark", "mail_delete", "mail_save_draft", "mail_send", "reminders_create"].contains(call.name),
              let tool = toolsByName[call.name], tool.sideEffectClass(argumentsJSON: call.argumentsJSON) != .readOnly else { return nil }
        if permissionPolicy?.mode == .readOnly, tool.permissionClass(argumentsJSON: call.argumentsJSON) != .readOnly { return nil }
        let (expected, entries) = stateLock.withLock { (_requestedReadSource, _trace) }
        guard let expected else { return nil }
        let scope = taskExecutionScope
        if let scope, !scope.allowsTool(named: call.name) || !scope.allows(tool.permissionClass(argumentsJSON: call.argumentsJSON))
            || scope.mailTarget?.denial(tool: call.name, arguments: call.argumentsJSON, space: scope.space) != nil { return nil }
        let target = scope?.mailTarget
        if case .message = target, ["mail_mark", "mail_delete"].contains(call.name) { return nil }
        if case .needsClarification = target { return .mail }
        let ready = entries.contains { entry in
            guard entry.succeeded, ToolSourceReceipt.source(for: entry.toolName) == expected,
                  let receipt = entry.evidence?.sourceReceipt, receipt.source == expected,
                  receipt.status == .found || (receipt.status == .partial && !receipt.references.isEmpty) else { return false }
            if case .message(let url) = target {
                return entry.toolName == "mail_read" && receipt.references.contains(url)
                    && (receipt.status == .found || receipt.hasMailBody == true)
            }
            return true
        }
        return ready ? nil : expected
    }

    /// One advisory correction per run, including direct schemas and restored coding/goal tools.
    func requestToolDiscoveryRecovery(reply: ChatReply) throws -> Bool {
        guard !reply.isTruncated, stepsUsed < maxSteps else { return false }
        let missing = missingReadSource(includingFailedAttempts: false)
        guard allowsToolDiscoveryRecovery || missing != nil else { return false }
        let state = stateLock.withLock { () -> (String, [DispatcherTraceEntry])? in
            guard _toolDiscoveryRecoveryAttempts == 0, _rejectedOperations.isEmpty, _handoffClaimID == nil,
                  !_journalUnavailable, _budgetFailure == nil, _pendingCalls.isEmpty,
                  let digest = _pinnedUserDigest,
                  let requestIndex = _messages.lastIndex(where: { $0.role == .user && ResponsesContextWindow.digest($0.text) == digest }),
                  !_messages[requestIndex...].contains(where: { $0.role == .toolResult &&
                      ($0.text.hasPrefix("Blocked") || $0.text.hasPrefix("The user REJECTED")
                       || $0.text.hasPrefix("Automatic review blocked")) }) else { return nil }
            return (_messages[requestIndex].text, _trace)
        }
        guard let (request, trace) = state else { return false }
        // Uncertain writes/external effects must not become a reason to try another execution route.
        guard !trace.contains(where: { entry in
            guard !entry.succeeded, entry.evidence?.awaitingReadSource == nil else { return false }
            return toolsByName[entry.toolName]?.sideEffectClass(argumentsJSON: entry.argumentsFull ?? "{}") != .readOnly
        }) else { return false }
        let directive = TurnReferenceContext.originalRequest(in: request)
        let metadata: String
        if let missing {
            guard taskExecutionScope?.mailTarget != .needsClarification,
                  trace.allSatisfy({ $0.evidence?.awaitingReadSource != nil || toolsByName[$0.toolName]?.sideEffectClass(argumentsJSON: $0.argumentsFull ?? "{}") == .readOnly }) else { return false }
            let preferred: [String]
            switch missing {
            case .mail: preferred = taskExecutionScope?.mailTarget == nil ? ["mail_search", "mail_list", "mail_read"] : ["mail_read"]
            case .image: preferred = ["ocr_recognize"]
            case .knowledge: preferred = ["knowledge_search"]
            }
            let names = preferred.filter(Set(effectiveRegisteredToolNames()).contains)
            guard !names.isEmpty else { return false }
            let correction = "[Host source check] There is no verified result from the user's requested source (\(missing.rawValue)). Use that source, report its actual coverage, or explain why it is unavailable. Do not repeat prior operations."
            // If already published or loaded, just point to it. Never mutate a signed wire tool face.
            if let toolCatalog, let lookup = try toolCatalog.recoveryMetadata(userRequest: directive, response: reply.text,
                attemptedNames: Set(trace.map(\.toolName)), preferredNames: names, sourceGuidance: correction) {
                metadata = lookup
            } else {
                metadata = correction + " Available entries: " + names.joined(separator: ", ")
            }
        } else {
            guard let lookup = try toolCatalog?.recoveryMetadata(userRequest: directive, response: reply.text,
                attemptedNames: Set(trace.map(\.toolName))) else { return false }
            metadata = lookup
        }
        let accepted = stateLock.withLock { () -> Bool in
            guard _toolDiscoveryRecoveryAttempts == 0, _handoffClaimID == nil else { return false }
            guard let index = _messages.lastIndex(where: { $0.role == .user && $0.text == request }) else { return false }
            let retry = DiscoveryRetry(metadata: metadata, candidate: missing == nil ? reply.text : nil, priorTraceCount: trace.count)
            // Preserve previously signed or opaque provider history byte for byte. The continuation
            // repeats the actual user task and its original attachments remain in the pinned prefix.
            if (reply.continuation?.containsThinkingBlocks == true || reply.continuation?.responsesItemsJSON != nil)
                || _messages[index...].contains(where: { $0.continuation?.containsThinkingBlocks == true || $0.continuation?.responsesItemsJSON != nil }) {
                _messages.append(.init(role: .assistant, text: reply.text, continuation: reply.continuation))
                var continuation = EngineMessage(role: .user, text: "[Continue the same task]\n" + request)
                continuation.discoveryRetry = retry
                _messages.append(continuation)
            } else {
                _messages[index].discoveryRetry = retry
            }
            _toolDiscoveryRecoveryAttempts = 1
            _requestReport.toolDiscoveryRecoveryCount = 1
            if missing != nil { _requestReport.sourceMismatchRecovery = true }
            _completedProviderTurn = nil
            return true
        }
        guard accepted else { return false }
        guard publishCheckpoint() else { throw LLMError.configurationError(reason: Self.journalUnavailableError) }
        HubLogger.shared.info("Intent routing performed one metadata-only tool discovery recovery")
        return true
    }

    /// A repair request is guidance, never permission to replay a host operation.
    func requestCodingRepair(_ completion: TaskCompletionAssessment, reply: ChatReply) async throws -> Bool {
        guard completion.code == .codeVerificationFailed, stepsUsed < maxSteps, let codingTask,
              ProjectBuildTool.canSuggestCheck(registered: effectiveRegisteredToolNames().contains("project_build"),
                  mode: permissionPolicy?.mode, taskAllowsHostChecks: taskExecutionScope?.allows(.codeExecution) == true),
              let state = try await codingTask.state(),
              state.latestChecks.contains(where: { $0.runID == codingTask.runID && !$0.succeeded }) else { return false }
        let accepted = stateLock.withLock { () -> Bool in
            guard _codingRepairAttempts < 2 else { return false }
            _codingRepairAttempts += 1
            return true
        }
        guard accepted else { return false }
        messages.append(EngineMessage(role: .assistant, text: reply.text,
            continuation: reply.continuation))
        messages.append(EngineMessage(role: .user, text: """
            [Engineering completion gate]
            A real check is still failing. Read coding_task_read section=verification and its diagnostics/log.
            Diagnose the failure and repair relevant source when possible, then rerun the same affected checks.
            Every operation still needs its normal permission and confirmation. Never blindly replay a host
            build: inspect its effects first. Do not repeat a rejected operation. If user action or unavailable
            infrastructure blocks progress, explain the blocker and finish. This repair phase is bounded.
            """))
        publishCheckpoint()
        return true
    }

    /// 回答被截断（finish_reason = length/max_tokens）时续写：把已有文本作为 assistant 消息
    /// 回喂，要求从断点继续，最多 `maxContinuationRounds` 轮；拼接做首尾重叠去重
    /// （复用 `SkillGenerator.stitch`——同一套纯文本拼接规则，避免两份实现漂移）。
    /// 续写仍未完成时在正文尾部追加确定性本地化提示，"被截断"这件事不再静默发生。
    /// 续写请求不带工具：这一步只要正文，避免模型又发起工具调用
    func completeAnswerIfTruncated(_ seed: ChatReply) async throws -> String {
        var text = seed.text
        var reply = seed
        // 没有已产出的正文可续（例如推理模型把预算全花在思考上）→ 只给可见提示，
        // 不发起无意义的续写（空 assistant 消息对部分提供方非法）
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            guard seed.isTruncated else { return text }
            HubLogger.shared.warning("Dispatcher answer truncated with empty text; returning notice only")
            return Self.truncatedNotice()
        }
        var rounds = 0
        while reply.isTruncated, rounds < Self.maxContinuationRounds {
            // Replay each canonical response once; aggregate text is only for display.
            messages.append(EngineMessage(role: .assistant, text: reply.text, toolCalls: reply.toolCalls, continuation: reply.continuation))
            messages.append(EngineMessage(role: .user, text: Self.continuationInstruction))
            try await compressContextIfNeeded()
            let next = try await chatStreamWithRetry(tools: [])
            reply = next
            let delta = next.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !delta.isEmpty else { break }
            text = SkillGenerator.stitch(base: text, continuation: delta)
            rounds += 1
        }
        guard reply.isTruncated else { return text }
        HubLogger.shared.warning(
            "Dispatcher answer still truncated after \(Self.maxContinuationRounds) continuation round(s)"
        )
        let notice = Self.truncatedNotice()
        return text.isEmpty ? notice : text + "\n\n" + notice
    }

    /// 工具调用因输出被截断而不可用时的回喂说明（模型侧协议文本，不做 UI 本地化）
    static func truncatedToolCallNotice(toolName: String) -> String {
        "Rejected: the previous '\(toolName)' call was cut off because the response hit the token limit, "
            + "so its arguments are incomplete and were NOT executed. "
            + "Retry with smaller arguments: for large file contents, split them across multiple calls "
            + "(write a first chunk, then append the rest in follow-up calls), or shorten the payload."
    }

    /// 截断连续发生时的追加指令：强制拆分参数，避免在同一上限上反复撞墙
    static let splitPayloadInstruction = """
    [System notice] Your tool arguments keep getting truncated. Do NOT send a large payload in one call. \
    Split the work into multiple smaller calls (keep each argument well under 2000 characters) \
    and verify each step before starting the next.
    """
}
