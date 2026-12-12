import Foundation
import CryptoKit

extension DispatcherEngine {

    /// 执行单个工具调用（纯函数：只读共享配置，产出记录，不直接改引擎状态）
    func perform(_ call: ToolCallRaw, userApproved: Bool = false, approvalDigest: String? = nil) async -> ToolRecord {
        let start = Date()
        if wasRejected(call) {
            return rejectedToolRecord(call, message: "Blocked: this operation was already rejected in this run. Nothing was executed.", start: start)
        }
        if let expected = sourcePrerequisite(for: call) {
            return rejectedToolRecord(call, message: "A verified result from \(expected.rawValue) is required before this action. Read the selected source or clarify with the user. Nothing was executed.",
                start: start, evidence: .init(awaitingReadSource: expected))
        }

        do {
            try executionContext?.checkDeadline()
        } catch {
            if let error = error as? BudgetError { stateLock.withLock { _budgetFailure = error } }
            return rejectedToolRecord(
                call,
                message: "Blocked by task deadline: \(error.localizedDescription)",
                start: start
            )
        }
        // 工具调用在**调度时**计数，不等 Worker 返回后才统计；并发调用共享同一账本。
        if let budgetLedger {
            do {
                try await budgetLedger.recordToolCall()
            } catch {
                if let error = error as? BudgetError { stateLock.withLock { _budgetFailure = error } }
                return rejectedToolRecord(
                    call,
                    message: "Blocked by task budget: \(error.localizedDescription)",
                    start: start
                )
            }
        }

        // allowed-tools 收敛后的执行守卫：模型即使调用了未暴露的工具也在此拦截
        if let restricted = restrictedToolNames,
           !Self.skillNavigationTools.contains(call.name),
           !restricted.contains(call.name) {
            let blocked = "Blocked: tool '\(call.name)' is not declared in the active skill's allowed-tools. "
                + "Only explicitly declared tools and skill navigation are available while this skill is active."
            return ToolRecord(
                message: EngineMessage(role: .toolResult, text: blocked, toolCallId: call.id),
                entry: DispatcherTraceEntry(
                    toolName: call.name,
                    argumentsPreview: Self.preview(call.traceArguments),
                    resultPreview: blocked,
                    argumentsFull: Self.fullText(call.traceArguments),
                    resultFull: blocked,
                    duration: Date().timeIntervalSince(start),
                    succeeded: false
                ),
                skillLoaded: nil,
                succeeded: false,
                suspension: nil
            )
        }

        guard let tool = toolsByName[call.name] else {
            let unknown = "Unknown tool: \(call.name)"
            return ToolRecord(
                message: EngineMessage(role: .toolResult, text: unknown, toolCallId: call.id),
                entry: DispatcherTraceEntry(
                    toolName: call.name,
                    argumentsPreview: Self.preview(call.traceArguments),
                    resultPreview: unknown,
                    argumentsFull: Self.fullText(call.traceArguments),
                    resultFull: unknown,
                    duration: Date().timeIntervalSince(start),
                    succeeded: false
                ),
                skillLoaded: nil,
                succeeded: false,
                suspension: nil
            )
        }

        do {
            try tool.validateArguments(argumentsJSON: Self.resolvedPermissionArguments(call, toolsByName: toolsByName))
        } catch let failure as ComputerDiagnostic {
            return rejectedToolRecord(call, message: failure.localizedDescription, start: start)
        } catch let failure as ToolExecutionFailure {
            return rejectedToolRecord(call, message: failure.message, start: start)
        } catch {
            return rejectedToolRecord(call, message: "Invalid tool arguments: \(error.localizedDescription)", start: start)
        }

        // 任务范围守卫：能力、目录身份与写目标。它早于模式与确认执行，
        // 停止/换工作区/任务范围失效后，迟到的批准也不能落盘。
        if let denial = Self.taskScopeDenial(
            scope: taskExecutionScope, toolName: call.name, argumentsJSON: call.argumentsJSON,
            permissionClass: tool.permissionClass(argumentsJSON: call.argumentsJSON),
            writeTargets: tool.writeTargets(argumentsJSON: Self.resolvedPermissionArguments(call, toolsByName: toolsByName)),
            readTargets: tool.readTargets(argumentsJSON: call.argumentsJSON)
        ) {
            return rejectedToolRecord(call, message: denial.message, start: start)
        }

        // 权限模式守卫：拒绝先于执行、确认与授权。确认流放行、自动审核或
        // 「本轮允许」都不能越过会话模式；拒绝结果直接作为 toolResult 回填。
        if let permissionPolicy {
            let argumentsJSON = Self.resolvedPermissionArguments(call, toolsByName: toolsByName)
            let verdict = Self.permissionVerdict(
                for: call,
                tool: tool,
                argumentsJSON: argumentsJSON,
                permissionPolicy: permissionPolicy,
                skillWorkspace: activeSkillWorkspace,
                skillName: activeSkillName,
                skillWorkspaceError: activeSkillWorkspaceError,
                subtaskWriteRoots: subtaskWriteRoots
            )
            if let verdict, case .deny(let denial) = verdict {
                HubLogger.shared.info(
                    "Permission mode \(permissionPolicy.mode.rawValue) denied tool \(call.name) "
                        + "(reason: \(denial.reason.rawValue))"
                )
                onPermissionDenied?(PermissionDenialEvent(
                    callId: call.id,
                    toolName: call.name,
                    reason: denial.reason,
                    mode: permissionPolicy.mode,
                    message: denial.message
                ))
                return ToolRecord(
                    message: EngineMessage(role: .toolResult, text: denial.message, toolCallId: call.id),
                    entry: DispatcherTraceEntry(
                        toolName: call.name,
                        argumentsPreview: Self.preview(call.traceArguments),
                        resultPreview: Self.preview(denial.message),
                        argumentsFull: Self.fullText(argumentsJSON),
                        resultFull: Self.fullText(denial.message),
                        duration: Date().timeIntervalSince(start),
                        succeeded: false
                    ),
                    skillLoaded: nil,
                    succeeded: false,
                    suspension: nil
                )
            }
        }

        // 文件区写权限守卫：以工具自己声明的写目标为准，四层范围取交集。
        // 与 allowed-tools 收敛同理：确认流放行也不能越过范围校验。
        if let policy = fileAreaPolicy {
            let argumentsJSON = Self.resolvedPermissionArguments(call, toolsByName: toolsByName)
            let targets = tool.writeTargets(argumentsJSON: argumentsJSON)
            if let violation = policy.writeViolation(
                targets: targets,
                skillName: activeSkillName,
                skillWorkspace: activeSkillWorkspace,
                subtaskRoots: subtaskWriteRoots
            ) {
                return ToolRecord(
                    message: EngineMessage(role: .toolResult, text: violation, toolCallId: call.id),
                    entry: DispatcherTraceEntry(
                        toolName: call.name,
                        argumentsPreview: Self.preview(call.traceArguments),
                        resultPreview: Self.preview(violation),
                        argumentsFull: Self.fullText(call.traceArguments),
                        resultFull: Self.fullText(violation),
                        duration: Date().timeIntervalSince(start),
                        succeeded: false
                    ),
                    skillLoaded: nil,
                    succeeded: false,
                    suspension: nil
                )
            }
        }

        // 确定性规则自动批准只写可展开记录，不弹成功提示。
        if !userApproved, !authorizationState.snapshot.revoked,
           let scope = taskExecutionScope,
           !tool.requiresHardConfirmation(argumentsJSON: call.argumentsJSON),
           tool.approvalRoute(argumentsJSON: call.argumentsJSON) == .deterministic {
            let resolved = Self.resolvedPermissionArguments(call, toolsByName: toolsByName)
            let roundKey = tool.roundAuthorizationKey(argumentsJSON: resolved)
            if roundKey == nil || !roundAuthorizations.contains(roundKey!) {
                let base = ConfirmationRequirement(
                    kind: .normal,
                    scope: tool.confirmationScope,
                    hardReason: nil,
                    roundKey: nil,
                    presentation: tool.approvalPresentation(argumentsJSON: resolved)
                )
                if let request = Self.automaticApprovalRequest(
                    call,
                    tool: tool,
                    argumentsJSON: resolved,
                    requirement: base,
                    taskScope: scope,
                    permissionPolicy: permissionPolicy
                ) {
                    onAutomaticApproval?(AutomaticApprovalEvent(
                        callId: call.id,
                        toolName: call.name,
                        reason: "deterministic_rule",
                        route: .deterministic,
                        taskID: scope.id.uuidString,
                        taskScopeDigest: scope.digest,
                        callDigest: request.callDigest
                    ))
                }
            }
        }

        // 副作用执行日志：非只读工具执行前落 intent、执行后落回执。
        // 已有回执 → 直接复用保存结果，绝不重放（守护进程崩溃恢复路径）
        var result: String
        var succeeded: Bool
        var suspension: ToolSuspension?
        let journal = operationJournal
        let permittedSideEffectClass = tool.sideEffectClass(argumentsJSON: call.argumentsJSON)
        let journaled = journal != nil && permittedSideEffectClass != .readOnly
        let operationID = call.id
        let store = artifactStore ?? ToolArtifactCapture.current?.store
        let scope = taskExecutionScope
        let artifactSpace = scope?.space ?? executionContext?.space ?? store?.space ?? .personal
        let engineRunID = scope?.runID ?? executionContext?.runID ?? artifactRunID
        let journalBinding = journal?.explicitBinding
            ?? OperationJournal.Binding(runID: engineRunID, space: artifactSpace)
        let journalIdentity = OperationJournal.CallIdentity(
            binding: journalBinding, modelStep: stepsUsed,
            toolName: call.name, argumentsJSON: call.argumentsJSON
        )
        let cachedOutcome: OperationJournal.CachedOutcome = {
            guard journaled, let journal else { return .missing }
            guard journal.acceptsEngine(runID: engineRunID, space: artifactSpace) else {
                return .identityMismatch
            }
            return journal.cachedOutcome(operationID: operationID, identity: journalIdentity)
        }()
        let parentOrigin = artifactParentOrigin?.space == artifactSpace ? artifactParentOrigin : nil
        let childWriter: ToolArtifactCapture.ChildCheckpointWriter?
        if tool is AgentTool {
            let parentSession = scope?.sessionID ?? executionContext?.sessionID ?? parentOrigin?.sessionID
            let wireCall = stateLock.withLock {
                _messages.last(where: { $0.role == .assistant })?.toolCalls.first(where: { $0.id == call.id })
            } ?? call
            let wire = OperationJournal.CallIdentity(binding: journalBinding, modelStep: journalIdentity.modelStep,
                toolName: wireCall.name, argumentsJSON: wireCall.argumentsJSON)
            childWriter = { [weak self] agentID, childRunID, snapshot, result in
                guard let self else { return false }
                let accepted = self.stateLock.withLock {
                    guard !self._journalUnavailable, self._inFlightToolCallIds.contains(call.id) else { return false }
                    self._childCheckpoints[call.id] = ChildRunCheckpoint(parent: journalBinding, parentSessionID: parentSession,
                        parentStep: journalIdentity.modelStep, parentCallID: call.id, parentToolName: call.name,
                        wireToolName: wire.toolName, wireArgumentsDigest: wire.argumentDigest,
                        parentArgumentsDigest: journalIdentity.argumentDigest, agentID: agentID,
                        childRunID: childRunID, snapshot: snapshot, result: result)
                    return true
                }
                return accepted && self.publishCheckpoint()
            }
        } else { childWriter = nil }
        let teamStarted: (@Sendable (UUID) -> Void)?
        if tool is TeamRunTool {
            teamStarted = { [weak self] id in
                guard let self else { return }
                let handler: (@MainActor (UUID) -> Void)? = self.stateLock.withLock {
                    guard self._inFlightToolCallIds.contains(call.id) else { return nil }
                    self._requestReport.teamTaskID = id
                    return self._onTeamTaskStarted
                }
                if let handler {
                    Task { @MainActor in handler(id) }
                }
            }
        } else { teamStarted = nil }
        let capture = ToolArtifactCapture(store: store, origin: .init(space: artifactSpace,
            sessionID: scope?.sessionID ?? executionContext?.sessionID ?? parentOrigin?.sessionID,
            runID: scope?.runID ?? executionContext?.runID ?? artifactRunID,
            workspaceID: scope?.workspaceID?.uuidString ?? parentOrigin?.workspaceID,
            operationID: call.id, tool: call.name, inputVersionIDs: stateLock.withLock { _inputArtifactVersionIDs },
            writeRootIdentities: scope?.writeRootIdentities ?? parentOrigin?.writeRootIdentities ?? [:]),
            mailTarget: scope?.mailTarget, executionSpec: stateLock.withLock { _requestReport.executionSpec },
            teamStarted: teamStarted, checkpointChild: childWriter)
        var restoredArtifacts: [TaskArtifact] = []
        if permittedSideEffectClass != .readOnly && isJournalUnavailable {
            result = Self.journalHaltedError
            succeeded = false
        } else if case .saved(let cachedResult, let cachedSucceeded) = cachedOutcome {
            // 复用已保存结果，但**沿用保存的成败**：不能把失败回执重标成成功
            result = cachedResult
            succeeded = cachedSucceeded
            capture.evidence = journal?.evidence(operationID: operationID, identity: journalIdentity)
            if let delegation = capture.evidence?.delegation, let completeText = try? delegation.modelText() {
                result = completeText
            }
            if let store {
                do { restoredArtifacts = try await store.artifacts(runID: capture.origin.runID, operationID: operationID) }
                catch { result += "\n[Saved artifact versions could not be loaded. The operation was not repeated.]"; succeeded = false }
            }
        } else if cachedOutcome == .identityMismatch || cachedOutcome == .unresolved {
            stateLock.withLock { _journalUnavailable = true }
            result = Self.journalIdentityError
            succeeded = false
        } else if journaled,
                  !Self.persistIntent(journal: journal, operationID: operationID, identity: journalIdentity) {
            // intent 写不进磁盘：**不执行**有副作用的工具。
            //
            // 只写内存就执行，进程在工具执行期间退出会留下「做了但无记录」的窗口：
            // 恢复时既无法判定是否已执行，也无法阻止重放（重复发信、重复删除）。
            // 这里给出终态指引，并置位 `_journalUnavailable`，让恢复路径转人工处置。
            stateLock.withLock { _journalUnavailable = true }
            result = Self.journalUnavailableError
            succeeded = false
        } else {
            var codingPaths: [String] = []
            do {
                // Capture identity BEFORE consulting reusable authority. A concurrent browser read
                // must not replace a navigation with a new action between the final policy check
                // and execute, then receive a freshly minted execution identity for that action.
                let executionIdentity = approvalDigest ?? tool.executionAuthorizationKey(argumentsJSON: call.argumentsJSON)
                guard !authorizationState.snapshot.revoked else { throw CancellationError() }
                // 自动命中规则和本轮授权也须在实际执行时仍然有效。
                if !userApproved, Self.needsConfirmation(call, toolsByName: toolsByName,
                    authorizedKeys: roundAuthorizations.all, permissionPolicy: permissionPolicy,
                    skillWorkspace: activeSkillWorkspace, skillName: activeSkillName,
                    skillWorkspaceError: activeSkillWorkspaceError, subtaskWriteRoots: subtaskWriteRoots,
                    workspaceAuthorizationActive: !authorizationState.snapshot.revoked, taskScope: taskExecutionScope) {
                    throw ToolExecutionFailure(message: "The authorization changed before execution. Nothing was executed; request a fresh approval.")
                }
                if let codingTask {
                    codingPaths = try await codingTask.prepareMutation(name: call.name,
                        arguments: Self.resolvedPermissionArguments(call, toolsByName: toolsByName))
                }
                // 保存任务基线跨越 await；停止、目录替换或关闭自动审核后不能沿用旧判定。
                try Task.checkCancellation()
                guard !authorizationState.snapshot.revoked else { throw CancellationError() }
                let resolvedArguments = Self.resolvedPermissionArguments(call, toolsByName: toolsByName)
                if case .deny(let denial) = Self.permissionVerdict(for: call, tool: tool, argumentsJSON: resolvedArguments,
                    permissionPolicy: permissionPolicy, skillWorkspace: activeSkillWorkspace, skillName: activeSkillName,
                    skillWorkspaceError: activeSkillWorkspaceError, subtaskWriteRoots: subtaskWriteRoots) {
                    throw ToolExecutionFailure(message: denial.message)
                }
                if let denial = Self.taskScopeDenial(scope: taskExecutionScope, toolName: call.name, argumentsJSON: resolvedArguments,
                    permissionClass: tool.permissionClass(argumentsJSON: call.argumentsJSON),
                    writeTargets: tool.writeTargets(argumentsJSON: resolvedArguments), readTargets: tool.readTargets(argumentsJSON: resolvedArguments)) {
                    throw ToolExecutionFailure(message: denial.message)
                }
                if !userApproved, Self.needsConfirmation(call, toolsByName: toolsByName,
                    authorizedKeys: roundAuthorizations.all, permissionPolicy: permissionPolicy,
                    skillWorkspace: activeSkillWorkspace, skillName: activeSkillName,
                    skillWorkspaceError: activeSkillWorkspaceError, subtaskWriteRoots: subtaskWriteRoots,
                    workspaceAuthorizationActive: !authorizationState.snapshot.revoked, taskScope: taskExecutionScope) {
                    throw ToolExecutionFailure(message: "The authorization changed during task preparation. Nothing was executed; request a fresh approval.")
                }
                if let executionIdentity,
                   tool.executionAuthorizationKey(argumentsJSON: call.argumentsJSON) != executionIdentity {
                    throw ToolExecutionFailure(message: "The observed operation changed during authorization checks. Nothing was executed; request a fresh approval.")
                }
                result = try await ToolArtifactCapture.$current.withValue(capture) {
                    try await tool.execute(argumentsJSON: call.argumentsJSON,
                        authorizationKey: executionIdentity,
                        permittedSideEffectClass: permittedSideEffectClass)
                }
                succeeded = capture.evidence?.delegation.map { $0.status == .finished } ?? true
            } catch let error as ToolSuspensionError {
                // 工具内部挂起（子代理确认透传）：execute 返回值无意义，恢复后才有真实结果
                suspension = error.suspension
                result = ""
                succeeded = true
            } catch let failure as ComputerDiagnostic {
                result = failure.localizedDescription
                succeeded = false
                HubLogger.shared.warning("Desktop failure: reason=\(failure.reason.rawValue) stage=\(failure.stage.rawValue) ax=\(failure.ax_error.map(String.init) ?? "none")")
            } catch let failure as InteractionError {
                result = failure.localizedDescription
                succeeded = false
            } catch let failure as ToolExecutionFailure {
                // 命令已执行但退出码非零：保留输出，同时让轨迹反映失败
                result = failure.message
                succeeded = false
            } catch {
                result = "Tool failed: \(error.localizedDescription)"
                succeeded = false
            }
            if !succeeded, capture.evidence?.sourceReceipt == nil, let source = ToolSourceReceipt.source(for: call.name) {
                var evidence = capture.evidence ?? ToolExecutionEvidence()
                evidence.sourceReceipt = .init(source, .failed)
                capture.evidence = evidence
            }
            if let codingTask, !codingPaths.isEmpty, suspension == nil {
                let invalidated = Set(codingPaths)
                stateLock.withLock {
                    for index in (_requestReport.repositoryEvidence ?? []).indices {
                        if invalidated.contains(_requestReport.repositoryEvidence?[index].path ?? "") {
                            _requestReport.repositoryEvidence?[index].invalidated = true
                        }
                    }
                }
                do {
                    try await codingTask.finishMutation(paths: codingPaths, name: call.name, result: result)
                } catch {
                    result += "\n[Task history could not be finalized. The file operation may already have happened. Do not replay it; inspect the files and task recovery records.]"
                    succeeded = false
                    HubLogger.shared.error("Coding change history could not be finalized")
                }
            }
            // 挂起时副作用尚未真正执行：不落回执，确认后重走执行路径
            if journaled, suspension == nil {
                if journal?.recordReceipt(
                    operationID: operationID,
                    result: result,
                    succeeded: succeeded, evidence: capture.evidence
                ) == false {
                    // 回执写不进磁盘：副作用确实已执行，但崩溃后无法凭回执去重，
                    // 恢复时可能重放。置位标记让恢复路径转人工处置，而不是自动续跑。
                    stateLock.withLock { _journalUnavailable = true }
                    HubLogger.shared.error(
                        "Side-effect receipt could not be persisted for tool \(call.name); "
                            + "run requires manual recovery"
                    )
                }
            }
        }

        if capture.evidence?.requiresManualRecovery == true || capture.evidence?.delegation?.status == .recoveryRequired {
            stateLock.withLock { _journalUnavailable = true }
        }
        // 技能加载成功 → 记录技能名（写回阶段应用 allowed-tools 收敛）；
        // 工作区声明无效时把原因直接写进工具结果，模型和用户都能看到，而不是静默回退。
        var skillLoaded: String?
        if succeeded, call.name == "skill_load" {
            let skillName = ToolArguments.string(ToolArguments.parse(call.argumentsJSON), "name")
            if !skillName.isEmpty {
                skillLoaded = skillName
                if let error = fileAreaPolicy?.skillWorkspaceError(for: skillName) {
                    result += "\n\n[Permission] This skill's workspace-folder declaration is invalid: "
                        + error + " File writes are blocked while the skill is active; the engine will "
                        + "not fall back to a wider scope."
                }
            }
        }

        // 喂给模型的结果：挂起时用占位（恢复后替换）；超长截断（轨迹保留 16KB 全量）
        let modelText = suspension != nil
            ? Self.suspensionPlaceholder
            : ((toolCatalog != nil && call.name == ToolCatalog.searchName) || capture.evidence?.delegation != nil ? result
                : Self.modelClippedResult(result, limit: tool.modelResultCharacterLimit(argumentsJSON: call.argumentsJSON)))
        let traceResult = ["browser_list", "browser_read", "browser_evaluate", "computer_observe"].contains(call.name) && succeeded ? "{}" : result
        let resultPreview = suspension != nil ? Self.suspensionPreview : Self.preview(traceResult)
        let resultFull = suspension != nil ? Self.suspensionPlaceholder : Self.fullText(traceResult)

        return ToolRecord(
            message: EngineMessage(role: .toolResult, text: modelText, toolCallId: call.id,
                                   images: succeeded && suspension == nil ? capture.modelImages : []),
            entry: DispatcherTraceEntry(
                toolName: call.name,
                argumentsPreview: Self.preview(call.traceArguments),
                resultPreview: resultPreview,
                argumentsFull: Self.fullText(call.traceArguments),
                resultFull: resultFull,
                artifacts: restoredArtifacts + capture.artifacts,
                duration: Date().timeIntervalSince(start),
                succeeded: succeeded,
                inferReferences: false, evidence: capture.evidence
            ),
            skillLoaded: skillLoaded,
            succeeded: succeeded,
            suspension: suspension
        )
    }

