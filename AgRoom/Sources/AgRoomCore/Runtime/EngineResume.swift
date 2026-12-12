import Foundation
import CryptoKit

extension DispatcherEngine {

    /// 从快照恢复并继续工具循环（App 退出 → 守护进程接管场景）：
    /// 消息上下文原样回灌，已执行的工具调用不会重跑；被打断的模型请求重发。
    /// 与 run(userMessage:) 互斥——同一引擎实例串行驱动
    public func run(fromSnapshot snapshot: EngineRunSnapshot) async throws -> DispatcherOutcome {
        guard provider?.isImageGenerationModel(for: config) != true else { throw ImageGenerationError.cannotResume }
        guard !snapshot.requiresManualToolRecovery else {
            throw LLMError.configurationError(reason: Self.journalPendingBatchError)
        }
        if let journal = operationJournal {
            let space = executionContext?.space ?? artifactStore?.space ?? journal.binding?.space ?? .personal
            let runID = executionContext?.runID ?? artifactRunID
            guard journal.acceptsEngine(runID: runID, space: space) else {
                throw LLMError.configurationError(reason: Self.journalIdentityError)
            }
        }
        if let spec = snapshot.contextReport?.executionSpec {
            guard !snapshot.messages.isEmpty else { throw TurnArrangementError.missingReceipt }
            try checkArrangement(spec, resolved: spec.isResolved(by: snapshot.trace))
        }
        let restoredSkills = Self.restoredSkillEvidence(snapshot)
        var restoredMessages = snapshot.messages.map(\.toEngineMessage)
        if let last = restoredMessages.indices.last, restoredMessages[last].hostToolDiscovery == true,
           let digest = snapshot.pinnedUserDigest,
           let start = restoredMessages[..<last].lastIndex(where: { $0.role == .user && ResponsesContextWindow.digest($0.text) == digest }) {
            let receipt = restoredMessages[last].text
            let candidate = last > start + 1 && restoredMessages[last - 1].role == .assistant &&
                restoredMessages[last - 1].toolCalls.isEmpty && snapshot.contextReport?.sourceMismatchRecovery != true
                ? restoredMessages[last - 1].text : nil
            restoredMessages[last] = .init(role: .user, text: "[Continue the same task]\n" + restoredMessages[start].text)
            restoredMessages[last].discoveryRetry = .init(metadata: receipt, candidate: candidate, priorTraceCount: snapshot.trace.count)
        }
        stateLock.withLock {
            _runStarted = true
            _isDirectCommand = false
            _messages = restoredMessages
            _signedToolFace = snapshot.signedToolFace
            _restoredPublishedToolFace = snapshot.deferredToolFace.map { face in
                appendingDisclosures(snapshot.disclosedToolNames ?? [], to: face.filter { toolsByName[$0.name] != nil })
            }
            _pinnedUserDigest = snapshot.pinnedUserDigest
            _completedProviderTurn = nil
            if let report = snapshot.contextReport { _requestReport = report }
            else { _requestReport.executionSpec = nil; _requestReport.teamTaskID = nil }
            if toolCatalog != nil { _requestReport.toolDisclosure = snapshot.contextReport?.toolDisclosure }
            _trace = snapshot.trace
            _skillScriptReceipts = restoredSkills.steps
            _legacyCompletion = restoredSkills.legacy
            _skillCompletionReceipt = snapshot.completion
            _childCheckpoints = [:] // Recovery above only accepts a completed parent/child boundary.
            _thoughts = snapshot.thoughts
            _reasoningTokenUsage = snapshot.reasoningTokenUsage ?? ReasoningTokenUsage()
            if snapshot.reasoningTokenUsage == nil, snapshot.stepsUsed > 0 {
                _reasoningTokenUsage.record(nil)
            }
            _stepsUsed = snapshot.stepsUsed
            _totalTokens = snapshot.totalTokens
            _totalInputTokens = snapshot.totalInputTokens
            _totalOutputTokens = snapshot.totalOutputTokens
            _usageReplies = 0; _usageComplete = false
            _budgetFailure = nil; _stepLimitReached = false
            _callFingerprintCounts = snapshot.callFingerprintCounts
            _consecutiveFailedRounds = snapshot.consecutiveFailedRounds
            _restrictedToolNames = snapshot.restrictedToolNames
            _activeSkillName = snapshot.activeSkillName
            _activeSkillWorkspace = snapshot.activeSkillWorkspace
            _activeSkillWorkspaceError = snapshot.activeSkillWorkspaceError
            _subtaskWriteRoots = snapshot.subtaskWriteRoots ?? fileAreaPolicy?.subtaskWriteRoots
            _loopNoticeInjected = snapshot.loopNoticeInjected
            _codingRepairAttempts = min(2, max(0, snapshot.codingRepairAttempts ?? 0))
            _toolDiscoveryRecoveryAttempts = min(1, max(0, snapshot.toolDiscoveryRecoveryAttempts ?? 0))
            _requestedReadSource = snapshot.requestedReadSource
            _rejectedOperations = snapshot.rejectedOperations ?? []
            _expectsSavedMailDraft = snapshot.expectsSavedMailDraft ?? false
            mailSelectionLock.withLock { clarifiedMailURL = snapshot.clarifiedMailURL }
            _pendingCalls = []
            _journalUnavailable = snapshot.journalUnavailable
            _inFlightToolCallIds = snapshot.pendingToolCallIds
            _inputArtifactVersionIDs = Array((snapshot.inputArtifactVersionIDs ?? _inputArtifactVersionIDs).prefix(32))
        }
        // 上一轮有副作用工具在「无日志」状态下被拒绝执行：结果不可判定，转人工，不重放
        if snapshot.journalUnavailable {
            throw LLMError.configurationError(reason: Self.journalUnavailableError)
        }
        // 旧快照中的 preApprovedTools 只用于兼容解码，不再恢复为免确认授权。
        roundAuthorizations.replace(with: [])
        toolCatalog?.reset(restricted: restrictedToolNames.map { $0.union(Self.skillNavigationTools) })
        return try await loop()
    }

