import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

/// Foreground platform tools are assembled in one UI composition point. Core only sees
/// their names and DispatcherTool contract; it never imports WebKit or the UI module.
@MainActor
enum AppHostToolFactory {
    static let capabilities = EngineHostCapabilities.foregroundApp

    static func make(spaceScope: SpaceScope, space: AppSpace, sessionID: UUID?,
                     interactions: ForegroundInteractions? = nil) -> [any DispatcherTool] {
        let browser: [any DispatcherTool] = [
            BrowserListTool(space: space), BrowserOpenTool(space: space), BrowserClaimTool(space: space),
            BrowserReadTool(space: space, skillsDirectory: spaceScope.makeSkillStore()?.skillsDirectoryURL), BrowserClickTool(space: space),
            BrowserFillTool(space: space), BrowserScreenshotTool(space: space),
            BrowserScrollTool(space: space), BrowserEvaluateTool(space: space)
        ]
        var tools: [any DispatcherTool] = [
            NativeAppSchemaTool(spaceScope: spaceScope, space: space),
            NativeAppPrepareTool(spaceScope: spaceScope, space: space, sourceSessionID: sessionID)
        ]
        if let interactions, interactions.run.owner.space == space, interactions.run.owner.sessionID == sessionID,
           interactions.run.active {
            if interactions.desktopEnabled {
                tools.append(ComputerSettingsTool(context: interactions))
                tools += ComputerPlan.Tool.allCases.map { ComputerTool(kind: $0, context: interactions) }
            }
            tools += browser.map { BrowserRunTool(base: $0, context: interactions) }
        }
        return tools
    }
}

/// 对话视图模型：一切消息经由调度 Agent（DispatcherEngine）处理
struct ChatEngineRequest {
    let space: AppSpace
    let settings: DaemonRunSettings
    var submittedModel: ChatModelChoice? = nil
    let sessionID: UUID
    let runID: UUID
    let workspaceID: UUID?
    let taskRequest: String
    var routingInput: TurnRoutingInput = .init()
    let inputArtifactVersionIDs: [UUID]
    var goalProgress: GoalProgressState? = nil
}

extension ChatViewModel {

    func refreshContextReport(run: ChatRunContext) {
        guard let loc = locate(run.messageID), let engine = run.engine else { return }
        let source = sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport ?? RequestContextReport()
        var report = engine.requestReport
        report.mergeHistoryDisplay(from: source)
        // Preflight may fail before the engine begins its provider loop.
        report.executionSpec = report.executionSpec ?? source.executionSpec
        report.attachments = source.attachments
        report.attachmentWarnings = source.attachmentWarnings
        report.omittedImages = source.omittedImages
        if report.imageCount == 0, report.requestCount > 0 {
            report.omittedImages = Array(Set(report.omittedImages + source.attachments.filter { name in
                [.image, .video].contains(ChatMediaKind.detect(name))
            })).sorted()
        }
        sessions[loc.sessionIndex].messages[loc.messageIndex].contextReport = report
    }

    func mcpContextReport(for sessionID: UUID?) -> RequestContextReport? {
        guard let sessionID else { return nil }
        if let engine = runState.current(for: sessionID)?.engine { return engine.requestReport }
        return sessions.first(where: { $0.id == sessionID })?.messages.last(where: { $0.role == .assistant })?.contextReport
    }

    // MARK: - Dispatcher Wiring

