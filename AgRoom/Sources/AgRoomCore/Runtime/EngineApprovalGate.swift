import Foundation
import CryptoKit

extension DispatcherEngine {

    /// 挂起项 → 确认卡/表单卡内容：普通确认展示调用参数全文；
    /// 写类文件工具附变更预览（dry-run diff，只读计算不执行）；
    /// 工具内部挂起展示子流程请求确认的工具名与参数（用户批的是子流程里那个操作）；
    /// 表单类挂起（ask_user）直接透出表单供 GUI 渲染
    func suspensionOutcome(for item: PendingCall) -> DispatcherOutcome {
        if item.kind == .toolSuspension, let suspension = item.suspension {
            if let form = suspension.request.form {
                return .waitingForInput(form: form)
            }
            return .needsConfirmation(
                toolName: suspension.request.toolName,
                argumentsDisplay: suspension.request.argumentsDisplay,
                changePreview: nil,
                requirement: suspension.request.requirement
                    ?? ConfirmationRequirement(kind: .normal, scope: .tool)
            )
        }
        let requirement = item.requirement ?? toolsByName[item.call.name].map {
            Self.confirmationRequirement(
                item.call,
                toolsByName: toolsByName,
                authorizedKeys: roundAuthorizations.all,
                permissionPolicy: permissionPolicy,
                skillWorkspace: activeSkillWorkspace,
                skillName: activeSkillName,
                skillWorkspaceError: activeSkillWorkspaceError,
                subtaskWriteRoots: subtaskWriteRoots,
                workspaceAuthorizationActive: !authorizationState.snapshot.revoked,
                taskScope: taskExecutionScope
            ) ?? Self.fallbackRequirement(for: $0, argumentsJSON: item.call.argumentsJSON)
        }
        let argumentsJSON = (toolsByName[item.call.name] as? FileWriteTool)?
            .resolvedArgumentsJSON(item.call.argumentsJSON) ?? item.call.argumentsJSON
        return .needsConfirmation(
            toolName: item.call.name,
            argumentsDisplay: Self.confirmationText(for: argumentsJSON),
            changePreview: FileChangePreviewBuilder.build(
                toolName: item.call.name == "file_write" ? "files_write" : item.call.name,
                argumentsJSON: argumentsJSON,
                service: fileAreaPolicy?.service,
                repository: codingTask?.reader
            ),
            requirement: requirement ?? ConfirmationRequirement(kind: .normal, scope: .tool)
        )
    }

    /// 兜底确认需求：确认已判定但工具缺失/状态变化时，仍给出可展示的普通确认
    private static func fallbackRequirement(
        for tool: any DispatcherTool,
        argumentsJSON: String
    ) -> ConfirmationRequirement {
        ConfirmationRequirement(
            kind: .normal,
            scope: tool.confirmationScope,
            hardReason: nil,
            roundKey: tool.roundAuthorizationKey(argumentsJSON: argumentsJSON),
            persistentRuleCandidates: tool.persistentApprovalCandidates(argumentsJSON: argumentsJSON),
            presentation: tool.approvalPresentation(argumentsJSON: argumentsJSON)
        )
    }

    /// 同轮多个提问表单去重：只保留第一个，其余立即写回拒绝结果
    /// （用户一次只面对一张表单；模型被告知一轮最多一次 ask_user）
    func dedupFormSuspensions(_ pending: [PendingCall]) -> [PendingCall] {
        var seenForm = false
        var result: [PendingCall] = []
        for item in pending {
            if item.kind == .toolSuspension, item.suspension?.request.form != nil {
                if seenForm {
                    finishSuspendedCall(
                        item,
                        result: "Rejected: only one question form can be shown per turn. "
                            + "Ask the remaining questions after this one is answered.",
                        succeeded: false
                    )
                    continue
                }
                seenForm = true
            }
            result.append(item)
        }
        return result
    }

