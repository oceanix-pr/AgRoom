import Foundation
import CryptoKit

extension DispatcherEngine {

    /// Shared execution boundary for model calls and deterministic native app actions.
    /// Confirmation, scopes, authorization digests, cancellation and receipts stay here.
    func executeToolBatch(_ wireCalls: [ToolCallRaw]) async throws -> DispatcherOutcome? {
        let calls = wireCalls.map { toolCatalog?.resolve($0) ?? $0 }
        // Direct commands arrive here with the marker already set. For other
        // callers, claim the batch before validation or any tool side effect.
        while true {
            try await waitForLocalExecutionRight()
            let started = stateLock.withLock { () -> Bool in
                guard _handoffClaimID == nil else { return false }
                if _inFlightToolCallIds.isEmpty { _inFlightToolCallIds = calls.map(\.id) }
                return true
            }
            if started { break }
        }
        // Stable call IDs must be durable before any tool in this batch starts.
        guard publishCheckpoint() else {
            throw LLMError.configurationError(reason: Self.journalUnavailableError)
        }
        // Provider 给出的 call.id 不可信。同批重复 ID 会让并发写共用同一条 intent，
        // 因此在确认分流和任何工具启动之前拒绝整批。
        let ids = calls.map(\.id)
        if Set(ids).count != ids.count || ids.contains(where: { $0.isEmpty }) {
            let reason = "Tool calls were not executed: duplicate or empty call IDs require manual recovery."
            if operationJournal != nil { stateLock.withLock { _journalUnavailable = true } }
            let records = calls.map { rejectedToolRecord($0, message: reason, start: Date()) }
            writeBack(calls, records: records)
            finishToolBatch(pending: [])
            publishCheckpoint()
            return nil
        }
        if let spec = requestReport.executionSpec, !spec.permits(batch: calls, fulfilled: spec.isFulfilled(by: trace), terminalFailure: spec.terminalFailure(in: trace) != nil) {
            // Pair the entire rejected wire batch before leaving. No sibling call can start first.
            let error = TurnArrangementError.mismatch
            writeBack(calls, records: calls.map { rejectedToolRecord($0, message: error.localizedDescription, start: Date()) })
            finishToolBatch(pending: [])
            publishCheckpoint()
            throw error
        }
        // 先核对整批持久身份，再允许任一免确认写启动。否则一个旧 ID 冲突与
        // 另一个新 ID 并发时，新调用可能抢在冲突置位前执行。
        if let journal = operationJournal {
            let journaledCalls = calls.filter { call in
                toolsByName[call.name]?.sideEffectClass(argumentsJSON: call.argumentsJSON) != .readOnly
            }
            if !journaledCalls.isEmpty {
                let space = taskExecutionScope?.space ?? executionContext?.space ?? artifactStore?.space ?? .personal
                let runID = taskExecutionScope?.runID ?? executionContext?.runID ?? artifactRunID
                let binding = journal.explicitBinding ?? OperationJournal.Binding(runID: runID, space: space)
                let invalid = isJournalUnavailable || !journal.acceptsEngine(runID: runID, space: space)
                    || journaledCalls.contains { call in
                        let identity = OperationJournal.CallIdentity(binding: binding, modelStep: stepsUsed,
                            toolName: call.name, argumentsJSON: call.argumentsJSON)
                        let outcome = journal.cachedOutcome(operationID: call.id, identity: identity)
                        return outcome == .identityMismatch || outcome == .unresolved
                    }
                if invalid {
                    stateLock.withLock { _journalUnavailable = true }
                    let records = calls.map { rejectedToolRecord($0, message: Self.journalIdentityError, start: Date()) }
                    writeBack(calls, records: records)
                    finishToolBatch(pending: [])
                    publishCheckpoint()
                    return nil
                }
            }
        }
        // 拆分执行：免确认调用先行并行执行并写回（结果按原顺序）；
        // 需确认子集（硬确认或未授权）与执行中产生的工具内部挂起一起挂起等用户。
        // 硬确认（如 browser_evaluate 写脚本）不受本轮授权影响——内容级风险必须逐次确认
        let authorized = roundAuthorizations.all
        let skillWorkspace = activeSkillWorkspace
        let skillName = activeSkillName
        let skillError = activeSkillWorkspaceError
        let subtaskRoots = subtaskWriteRoots
        let authorizationGeneration = self.authorizationGeneration
        let requirements = calls.map { call -> ConfirmationRequirement? in
            guard !wasRejected(call), sourcePrerequisite(for: call) == nil else { return nil }
            if isJournalUnavailable, toolsByName[call.name]?.sideEffectClass(argumentsJSON: call.argumentsJSON) != .readOnly { return nil }
            return Self.confirmationRequirement(
                call,
                toolsByName: toolsByName,
                authorizedKeys: authorized,
                permissionPolicy: permissionPolicy,
                skillWorkspace: skillWorkspace,
                skillName: skillName,
                skillWorkspaceError: skillError,
                subtaskWriteRoots: subtaskRoots,
                workspaceAuthorizationActive: !authorizationState.snapshot.revoked,
                taskScope: taskExecutionScope
            )
        }
        // 一批只分类一次；免确认调用的结果不能使同一调用再次进入确认队列。
        let free = zip(calls, requirements).compactMap { call, requirement in requirement == nil ? call : nil }
        var suspensionByCallID: [String: ToolSuspension] = [:]
        // Freeze the approval identity before a sibling read or navigation can change it.
        var frozen = [String: PendingCall]()
        for (call, requirement) in zip(calls, requirements) {
            if let requirement {
                frozen[call.id] = PendingCall(
                    call: call,
                    kind: .approval,
                    suspension: nil,
                    approvalDigest: toolsByName[call.name]?.executionAuthorizationKey(
                        argumentsJSON: Self.resolvedPermissionArguments(call, toolsByName: toolsByName)
                    ),
                    planDigest: Self.approvalPlanDigest(call, tool: toolsByName[call.name], requirement: requirement),
                    requirement: requirement,
                    authorizationGeneration: authorizationGeneration
                )
            }
        }
        if !free.isEmpty {
            let records = await executeCalls(free)
            writeBack(free, records: records)
            publishCheckpoint()
            for (call, record) in zip(free, records) {
                if let suspension = record.suspension {
                    suspensionByCallID[call.id] = suspension
                }
            }

            // 工具已明确完成本轮出口（如团队子任务提交结构化结果）：
            // 由引擎强制收口，不能只靠提示词要求模型“不要再调用工具”。
            if requirements.allSatisfy({ $0 == nil }) && zip(free, records).contains(where: { pair in
                let (call, record) = pair
                return record.succeeded && toolsByName[call.name]?
                    .shouldEndTurnAfterExecution(argumentsJSON: call.argumentsJSON) == true
            }) {
                finishToolBatch(pending: [])
                publishCheckpoint()
                return .finished(
                    text: "Result submitted.",
                    thoughts: thoughts,
                    trace: trace,
                    tokens: totalTokens,
                    inputTokens: totalInputTokens,
                    outputTokens: totalOutputTokens,
                    completion: try await assessTaskCompletion()
                )
            }
        }

        var nextPending = calls.compactMap { call -> PendingCall? in
            if let suspension = suspensionByCallID[call.id] {
                return PendingCall(call: call, kind: .toolSuspension, suspension: suspension)
            }
            return frozen[call.id]
        }
        // 同轮多个提问表单：只保留第一个，其余立即写回拒绝
        nextPending = dedupFormSuspensions(nextPending)
        if let first = nextPending.first {
            finishToolBatch(pending: nextPending)
            publishCheckpoint()
            return suspensionOutcome(for: first)
        }
        finishToolBatch(pending: [])
        publishCheckpoint()
        return nil
    }