    /// 组装本轮调度引擎：走共享组装层 EngineAssembly（与守护进程同一套逻辑，
    /// 保证退出移交前后工具面/系统提示词/采样参数一致）
    func buildEngine(
        mode: ChatMode, submittedModel: ChatModelChoice?,
        workspacePath: String,
        permissionMode: PermissionMode,
        sessionID: UUID,
        runID: UUID,
        autoReviewEnabled: Bool,
        taskRequest: String,
        routingInput: TurnRoutingInput = .init(),
        inputArtifactVersionIDs: [UUID] = [],
        excludesMemory: Bool = false,
        goalExecution: GoalExecutionSnapshot? = nil,
        goalProgress: GoalProgressState? = nil
    ) async throws -> DispatcherEngine {
        let workspaceID = sessions.first(where: { $0.id == sessionID })
            .flatMap { resolvedWorkspaceId($0.workspaceId) }
        guard let workspaceID, let projects = spaceScope.makeWorkspaceProjectStore() else { throw WorkspaceProjectError.unavailable }
        var settings = Self.currentRunSettings(mode: mode, workspacePath: workspacePath,
            autoReviewEnabled: autoReviewEnabled, permissionMode: permissionMode)
        if let session = sessions.first(where: { $0.id == sessionID }) {
            settings.dataPolicy = session.dataPolicy
            settings.allowsHostExecution = session.allowsHostExecution
        }
        settings.resourceContext = try await projects.context(workspaceID: workspaceID, excludesMemory: excludesMemory)
        if let goalExecution {
            settings.taskBudget = nil // Goals use independent per-segment safeguards, without a cumulative allowance.
            settings.resourceContext = goalExecution.goal.scope?.resourceContext
        } else if let preferences = spaceScope.makeProductPreferencesService() {
            let limits = try await preferences.load(ProductTaskBudget.self, key: "task-budget") ?? ProductTaskBudget()
            settings.taskBudget = limits.checkpoint()
        }
        if let makeEngine {
            let engine = try await makeEngine(ChatEngineRequest(space: space, settings: settings, submittedModel: submittedModel, sessionID: sessionID,
                runID: runID, workspaceID: workspaceID, taskRequest: taskRequest, routingInput: routingInput, inputArtifactVersionIDs: inputArtifactVersionIDs,
                goalProgress: goalProgress))
            if let context = settings.resourceContext { engine.setResourceContext(context) }
            return engine
        }
        guard let submittedModel else { throw LLMError.providerUnavailable }
        let enabled = permissionMode == .dangerFullAccess
            ? (try? await spaceScope.makeProductPreferencesService()?.load(Bool.self, key: "computer-use")) == true : false
        var interactions: ForegroundInteractions?
        if let run = runState.current(for: sessionID), run.id.value == runID, run.space == space,
           activeSessionId == sessionID, foregroundChatVisible, spaceScope.isCurrent,
           settings.dataPolicy == .configuredServices, !run.interactionAccessRevoked, !run.isHandingOff, !Task.isCancelled {
            if run.interactions == nil {
                let created = ForegroundInteractions(owner: .init(space: space, sessionID: sessionID, runID: runID),
                                                     desktopEnabled: enabled,
                                                     modelSupportsImages: submittedModel.parameters.capabilities?.inputModalities.map { $0.isEmpty || $0.contains("image") } ?? true,
                                                     isCurrent: { [weak self, weak run] in
                    guard let self, let run else { return false }
                    return self.foregroundChatVisible && self.spaceScope.isCurrent
                        && self.activeSessionId == sessionID && self.isCurrentRun(run)
                        && !run.interactionAccessRevoked && !run.isHandingOff
                })
                created.preview.onObserved = { [weak self, weak run] in
                    guard let self, let run, self.foregroundChatVisible,
                          self.activeSessionId == sessionID, self.isCurrentRun(run) else { return }
                    if self.rightPanelMode == .closed {
                        self.rightPanelMode = .floating
                    }
                }
                run.interactions = created
            }
            interactions = run.interactions
        }
        let engine = try await EngineAssembly.build(
            scope: spaceScope,
            settings: settings, submittedModel: submittedModel,
            // 前台声明实际支持的平台能力；WebKit/小应用工具由 UI 层注入。
            hostCapabilities: AppHostToolFactory.capabilities,
            hostTools: AppHostToolFactory.make(spaceScope: spaceScope, space: space, sessionID: sessionID, interactions: interactions),
            allowsImageGeneration: true,
            allowsRemoteMCP: true,
            mcpFailureMessages: Dictionary(uniqueKeysWithValues: MCPError.Code.allCases.map {
                ($0.rawValue, L.string("mcp.error." + $0.rawValue))
            }).merging([
                "contentOmitted": L.string("mcp.result.contentOmitted"),
                "emptyResult": L.string("mcp.result.empty")
            ], uniquingKeysWith: { first, _ in first }),
            sessionID: sessionID,
            runID: runID,
            workspaceID: workspaceID,
            taskRequest: taskRequest,
            routingInput: routingInput,
            inputArtifactVersionIDs: inputArtifactVersionIDs,
            goalProgress: goalProgress,
            goalScope: goalExecution?.goal.scope
        )
        // 模式拒绝也进入审核记录：拒绝结果不变，但用户事后可追溯为什么没执行。
        if let auditLog = spaceScope.makeSkillStore().map({
            AutoReviewAuditLog(skillsDirectoryURL: $0.skillsDirectoryURL)
        }) {
            engine.onPermissionDenied = { event in
                Task.detached {
                    auditLog.record(AutoReviewAuditEntry(
                        callId: event.callId,
                        toolName: event.toolName,
                        decision: "mode_denied",
                        reason: event.reason.rawValue,
                        ruleVersion: "permission/" + event.mode.rawValue
                    ))
                }
            }
        }
        if let auditLog = spaceScope.makeSkillStore().map({
            AutoReviewAuditLog(skillsDirectoryURL: $0.skillsDirectoryURL)
        }) {
            engine.onAutomaticApproval = { event in
                Task.detached {
                    auditLog.record(AutoReviewAuditEntry(
                        callId: event.callId,
                        toolName: event.toolName,
                        decision: "approved",
                        reason: event.reason,
                        ruleVersion: AutoReviewService.ruleVersion,
                        taskID: event.taskID,
                        route: event.route.rawValue,
                        taskScopeDigest: event.taskScopeDigest,
                        callDigest: event.callDigest
                    ))
                }
            }
        }
        engine.onImagesUnsupported = { [support = interactions?.imageSupport] in support?.markTextOnly() }
        return engine
    }