    /// Discard a child boundary only after the paired parent result is available.
    func closeChildCheckpoint(callID: String, result: DelegatedRunResult?) {
        stateLock.withLock {
            guard let child = _childCheckpoints[callID] else { return }
            if _journalUnavailable || result?.status == .recoveryRequired {
                _journalUnavailable = true
            } else if child.result == nil {
                if child.snapshot.requiresManualToolRecovery { _journalUnavailable = true }
                else { _childCheckpoints.removeValue(forKey: callID) }
            }
        }
    }

    /// 落 intent 并确认它确实在磁盘上；重试若干次仍失败即返回 false。
    ///
    /// 重试是因为偶发写失败（磁盘瞬时忙、目录刚被创建）很常见，而一次失败就拒绝
    /// 执行整套副作用的代价过高；但**不会**在没落盘的情况下放行。
    private static func persistIntent(
        journal: OperationJournal?,
        operationID: String,
        identity: OperationJournal.CallIdentity
    ) -> Bool {
        guard let journal else { return false }
        for attempt in 0..<3 {
            if journal.recordIntent(operationID: operationID, identity: identity) {
                return true
            }
            HubLogger.shared.error(
                "Side-effect intent could not be persisted (attempt \(attempt + 1)/3) for tool \(identity.toolName)"
            )
        }
        return false
    }