    /// 静态判定：该调用需要的确认需求（nil = 免确认）。
    /// 顺序：硬确认优先（逐次必问，无任何授权键）→ 命中持久规则 →
    /// 命中本轮授权键 → 工具普通确认。
    /// 普通确认携「工具 + 范围」授权键与持久规则候选，供 UI 展示
    /// 「本轮允许此范围」「始终允许 …」
    static func approvalPlanDigest(_ call: ToolCallRaw, tool: (any DispatcherTool)?,
                                           requirement: ConfirmationRequirement? = nil) -> String? {
        guard let tool else { return nil }
        struct Plan: Encodable {
            let tool: String
            let arguments: String
            let presentation: ToolApprovalPresentation?
            let executionIdentity: String?
        }
        let plan = Plan(tool: call.name, arguments: call.argumentsJSON,
            presentation: requirement?.presentation ?? tool.approvalPresentation(argumentsJSON: call.argumentsJSON),
            executionIdentity: tool.executionAuthorizationKey(argumentsJSON: call.argumentsJSON))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(plan) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func confirmationRequirement(
        _ call: ToolCallRaw,
        toolsByName: [String: any DispatcherTool],
        authorizedKeys: Set<String>,
        permissionPolicy: PermissionPolicy? = nil,
        skillWorkspace: String? = nil,
        skillName: String? = nil,
        skillWorkspaceError: String? = nil,
        subtaskWriteRoots: [URL]? = nil,
        workspaceAuthorizationActive: Bool = true,
        taskScope: TaskExecutionScope? = nil
    ) -> ConfirmationRequirement? {
        guard let tool = toolsByName[call.name] else { return nil }
        let argumentsJSON = resolvedPermissionArguments(call, toolsByName: toolsByName)
        // 校验失败进入普通失败回执路径，不让用户批准根本无法执行的调用。
        do { try tool.validateArguments(argumentsJSON: argumentsJSON) }
        catch { return nil }
        let presentation = tool.approvalPresentation(argumentsJSON: argumentsJSON)
        let verdict = permissionVerdict(
            for: call,
            tool: tool,
            argumentsJSON: argumentsJSON,
            permissionPolicy: permissionPolicy,
            skillWorkspace: skillWorkspace,
            skillName: skillName,
            skillWorkspaceError: skillWorkspaceError,
            subtaskWriteRoots: subtaskWriteRoots
        )
        // 模式拒绝先于任何确认/授权：调用会进入 free 批，由 perform 写拒绝结果，
        // 不弹确认卡，也不给「本轮允许」翻盘的机会
        if let verdict, case .deny = verdict { return nil }
        if let denial = taskScopeDenial(
            scope: taskScope, toolName: call.name, argumentsJSON: argumentsJSON,
            permissionClass: tool.permissionClass(argumentsJSON: argumentsJSON),
            writeTargets: tool.writeTargets(argumentsJSON: argumentsJSON),
            readTargets: tool.readTargets(argumentsJSON: argumentsJSON)
        ) {
            _ = denial
            return nil
        }
        if tool.requiresHardConfirmation(argumentsJSON: call.argumentsJSON) {
            return ConfirmationRequirement(
                kind: .hard,
                scope: tool.confirmationScope,
                hardReason: tool.hardConfirmationReason(argumentsJSON: call.argumentsJSON),
                roundKey: nil,
                presentation: presentation
            )
        }
        // 有权限模式时，只读能力本身不需要用户确认；高风险只读调用已在上方硬确认处截住。
        // 旧装配（无模式策略）仍按工具自身确认要求处理。
        if permissionPolicy != nil,
           tool.permissionClass(argumentsJSON: argumentsJSON) == .readOnly,
           !tool.requiresReadConfirmation(argumentsJSON: argumentsJSON) {
            return nil
        }
        let roundKey = tool.roundAuthorizationKey(argumentsJSON: call.argumentsJSON)
        let base = ConfirmationRequirement(
            kind: .normal,
            scope: tool.confirmationScope,
            hardReason: nil,
            roundKey: roundKey,
            persistentRuleCandidates: tool.persistentApprovalCandidates(argumentsJSON: call.argumentsJSON),
            presentation: presentation
        )
        // A live workspace grant covers verified managed writes even with model review off.
        if workspaceAuthorizationActive,
           automaticApprovalRequest(
                call,
                tool: tool,
                argumentsJSON: argumentsJSON,
                requirement: base,
                taskScope: taskScope,
                permissionPolicy: permissionPolicy
           ) != nil {
            return nil
        }
        // 持久规则（跨轮「始终允许」）：命中即免确认。优先级低于硬确认——
        // 高风险命令永远不会被规则放行（`isCoveredByPersistentRule` 内部同样拒绝高风险脚本）
        if tool.isCoveredByPersistentRule(argumentsJSON: call.argumentsJSON) { return nil }
        if let roundKey, authorizedKeys.contains(roundKey) { return nil }
        let policyRequiresApproval: Bool
        if let verdict, case .requireApproval = verdict {
            policyRequiresApproval = true
        } else {
            policyRequiresApproval = false
        }
        guard policyRequiresApproval || tool.requiresConfirmation(argumentsJSON: call.argumentsJSON) else {
            return nil
        }
        return base
    }

    /// 构造确定性自动批准请求；只有规则实际返回 approve 时才返回请求。
    static func automaticApprovalRequest(
        _ call: ToolCallRaw,
        tool: any DispatcherTool,
        argumentsJSON: String,
        requirement: ConfirmationRequirement,
        taskScope: TaskExecutionScope?,
        permissionPolicy: PermissionPolicy?
    ) -> AutoReviewRequest? {
        guard let permissionPolicy, let taskScope,
              permissionPolicy.mode == taskScope.permissionMode,
              permissionPolicy.fileAreaPolicy?.space == taskScope.space,
              taskScope.isActive(),
              !tool.requiresHardConfirmation(argumentsJSON: call.argumentsJSON),
              tool.approvalRoute(argumentsJSON: argumentsJSON) == .deterministic else { return nil }
        let request = AutoReviewRequest(
            callId: call.id,
            toolName: call.name,
            argumentsJSON: argumentsJSON,
            requirement: requirement,
            route: .deterministic,
            sideEffectClass: tool.sideEffectClass(argumentsJSON: argumentsJSON),
            taskScope: taskScope,
            evidence: tool.autoReviewEvidence(argumentsJSON: argumentsJSON),
            writeTargets: tool.writeTargets(argumentsJSON: argumentsJSON),
            readTargets: tool.readTargets(argumentsJSON: argumentsJSON)
        )
        guard case .approve = AutoReviewService.ruleResult(
            request,
            environment: AutoReviewEnvironment(
                space: taskScope.space,
                workspacePath: taskScope.workspacePath
            )
        ) else { return nil }
        return request
    }

    /// 任务范围拒绝：能力缺失、目录身份变化或写目标越界。
    /// 只读调用不受目录迁移影响；写/代码执行必须先证明范围仍有效。
    static func taskScopeDenial(
        scope: TaskExecutionScope?,
        toolName: String = "",
        argumentsJSON: String = "{}",
        permissionClass: PermissionClass,
        writeTargets: [String],
        readTargets: [String] = []
    ) -> PermissionDenial? {
        guard let scope else { return nil }
        if let reason = scope.mailTarget?.denial(tool: toolName, arguments: argumentsJSON, space: scope.space) {
            return PermissionDenial(reason: .taskScopeDenied, message: "Blocked: " + reason)
        }
        guard scope.allowsTool(named: toolName), scope.allows(permissionClass) else {
            return PermissionDenial(
                reason: .taskScopeDenied,
                message: "Blocked by the task's execution scope: this operation is not allowed for the current task. Nothing was executed."
            )
        }
        if !scope.containsReadTargets(readTargets) {
            return PermissionDenial(reason: .taskScopeDenied, message: "Blocked: the source is outside the task's readable folders. Nothing was executed.")
        }
        guard permissionClass != .readOnly else { return nil }
        guard scope.isActive() else {
            return PermissionDenial(
                reason: .taskScopeDenied,
                message: "Blocked: the task workspace moved, was replaced, or the task scope expired. Nothing was executed; ask the user to re-select the workspace."
            )
        }
        if permissionClass == .workspaceMutation, !scope.containsWriteTargets(writeTargets) {
            return PermissionDenial(
                reason: .taskScopeDenied,
                message: "Blocked: the write target is outside this task's write scope. Nothing was executed."
            )
        }
        return nil
    }

    /// 模式判定（nil = 旧装配，不收紧）。与执行侧共用同一份解析后参数。
    static func permissionVerdict(
        for call: ToolCallRaw,
        tool: any DispatcherTool,
        argumentsJSON: String,
        permissionPolicy: PermissionPolicy?,
        skillWorkspace: String?,
        skillName: String? = nil,
        skillWorkspaceError: String? = nil,
        subtaskWriteRoots: [URL]? = nil
    ) -> PermissionVerdict? {
        guard let permissionPolicy else { return nil }
        return permissionPolicy.assess(
            toolName: call.name,
            permissionClass: tool.permissionClass(argumentsJSON: argumentsJSON),
            argumentsJSON: argumentsJSON,
            skillWorkspace: skillWorkspace,
            writeTargets: tool.writeTargets(argumentsJSON: argumentsJSON),
            skillName: skillName,
            skillWorkspaceError: skillWorkspaceError,
            subtaskWriteRoots: subtaskWriteRoots
        )
    }

    /// 模式判定与 FileAreaPolicy / 执行使用同一份参数：file_write 的相对路径
    /// 必须先按会话工作区解析，否则模式会误判目标。
    static func resolvedPermissionArguments(
        _ call: ToolCallRaw,
        toolsByName: [String: any DispatcherTool]
    ) -> String {
        (toolsByName[call.name] as? FileWriteTool)?.resolvedArgumentsJSON(call.argumentsJSON)
            ?? call.argumentsJSON
    }

    /// 静态判定（布尔薄封装）：该调用是否需要用户确认
    static func needsConfirmation(
        _ call: ToolCallRaw,
        toolsByName: [String: any DispatcherTool],
        authorizedKeys: Set<String>,
        permissionPolicy: PermissionPolicy? = nil,
        skillWorkspace: String? = nil,
        skillName: String? = nil,
        skillWorkspaceError: String? = nil,
        subtaskWriteRoots: [URL]? = nil,
        workspaceAuthorizationActive: Bool = true,
        taskScope: TaskExecutionScope? = nil
    ) -> Bool {
        confirmationRequirement(
            call,
            toolsByName: toolsByName,
            authorizedKeys: authorizedKeys,
            permissionPolicy: permissionPolicy,
            skillWorkspace: skillWorkspace,
            skillName: skillName,
            skillWorkspaceError: skillWorkspaceError,
            subtaskWriteRoots: subtaskWriteRoots,
            workspaceAuthorizationActive: workspaceAuthorizationActive,
            taskScope: taskScope
        ) != nil
    }
}