    /// 当前运行配置快照（随移交文件传给守护进程——守护进程是独立可执行文件，
    /// UserDefaults.standard 域不同，读不到 App 配置，必须显式携带）。
    /// mode：上轮内部工作流提示；新一轮在 EngineAssembly 中自动判断。
    /// workspacePath：会话工作区绝对路径（决定本轮文件工具写入根）
    static func currentRunSettings(
        mode: ChatMode,
        workspacePath: String,
        autoReviewEnabled: Bool = false,
        permissionMode: PermissionMode = .workspaceWrite
    ) -> DaemonRunSettings {
        let replyLanguage = UserDefaults.standard.string(forKey: "agroom.agentReplyLanguage")
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        let effort = DispatcherSettings.reasoningEffort
        return DaemonRunSettings(
            maxTokens: DispatcherSettings.maxTokens(for: mode),
            temperature: DispatcherSettings.temperature(for: mode),
            reasoningEffortRaw: effort == .standard ? nil : effort.rawValue,
            maxSteps: DispatcherSettings.maxSteps(for: mode),
            replyLanguageInstruction: replyLanguage.agentReplyLanguageName,
            personaInstruction: DispatcherSettings.personaInstruction,
            dispatcherName: DispatcherSettings.dispatcherPromptName,
            workspacePath: workspacePath,
            autoReviewEnabled: autoReviewEnabled,
            permissionMode: permissionMode,
            teamTasksEnabled: DispatcherSettings.teamTasksEnabled,
            teamWritesEnabled: DispatcherSettings.teamWritesEnabled,
            chatMode: mode,
            automaticWorkflow: true
        )
    }
}
