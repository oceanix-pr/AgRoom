import Foundation
import CryptoKit

extension DispatcherEngine {

    /// The decision and the bytes being handed off come from one lock interval.
    /// The claim prevents a local tool batch from starting while App writes the
    /// daemon record. The caller must release it if that write fails.
    public func claimHandoffSnapshot() -> EngineHandoffClaim? {
        // An interrupted image request may already have produced a billed result.
        // Its bytes are not a restartable text-model checkpoint.
        guard provider?.isImageGenerationModel(for: config) != true else { return nil }
        let frozen = stateLock.withLock { () -> (UUID, EngineRunSnapshot)? in
            guard _runStarted, _handoffClaimID == nil, _inFlightToolCallIds.isEmpty,
                  _pendingCalls.isEmpty, !_journalUnavailable else { return nil }
            let snapshot = snapshotLocked()
            guard !snapshot.requiresManualToolRecovery else { return nil }
            let id = UUID()
            _handoffClaimID = id
            _handoffCommitted = false
            return (id, snapshot)
        }
        guard let (id, snapshot) = frozen else { return nil }
        return EngineHandoffClaim(id: id, snapshot: snapshot,
            taskAuthorization: taskExecutionScope?.forHandoff(),
            taskBudget: budgetCheckpoint,
            resourceContext: snapshot.contextReport?.resourceContext)
    }

    public func commitHandoffClaim(_ claim: EngineHandoffClaim) {
        stateLock.withLock {
            guard _handoffClaimID == claim.id else { return }
            _handoffCommitted = true
        }
    }

    public func releaseHandoffClaim(_ claim: EngineHandoffClaim) {
        stateLock.withLock {
            guard _handoffClaimID == claim.id, !_handoffCommitted else { return }
            _handoffClaimID = nil
        }
    }

    func snapshotLocked() -> EngineRunSnapshot {
            var snapshot = EngineRunSnapshot(
                messages: _messages.map(EngineMessageSnapshot.init(message:)),
                thoughts: _thoughts,
                trace: _trace,
                stepsUsed: _stepsUsed,
                totalTokens: _totalTokens,
                totalInputTokens: _totalInputTokens,
                totalOutputTokens: _totalOutputTokens,
                callFingerprintCounts: _callFingerprintCounts,
                consecutiveFailedRounds: _consecutiveFailedRounds,
                restrictedToolNames: _restrictedToolNames,
                activeSkillWorkspace: _activeSkillWorkspace,
                activeSkillName: _activeSkillName,
                activeSkillWorkspaceError: _activeSkillWorkspaceError,
                subtaskWriteRoots: _subtaskWriteRoots,
                loopNoticeInjected: _loopNoticeInjected,
                // 不把免确认键写入快照：普通重启/后台接管必须重新核验任务范围，
                // 不能凭旧快照恢复自动授权。
                preApprovedTools: [],
                // 工具批检查点：快照可能取在工具执行中，接管方据此判定可恢复边界
                pendingToolCallIds: _inFlightToolCallIds,
                suspendedToolCallIds: _pendingCalls.compactMap {
                    $0.kind == .toolSuspension ? $0.call.id : nil
                },
                journalUnavailable: _journalUnavailable,
                contextReport: _requestReport,
                permissionMode: permissionPolicy?.mode.rawValue,
                // 完成评估：收尾时写入，接管方按它落库「未完成」，不把缺产物的运行当成功
                completion: _skillCompletionReceipt,
                inputArtifactVersionIDs: _inputArtifactVersionIDs.isEmpty ? nil : _inputArtifactVersionIDs,
                reasoningTokenUsage: _reasoningTokenUsage,
                codingRepairAttempts: _codingRepairAttempts,
                signedToolFace: _signedToolFace,
                deferredToolFace: toolCatalog == nil ? nil : (_restoredPublishedToolFace ?? publishedToolDefinitions),
                disclosedToolNames: toolCatalog.map { ToolCatalog.orderedNames((_restoredPublishedToolFace ?? publishedToolDefinitions).map(\.name), $0.disclosureOrder) },
                codingTaskActive: codingTask?.isActive == true ? true : nil,
                pinnedUserDigest: _pinnedUserDigest
            )
            snapshot.skillScriptReceipts = _skillScriptReceipts
            snapshot.toolDiscoveryRecoveryAttempts = _toolDiscoveryRecoveryAttempts
            snapshot.requestedReadSource = _requestedReadSource
            snapshot.rejectedOperations = _rejectedOperations.isEmpty ? nil : _rejectedOperations
            snapshot.expectsSavedMailDraft = _expectsSavedMailDraft ? true : nil
            snapshot.clarifiedMailURL = mailSelectionLock.withLock { clarifiedMailURL }
            snapshot.legacyCompletion = _legacyCompletion
            snapshot.completedProviderTurn = _completedProviderTurn
            snapshot.childCheckpoints = _childCheckpoints.isEmpty ? nil : _childCheckpoints.values.sorted { $0.parentCallID < $1.parentCallID }
            return snapshot
    }

