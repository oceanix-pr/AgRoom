import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

struct WorkspaceSessionsPendingDeletion: Equatable {
    let workspace: ChatWorkspace
    let filter: SessionFilter
    let includeHidden: Bool
    let sessionIDs: [UUID]
}

extension ChatView {

    // MARK: - Workspace Actions

    /// 新建对话：指定工作区（nil = 当前/预选/默认工作区）。
    /// 新建后切回「当前对话」筛选并清除搜索，确保新对话可见；焦点移入输入框
    func createSession(in workspace: ChatWorkspace?) {
        viewModel.newSession(workspaceId: workspace?.id)
        // 新建项属于「当前对话」：切回该筛选（选择随之保留新会话），清除搜索确保可见
        viewModel.setSessionFilter(.active)
        committedSearchText = ""
        if !searchText.isEmpty { clearGlobalSearch() }
        isComposerFocused = true
    }

    /// 归档请求：有运行/挂起/待发送任务时先阻止并提示原因，否则弹确认
    func requestArchive(_ workspace: ChatWorkspace) {
        if viewModel.hasBlockingWork(in: workspace) {
            viewModel.errorMessage = L.string("workspace.archive.blocked")
        } else {
            workspacePendingArchive = workspace
        }
    }

    /// 批量删除工作区对话请求：有运行/挂起/待发送/后台任务时先阻止并提示原因，否则弹确认
    func requestDeleteSessions(in workspace: ChatWorkspace) {
        let filter = viewModel.sessionFilter
        let includeHidden = viewModel.showHiddenSessions
        let targets = viewModel.deletableSessions(
            in: workspace,
            filter: filter,
            includeHidden: includeHidden
        )
        guard !targets.isEmpty else { return }
        if viewModel.hasBlockingWork(for: targets) {
            viewModel.errorMessage = L.string("workspace.delete_sessions.blocked")
        } else {
            workspacePendingSessionDeletion = WorkspaceSessionsPendingDeletion(
                workspace: workspace,
                filter: filter,
                includeHidden: includeHidden,
                sessionIDs: targets.map(\.id)
            )
        }
    }

    /// 移除请求：有运行/挂起/待发送任务时先阻止并提示原因，否则弹确认
    func requestRemoval(_ workspace: ChatWorkspace) {
        if viewModel.hasBlockingWork(in: workspace) {
            viewModel.errorMessage = L.string("workspace.remove.blocked")
        } else {
            workspacePendingRemoval = workspace
        }
    }