    /// 副作用日志不可用时的工具结果：明确禁止模型在同一轮里重试。
    static let journalUnavailableError =
        "Tool not executed: the side-effect log could not be written to disk, so running this tool now "
        + "would leave no recoverable record of whether it ran. Do not retry this operation in this turn; "
        + "tell the user what was about to happen and ask them to retry after the disk issue is resolved."

    static let journalIdentityError =
        "Tool not executed: the side-effect log belongs to another run, space or call, or a prior "
        + "result is unresolved. Manual recovery is required; do not retry this operation in this turn."

    static let journalHaltedError =
        "Tool not executed: this run's side-effect journal requires manual recovery. "
        + "No further side-effect tools may run in this turn."

    static let journalPendingBatchError =
        "The previous tool batch has no complete result checkpoint. Manual recovery is required; "
        + "do not replay its operations."

    /// 循环检测指纹：工具名 + 归一化参数（空白差异不区分）
    static func operationDigest(_ call: ToolCallRaw) -> String {
        let data = Data(call.argumentsJSON.utf8)
        let json = try? JSONSerialization.jsonObject(with: data)
        let sorted = json.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]) }
        return ResponsesContextWindow.digest(call.name + "\u{0}" + String(decoding: sorted ?? data, as: UTF8.self))
    }

    func wasRejected(_ call: ToolCallRaw) -> Bool {
        let rejected = stateLock.withLock { _rejectedOperations }
        return !rejected.isEmpty && rejected.contains(Self.operationDigest(call))
    }
}