    /// No checkpoint may expose completed placeholder results with an empty
    /// in-flight marker before the corresponding suspension queue is visible.
    func finishToolBatch(pending: [PendingCall]) {
        stateLock.withLock {
            _pendingCalls = pending
            _inFlightToolCallIds = []
            clearPairedChildrenLocked()
        }
    }

    func clearPairedChildrenLocked() {
        guard !_journalUnavailable, !_childCheckpoints.isEmpty,
              let batch = _messages.lastIndex(where: { $0.role == .assistant && !$0.toolCalls.isEmpty }) else { return }
        let completed = Set(_messages[(batch + 1)...].compactMap { message in
            message.role == .toolResult && message.text != Self.suspensionPlaceholder ? message.toolCallId : nil
        })
        _childCheckpoints = _childCheckpoints.filter { id, child in
            guard let result = child.result, result.status != .recoveryRequired else { return true }
            return !completed.contains(id)
        }
    }

    func waitForLocalExecutionRight() async throws {
        while stateLock.withLock({ _handoffClaimID != nil }) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Tool Execution

    /// 单次工具调用的执行产物（不触碰共享状态，可安全并发产出后按序写回）
    struct ToolRecord {
        let message: EngineMessage
        let entry: DispatcherTraceEntry
        /// skill_load 成功时为技能名（用于收敛工具面）
        let skillLoaded: String?
        let succeeded: Bool
        /// 非 nil = 工具内部挂起（如子代理遇到确认门）：message 为占位，恢复后替换
        let suspension: ToolSuspension?
    }

    /// 同批执行工具调用并按原顺序收集记录（写回由 writeBack 串行完成）。
    ///
    /// 含 `skill_load` 的批次必须串行：技能加载会立即改变工具面/写范围，
    /// 后续调用必须在新的限制下重新执行守卫，不能让同批工具抢在限制生效前运行。
    func executeCalls(_ calls: [ToolCallRaw], approvedCallID: String? = nil, approvalDigest: String? = nil) async -> [ToolRecord] {
        if calls.contains(where: { $0.name == "skill_load" || $0.isInteraction })
            || (onCheckpoint != nil && calls.contains { toolsByName[$0.name] is AgentTool })
            || (operationJournal != nil && calls.contains {
                toolsByName[$0.name]?.sideEffectClass(argumentsJSON: $0.argumentsJSON) != .readOnly
            }) {
            var records: [ToolRecord] = []
            for call in calls {
                let record = await perform(call, userApproved: call.id == approvedCallID, approvalDigest: approvalDigest)
                records.append(record)
                if let skillName = record.skillLoaded {
                    applySkillState(for: skillName)
                }
            }
            return records
        }
        if calls.count <= 1 {
            return await withTaskGroup(of: ToolRecord.self) { group in
                for call in calls {
                    group.addTask { await self.perform(call, userApproved: call.id == approvedCallID, approvalDigest: approvalDigest) }
                }
                var collected: [ToolRecord] = []
                for await record in group { collected.append(record) }
                return collected
            }
        }
        // 带 index 的元组保证写回顺序与模型发起顺序一致（轨迹可读性）
        let indexed: [(Int, ToolRecord)] = await withTaskGroup(of: (Int, ToolRecord).self) { group in
            for (index, call) in calls.enumerated() {
                group.addTask { (index, await self.perform(call)) }
            }
            var collected: [(Int, ToolRecord)] = []
            for await pair in group { collected.append(pair) }
            return collected.sorted { $0.0 < $1.0 }
        }
        return indexed.map(\.1)
    }

    /// 串行写回：消息、轨迹、指纹计数、技能收敛、无进展统计。
    /// 挂起记录的 message 是占位文本，恢复后由 updateToolResultMessage 替换
    func writeBack(_ calls: [ToolCallRaw], records: [ToolRecord]) {
        for (call, record) in zip(calls, records) {
            messages.append(record.message)
            publishTrace(record.entry)
            if record.suspension == nil {
                closeChildCheckpoint(callID: call.id, result: record.entry.evidence?.delegation)
            }
            // 循环检测指纹计数（串行写回阶段执行，避免并发竞争）
            callFingerprintCounts[Self.fingerprint(of: call), default: 0] += 1
            HubLogger.shared.info("Dispatcher tool \(record.entry.toolName) \(record.succeeded ? "OK" : "FAILED") in \(String(format: "%.2f", record.entry.duration))s")
            // 技能脚本回执：完成判定只看实际执行结果与产物文件校验，不从模型措辞猜路径
            if call.name == "skill_run_script", let step = SkillScriptReceipt.from(call, record: record.entry) {
                stateLock.withLock {
                    _skillScriptReceipts.removeAll { $0.isSameStep(as: step) }
                    _skillScriptReceipts.append(step)
                    _skillCompletionReceipt = Self.finalAssessment(receipts: _skillScriptReceipts, receipt: _legacyCompletion)
                }
            }
            if let skillName = record.skillLoaded {
                applySkillState(for: skillName)
                appendThought(Self.skillActivationNote(
                    skillName: skillName,
                    restrictedTools: restrictedToolNames,
                    declaration: skillAllowedTools[skillName] ?? .undeclared,
                    workspace: activeSkillWorkspace,
                    workspaceError: activeSkillWorkspaceError,
                    defaultWriteRoots: fileAreaPolicy?.defaultWriteRoots
                ))
            }
        }
        // 无进展统计：本轮全部失败 → 计数递增；任一成功 → 清零
        if !records.isEmpty {
            if records.allSatisfy({ !$0.succeeded }) {
                consecutiveFailedRounds += 1
            } else {
                consecutiveFailedRounds = 0
            }
        }
    }

    /// 挂起的调用恢复完成：用真实结果替换占位 toolResult 并记录轨迹
    func finishSuspendedCall(_ item: PendingCall, result: String, succeeded: Bool = true,
                                     delegation: DelegatedRunResult? = nil) {
        var finalResult = result
        let finalSucceeded = succeeded && (delegation == nil || delegation?.status == .finished)
        let evidence = delegation.map { ToolExecutionEvidence(delegation: $0) }
        if let tool = toolsByName[item.call.name],
           tool.sideEffectClass(argumentsJSON: item.call.argumentsJSON) != .readOnly,
           let journal = operationJournal {
            let scope = taskExecutionScope
            let space = scope?.space ?? executionContext?.space ?? artifactStore?.space ?? .personal
            let runID = scope?.runID ?? executionContext?.runID ?? artifactRunID
            let binding = journal.explicitBinding ?? OperationJournal.Binding(runID: runID, space: space)
            let identity = OperationJournal.CallIdentity(binding: binding, modelStep: stepsUsed,
                toolName: item.call.name, argumentsJSON: item.call.argumentsJSON)
            // The intent was persisted before the outer tool started. Complete
            // that exact entry only after the final inner result replaces the
            // placeholder; a second suspension leaves it unresolved.
            guard journal.acceptsEngine(runID: runID, space: space),
                  journal.cachedOutcome(operationID: item.call.id, identity: identity) == .unresolved,
                  journal.recordReceipt(operationID: item.call.id, result: result, succeeded: finalSucceeded, evidence: evidence) else {
                stateLock.withLock { _journalUnavailable = true }
                finalResult += "\n[The parent tool result could not be journaled. Manual recovery is required.]"
                updateToolResultMessage(callId: item.call.id, text: Self.modelClippedResult(finalResult))
                publishTrace(DispatcherTraceEntry(toolName: item.call.name,
                    argumentsPreview: Self.preview(item.call.argumentsJSON), resultPreview: Self.preview(finalResult),
                    argumentsFull: Self.fullText(item.call.argumentsJSON), resultFull: Self.fullText(finalResult),
                    duration: 0, succeeded: false, evidence: evidence))
                return
            }
        }
        updateToolResultMessage(callId: item.call.id, text: delegation == nil ? Self.modelClippedResult(finalResult) : finalResult)
        publishTrace(DispatcherTraceEntry(
            toolName: item.call.name,
            argumentsPreview: Self.preview(item.call.argumentsJSON),
            resultPreview: Self.preview(finalResult),
            argumentsFull: Self.fullText(item.call.argumentsJSON),
            resultFull: Self.fullText(finalResult),
            duration: 0,
            succeeded: finalSucceeded, evidence: evidence
        ))
        closeChildCheckpoint(callID: item.call.id, result: delegation)
        HubLogger.shared.info("Dispatcher tool \(item.call.name) resumed after user confirmation")
    }

    /// 按 toolCallId 替换占位的 toolResult 文本（挂起恢复闭环）
    func updateToolResultMessage(callId: String, text: String) {
        stateLock.withLock {
            guard let batch = _messages.lastIndex(where: { $0.role == .assistant && !$0.toolCalls.isEmpty }),
                  _messages[batch].toolCalls.contains(where: { $0.id == callId }),
                  let index = _messages[(batch + 1)...].lastIndex(where: { $0.role == .toolResult && $0.toolCallId == callId })
            else { return }
            _messages[index].text = text
        }
    }

    /// 预算/前置守卫的统一拒绝记录（不执行工具，仍写入轨迹）。
    func rejectedToolRecord(
        _ call: ToolCallRaw,
        message: String,
        start: Date,
        evidence: ToolExecutionEvidence? = nil
    ) -> ToolRecord {
        ToolRecord(
            message: EngineMessage(role: .toolResult, text: message, toolCallId: call.id),
            entry: DispatcherTraceEntry(
                toolName: call.name,
                argumentsPreview: Self.preview(call.traceArguments),
                resultPreview: Self.preview(message),
                argumentsFull: Self.fullText(call.traceArguments),
                resultFull: Self.fullText(message),
                duration: Date().timeIntervalSince(start),
                succeeded: false, evidence: evidence
            ),
            skillLoaded: nil,
            succeeded: false,
            suspension: nil
        )
    }
}