    /// 在 Finder 中定位并选中该工作区目录；目录不存在时给出本地化提示，避免点击无反馈
    func revealInFinder(_ workspace: ChatWorkspace) {
        guard FileManager.default.fileExists(atPath: workspace.path) else {
            workspaceError = L.string("workspace.reveal.missing")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([workspace.url])
    }

    /// 当前会话归属的工作区；无活跃会话时使用新建会话将继承的工作区。
    var activeWorkspace: ChatWorkspace? {
        viewModel.workspace(forSession: viewModel.activeSessionId)
    }

    var activeWorkspaceName: String {
        guard let workspace = activeWorkspace else {
            return L.string("workspace.default.name")
        }
        return Self.workspaceLabel(
            isBroken: viewModel.isWorkspaceBroken(workspace),
            localizedName: viewModel.workspaceName(workspace)
        )
    }

    /// Harness-style single preset selector. Capture the session identity so a
    /// late confirmation can never apply to another conversation.
    var permissionControl: some View {
        let sessionID = viewModel.activeSessionId
        let session = viewModel.sessions.first { $0.id == sessionID }
        let workspaceID = viewModel.workspace(forSession: sessionID)?.id
        let configuration = viewModel.permissionConfiguration(forSession: sessionID)
        let contextID = "\(sessionID?.uuidString ?? "draft")/\(session?.restorationToken ?? "")/\(workspaceID?.uuidString ?? "")"
        let endpoint = viewModel.selectedChatModel(for: sessionID)?.provider.endpoint ?? ""
        let isRemoteModel = !endpoint.isEmpty && URL(string: endpoint).map(EndpointSafety.isLoopback) != true
        return PermissionControl(
            configuration: configuration,
            isReviewing: viewModel.isAutoReviewing(sessionId: sessionID),
            isSaving: viewModel.isSavingPermission(forSession: sessionID),
            canSwitch: viewModel.canSwitchMode(forSession: sessionID),
            onSelectPreset: { preset in
                guard viewModel.activeSessionId == sessionID,
                      viewModel.sessions.first(where: { $0.id == sessionID })?.restorationToken == session?.restorationToken,
                      viewModel.workspace(forSession: sessionID)?.id == workspaceID,
                      viewModel.permissionConfiguration(forSession: sessionID) == configuration else { return }
                viewModel.setPermissionPreset(preset, forSession: sessionID)
            },
            onSelectConfiguration: { next in
                guard viewModel.activeSessionId == sessionID,
                      viewModel.sessions.first(where: { $0.id == sessionID })?.restorationToken == session?.restorationToken,
                      viewModel.workspace(forSession: sessionID)?.id == workspaceID,
                      viewModel.permissionConfiguration(forSession: sessionID) == configuration else { return }
                viewModel.setPermissionConfiguration(next, forSession: sessionID)
            },
            onOpenPermissions: { showingScriptPermissions = true },
            dataPolicy: session?.dataPolicy ?? viewModel.preferredDataPolicy,
            hasConversationHistory: session.map { !$0.isMessagesLoaded || !$0.messages.isEmpty } ?? false,
            onSelectDataPolicy: { policy in
                guard viewModel.activeSessionId == sessionID,
                      viewModel.sessions.first(where: { $0.id == sessionID })?.dataPolicy == session?.dataPolicy,
                      viewModel.sessions.first(where: { $0.id == sessionID })?.restorationToken == session?.restorationToken else { return }
                viewModel.setDataPolicy(policy, forSession: sessionID)
            },
            allowsHostExecution: session?.allowsHostExecution ?? viewModel.preferredHostExecution,
            onSelectHostExecution: { allowed in
                guard viewModel.activeSessionId == sessionID,
                      viewModel.sessions.first(where: { $0.id == sessionID })?.restorationToken == session?.restorationToken else { return }
                viewModel.setDataPolicy(session?.dataPolicy ?? viewModel.preferredDataPolicy,
                                        allowsHostExecution: allowed, forSession: sessionID)
            },
            isRemoteModelSelected: isRemoteModel
        )
        .id(contextID)
    }

    /// 工作区菜单项：当前项带勾；目录失效时明确标注，避免静默落到其他目录
    @ViewBuilder
    func workspaceMenuLabel(_ workspace: ChatWorkspace) -> some View {
        let name = Self.workspaceLabel(
            isBroken: viewModel.isWorkspaceBroken(workspace),
            localizedName: viewModel.workspaceName(workspace)
        )
        if workspace.id == activeWorkspace?.id {
            Label(name, systemImage: "checkmark")
        } else {
            Text(name)
        }
    }

    /// 工作区显示文案：失效目录追加「失效」标记
    static func workspaceLabel(isBroken: Bool, localizedName: String) -> String {
        isBroken ? "\(localizedName) · \(L.string("workspace.invalid"))" : localizedName
    }

    /// 切换当前会话的工作区；无活跃会话时只记为新建会话的默认工作区
    func setActiveWorkspace(_ id: UUID) {
        if let sessionId = viewModel.activeSessionId {
            viewModel.setWorkspace(id, forSession: sessionId)
        } else {
            viewModel.preferredWorkspaceId = id
        }
    }

    /// 新增工作区：在「文件」页 files 目录下创建同名文件夹并登记到当前空间
    func createWorkspace(named name: String) {
        do {
            let workspace = try WorkspaceRegistry.shared.createWorkspace(
                named: name,
                for: viewModel.space
            )
            viewModel.reloadWorkspaces()
            showNewWorkspaceSheet = false
            setActiveWorkspace(workspace.id)
        } catch {
            workspaceError = Self.workspaceErrorMessage(error)
        }
    }

    /// 添加已有工作区：系统选择器任选本机文件夹（任意目录，含 ~/Documents 之外），
    /// 登记前探测读写权限；无权限时提示用户授权
    func addExistingWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L.string("workspace.add_existing")
        panel.message = L.string("workspace.add_existing.message")
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let workspace = try WorkspaceRegistry.shared.addExistingWorkspace(
                url: url,
                for: viewModel.space
            )
            viewModel.reloadWorkspaces()
            setActiveWorkspace(workspace.id)
        } catch {
            workspaceError = Self.workspaceErrorMessage(error)
        }
    }

    func reauthorizeWorkspace(_ workspace: ChatWorkspace) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = workspace.url
        panel.prompt = L.string("workspace.reauthorize")
        panel.message = L.string("workspace.reauthorize.message")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try WorkspaceRegistry.shared.reauthorize(id: workspace.id, in: viewModel.space, selectedURL: url)
            viewModel.reloadWorkspaces()
        } catch { workspaceError = Self.workspaceErrorMessage(error) }
    }

    /// 工作区错误 → 用户可读文案（含原因与下一步动作）
    private static func workspaceErrorMessage(_ error: Error) -> String {
        if error is WorkspaceAccessCoordinator.AccessError {
            return L.string("workspace.error.access_unavailable")
        }
        guard let wsError = error as? WorkspaceRegistry.WorkspaceError else {
            return error.localizedDescription
        }
        switch wsError {
        case .invalidName:
            return L.string("workspace.error.invalid_name")
        case .notDirectory(let path):
            return L.format("workspace.error.not_directory", path)
        case .unsafeLocation(let path):
            return L.format("workspace.error.unsafe_location", path)
        case .notWritable(let path):
            return L.format("workspace.error.not_writable", path)
        case .registryUnavailable:
            return L.string("workspace.error.registry_unavailable")
        case .registryWriteFailed:
            return L.string("workspace.error.registry_write_failed")
        }
    }

    /// 打开系统设置「隐私与安全性 → 文件与文件夹」（用户授权读写权限的入口）
    static func openPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
        ) else { return }
        NSWorkspace.shared.open(url)
    }
}