    /// 所有待确认调用都进入规则判定与记录，包括硬确认和未声明资格的工具。
    /// 子代理只透传内层队首的真实请求；不能从外层参数猜测授权。
    public func pendingAutoReviewRequest() -> AutoReviewRequest? {
        let head = stateLock.withLock { _pendingCalls.first }
        guard let head else { return nil }
        if head.kind == .toolSuspension {
            guard let suspension = head.suspension, suspension.request.form == nil else { return nil }
            if let request = suspension.autoReviewRequest { return request() }
            return AutoReviewRequest(
                callId: head.call.id, toolName: suspension.request.toolName,
                argumentsJSON: head.call.argumentsJSON,
                requirement: (suspension.request.requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool))
                    .withAutoReviewReason("internal_confirmation"),
                route: .manualOnly,
                sideEffectClass: .nonIdempotentWrite,
                taskScope: taskExecutionScope
            )
        }
        guard let tool = toolsByName[head.call.name] else { return nil }
        let requirement = Self.confirmationRequirement(
            head.call,
            toolsByName: toolsByName,
            authorizedKeys: roundAuthorizations.all,
            permissionPolicy: permissionPolicy,
            skillWorkspace: activeSkillWorkspace,
            skillName: activeSkillName,
            skillWorkspaceError: activeSkillWorkspaceError,
            subtaskWriteRoots: subtaskWriteRoots,
            workspaceAuthorizationActive: !authorizationState.snapshot.revoked,
            taskScope: taskExecutionScope
        )
        guard let requirement else { return nil }
        let route = tool.approvalRoute(argumentsJSON: head.call.argumentsJSON)
        let argumentsJSON = (tool as? FileWriteTool)?.resolvedArgumentsJSON(head.call.argumentsJSON)
            ?? head.call.argumentsJSON
        return AutoReviewRequest(
            callId: head.call.id,
            toolName: head.call.name,
            argumentsJSON: argumentsJSON,
            requirement: requirement,
            route: route,
            sideEffectClass: tool.sideEffectClass(argumentsJSON: argumentsJSON),
            taskScope: taskExecutionScope,
            evidence: tool.autoReviewEvidence(argumentsJSON: argumentsJSON),
            writeTargets: tool.writeTargets(argumentsJSON: argumentsJSON),
            readTargets: tool.readTargets(argumentsJSON: argumentsJSON),
            authorizationGeneration: authorizationGeneration
        )
    }

    /// 前台与后台共用同一规则入口；执行仍通过 resume 复核调用身份与资格。
    public func reviewPending(
        environment: AutoReviewEnvironment,
        service: AutoReviewService? = nil
    ) async -> AutoReviewEvaluation? {
        guard let request = pendingAutoReviewRequest() else { return nil }
        return AutoReviewEvaluation(
            request: request,
            decision: await (service ?? autoReviewService).review(request, environment: environment)
        )
    }

    public func pendingConfirmationOutcome() -> DispatcherOutcome? {
        guard let head = stateLock.withLock({ _pendingCalls.first }) else { return nil }
        return suspensionOutcome(for: head)
    }

    /// 自动审核资格复核（引擎侧，与 UI 判定解耦）：普通确认 + 工具声明资格 + 非硬确认
    static func isAutoReviewEligible(
        _ call: ToolCallRaw,
        toolsByName: [String: any DispatcherTool]
    ) -> Bool {
        guard let tool = toolsByName[call.name] else { return false }
        guard !tool.requiresHardConfirmation(argumentsJSON: call.argumentsJSON) else { return false }
        guard tool.requiresConfirmation(argumentsJSON: call.argumentsJSON) else { return false }
        return tool.approvalRoute(argumentsJSON: call.argumentsJSON) != .manualOnly
    }
}