    /// 用户确认后恢复执行（便捷入口：批准/拒绝；alwaysAllow=「本轮允许此范围」；
    /// persistRule=「始终允许 …」——写入持久规则）
    public func resume(
        approved: Bool,
        alwaysAllow: Bool = false,
        persistRule: Bool = false
    ) async throws -> DispatcherOutcome {
        guard let approvalID = pendingApprovalID else { return try await resume(.cancelled) }
        return try await resume(.confirmed(
            approvalID: approvalID,
            approved: approved,
            alwaysAllow: alwaysAllow,
            persistRule: persistRule
        ))
    }

    /// 恢复执行（结构化输入）：确认流的批准/拒绝、表单作答、取消作答。
    /// .approved=false / .cancelled 时：普通确认类写回拒绝结果；
    /// 工具内部挂起类把决定交给子流程（子代理引擎据此产出最终解释文本）。
    /// 恢复过程中可能再次产生挂起（多阶段确认链/连续提问），此时继续返回对应挂起结果
    public func resume(_ input: ResumeInput) async throws -> DispatcherOutcome {
        if stateLock.withLock({ _isDirectCommand }) {
            try Task.checkCancellation()
            guard !authorizationState.snapshot.revoked else { throw CancellationError() }
        }
        // Production review receipts bind the freshly reviewed evidence and shared
        // task generation, including requests forwarded from a suspended child.
        if case .autoApproved(let callID, let generation?, let digest?) = input {
            guard canAutoApprove,
                  let request = pendingAutoReviewRequest(),
                  request.callId == callID,
                  request.authorizationGeneration == generation,
                  request.callDigest == digest else {
                if let pending = pendingConfirmationOutcome() { return pending }
                return .finished(text: "", thoughts: thoughts, trace: trace,
                    tokens: totalTokens, inputTokens: totalInputTokens, outputTokens: totalOutputTokens,
                    completion: try await assessTaskCompletion())
            }
        }
        // 原子取出挂起队列：并发重复 resume 只有一个能拿到，避免双重执行
        let pending = stateLock.withLock { () -> [PendingCall] in
            let calls = _pendingCalls
            _pendingCalls = []
            if !calls.isEmpty { _inFlightToolCallIds = calls.map(\.call.id) }
            return calls
        }
        guard !pending.isEmpty else {
            return .finished(
                text: "", thoughts: thoughts, trace: trace,
                tokens: totalTokens, inputTokens: totalInputTokens, outputTokens: totalOutputTokens,
                completion: try await assessTaskCompletion()
            )
        }
        // 确认恢复同样属于工具批：自动/人工批准或内层续跑途中都不能退出移交。
        defer {
            stateLock.withLock {
                _inFlightToolCallIds = []
                clearPairedChildrenLocked()
            }
            publishCheckpoint()
        }
        guard publishCheckpoint() else {
            throw LLMError.configurationError(reason: Self.journalUnavailableError)
        }

        // 逐项处理：每次只处理用户看到的那一项（队首），其余保留排队。
        // 确认卡只展示一项，「批准」就只批准这一项——不会连带放行队列里的其他待确认调用
        let head = pending[0]
        var input = input
        if case .confirmed(let approvalID, let approved, let allow, let persist) = input {
            guard head.approvalID == approvalID else {
                stateLock.withLock { _pendingCalls = pending }
                return suspensionOutcome(for: head)
            }
            input = .approved(approved: approved, alwaysAllow: allow, persistRule: persist)
        } else if case .approved = input {
            // 无身份的旧输入只供已验证的内部挂起回调消费，不能直接驱动引擎。
            stateLock.withLock { _pendingCalls = pending }
            return suspensionOutcome(for: head)
        }
        let rest = Array(pending.dropFirst())
        var nextPending: [PendingCall] = []
        var executedCalls: [ToolCallRaw] = []

        switch head.kind {
        case .approval:
            // 批准 → 执行（执行中可能产生新的工具内部挂起）；
            // 拒绝/取消 → 写回拒绝结果（表单类输入对确认卡无意义，按拒绝处理）
            var isApproved: Bool
            let alwaysAllow: Bool
            let persistRule: Bool
            switch input {
            case .approved(let approved, let allow, let persist):
                isApproved = approved
                let durations = head.requirement?.availableApprovalDurations ?? [.once]
                alwaysAllow = allow && durations.contains(.round)
                persistRule = persist && durations.contains(.persistent)
            case .autoApproved(let callId, let generation, let digest):
                // 自动放行提交：复核队首调用 ID、资格与授权世代。
                // 关闭自动审核、停止或换工作区后，迟到的审核结果不能放行。
                let currentGeneration = authorizationGeneration
                guard head.call.id == callId,
                      head.call.name != "shell_run" || (generation != nil && digest != nil),
                      (generation ?? head.authorizationGeneration) == currentGeneration,
                      canAutoApprove,
                      Self.isAutoReviewEligible(head.call, toolsByName: toolsByName) else {
                    stateLock.withLock { _pendingCalls = pending }
                    return suspensionOutcome(for: head)
                }
                isApproved = true
                alwaysAllow = false
                persistRule = false
            case .autoRejected(let callId, let reason):
                guard head.call.id == callId else {
                    stateLock.withLock { _pendingCalls = pending }
                    return suspensionOutcome(for: head)
                }
                messages.append(EngineMessage(
                    role: .toolResult,
                    text: "Automatic review blocked this operation (\(reason)). It was not executed. Correct the arguments or explain the restriction; do not retry the same request.",
                    toolCallId: head.call.id
                ))
                executedCalls = [head.call]
                isApproved = false
                alwaysAllow = false
                persistRule = false
            case .answered, .confirmed:
                stateLock.withLock { _pendingCalls = pending }
                return suspensionOutcome(for: head)
            case .cancelled:
                isApproved = false
                alwaysAllow = false
                persistRule = false
            }
            // Only an accepted decision for this pending item can disable repair retries.
            if !isApproved {
                let identity = Self.operationDigest(head.call)
                stateLock.withLock {
                    _codingRepairAttempts = 2
                    _rejectedOperations.insert(identity)
                }
            }
            // 审批后、执行前再次核验授权上下文：脚本内容/参数/目录/策略版本变化，
            // 或文件在审批后被改写，旧批准立即失效，不能执行用户没看过的版本。
            if isApproved, head.planDigest == nil
                || Self.approvalPlanDigest(head.call, tool: toolsByName[head.call.name]) != head.planDigest {
                messages.append(EngineMessage(role: .toolResult,
                    text: "The execution plan changed after confirmation was shown. Nothing was executed; request a fresh approval.",
                    toolCallId: head.call.id))
                executedCalls = [head.call]
                isApproved = false
            }
            if isApproved, let expected = head.approvalDigest {
                let current = toolsByName[head.call.name]?.executionAuthorizationKey(
                    argumentsJSON: Self.resolvedPermissionArguments(head.call, toolsByName: toolsByName)
                )
                if current != expected {
                    let message = "The approved operation changed after the user approved it "
                        + "(script content, arguments, target directory, space, or policy version). "
                        + "It was NOT executed. Show the updated operation and ask for a fresh approval."
                    messages.append(EngineMessage(
                        role: .toolResult,
                        text: message,
                        toolCallId: head.call.id
                    ))
                    executedCalls = [head.call]
                    isApproved = false
                }
            }
            if isApproved {
                // 「始终允许 …」：把该脚本的命令前缀写成持久规则。
                // 写盘失败只记日志，不影响本次执行（下次会再问，而不是静默放行）
                if persistRule, let tool = toolsByName[head.call.name] {
                    _ = tool.persistApprovalRule(argumentsJSON: head.call.argumentsJSON)
                }
                // 「本轮允许此范围」：按该调用的「工具 + 范围」键记入本轮授权记录
                if alwaysAllow, let tool = toolsByName[head.call.name],
                   let key = tool.roundAuthorizationKey(argumentsJSON: head.call.argumentsJSON) {
                    roundAuthorizations.insert(key)
                }
                let records = await executeCalls([head.call], approvedCallID: head.call.id, approvalDigest: head.approvalDigest)
                writeBack([head.call], records: records)
                executedCalls = [head.call]
                if let record = records.first, let suspension = record.suspension {
                    nextPending.append(PendingCall(call: head.call, kind: .toolSuspension, suspension: suspension))
                }
            } else if executedCalls.isEmpty {
                messages.append(EngineMessage(
                    role: .toolResult,
                    text: "The user REJECTED this operation. Do not retry it; explain or suggest alternatives.",
                    toolCallId: head.call.id
                ))
                executedCalls = [head.call]
            }

        case .toolSuspension:
            // 工具内部挂起：把用户输入交给挂起句柄恢复子流程
            // （确认类挂起收 approved；表单类挂起收 answered/cancelled）
            if let suspension = head.suspension {
                do {
                    let resumed = try await suspension.resume(input)
                    var resultText = resumed.text
                    if head.call.name == "ask_user", resumed.next == nil, case .answered(let json) = input,
                       let scope = taskExecutionScope, scope.mailTarget == .needsClarification,
                       let url = MailTurnTarget.clarificationAnswer(json, form: suspension.request.form, space: scope.space) {
                        mailSelectionLock.withLock { clarifiedMailURL = url }
                        resultText += "\n" + MailTurnTarget.message(url).prompt
                    }
                    if resumed.next == nil {
                        switch input {
                        case .approved(false, _, _), .autoRejected, .cancelled:
                            stateLock.withLock { _codingRepairAttempts = 2 }
                        default: break
                        }
                    }
                    if let next = resumed.next {
                        // 多阶段确认链/连续提问：子流程再次挂起，继续等用户
                        updateToolResultMessage(callId: head.call.id, text: Self.suspensionPlaceholder)
                        publishTrace(DispatcherTraceEntry(
                            toolName: head.call.name,
                            argumentsPreview: Self.preview(head.call.argumentsJSON),
                            resultPreview: Self.suspensionPreview,
                            argumentsFull: Self.fullText(head.call.argumentsJSON),
                            resultFull: Self.suspensionPlaceholder,
                            duration: 0,
                            succeeded: true
                        ))
                        nextPending.append(PendingCall(call: head.call, kind: .toolSuspension, suspension: next))
                    } else {
                        finishSuspendedCall(head, result: resultText, delegation: resumed.delegation)
                    }
                } catch {
                    finishSuspendedCall(head, result: "Tool failed: \(error.localizedDescription)", succeeded: false)
                }
                executedCalls = [head.call]
            }
        }

        // 仍在排队等待用户决定的其余项（逐项确认，保留原顺序）
        nextPending.append(contentsOf: rest)

        // 刚写入的授权（「本轮允许」/「始终允许」的持久规则）对队尾同样生效：
        // 同一次回复里重复出现的同一调用已被放行时直接执行，不再逐张弹卡——
        // 否则用户选了「允许」，却还要为同一件事连点好几次
        while let approved = nextPending.first, approved.kind == .approval,
              !Self.needsConfirmation(
                  approved.call,
                  toolsByName: toolsByName,
                  authorizedKeys: roundAuthorizations.all,
                  permissionPolicy: permissionPolicy,
                  skillWorkspace: activeSkillWorkspace,
                  skillName: activeSkillName,
                  skillWorkspaceError: activeSkillWorkspaceError,
                  subtaskWriteRoots: subtaskWriteRoots,
                  workspaceAuthorizationActive: !authorizationState.snapshot.revoked,
                  taskScope: taskExecutionScope
              ) {
            nextPending.removeFirst()
            let records = await executeCalls([approved.call])
            writeBack([approved.call], records: records)
            executedCalls.append(approved.call)
            if let record = records.first, let suspension = record.suspension {
                // 执行中新产生挂起（多阶段确认链）：放回队首，继续等用户
                nextPending.insert(
                    PendingCall(call: approved.call, kind: .toolSuspension, suspension: suspension),
                    at: 0
                )
                break
            }
        }

        // 同轮多个提问表单：只保留第一个，其余立即写回拒绝（一次只问一张表单）
        nextPending = dedupFormSuspensions(nextPending)

        // 队列仍非空（本项新产生的挂起，或后续待确认项）→ 继续等待用户
        if let first = nextPending.first {
            stateLock.withLock { _pendingCalls = nextPending }
            return suspensionOutcome(for: first)
        }

        if stateLock.withLock({ _isDirectCommand }) { return try await directCommandOutcome() }
        if let outcome = try await finishArrangedTeamFailure() { return outcome }
        if let stalled = try await postRoundHousekeeping(executed: executedCalls) {
            return stalled
        }
        return try await loop()
    }
}
