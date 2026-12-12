import Foundation
import CryptoKit
import Security
import Darwin
import AgRoomScriptIPC

// MARK: - Shell Run Tool

/// 内置工具：默认在独立离线 App Sandbox 中执行单条程序调用。
/// 控制台页面已移除：脚本执行是调度 Agent 的内置能力，由用户按需在对话中调用。
/// 沙箱写范围是获准工作目录；宿主 zsh 入口只在完全权限下逐次硬确认。
///
/// 确认策略（两层授权，见 `ShellApprovalContext` / `ShellApprovalRuleStore`）：
/// - 持久规则：匹配沙箱单命令的完整执行身份、参数、目录和空间，跨轮跨重启生效。
/// - 本轮授权键绑定同一身份与策略版本，任一维度变化都须重新确认，只活一轮。
/// - 两层授权都不覆盖高风险命令、无法确定解析的调用和显式宿主执行。
/// - 后台不复用本轮与持久授权，只有已核验的静态只读命令可按后台策略放行。
struct ShellRunTool: DispatcherTool {
    /// 输出截断上限（避免巨型输出撑爆上下文）
    static let maxOutputLength = 8 * 1024
    /// 默认超时（秒）
    static let defaultTimeout: TimeInterval = 120
    /// 超时上限（秒）
    static let maxTimeout: TimeInterval = 600
    /// 授权策略版本：升版即整体失效历史授权（旧版只按脚本文本授权）
    static let policyVersion = 7

    enum SandboxBackend: Sendable {
        case bundled
        /// 显式的受控测试入口，不是产品失败回退。
        case compatibility
        case injected(ScriptAppSandbox)
    }
    let sandboxBackend: SandboxBackend

    /// 默认工作目录（当前会话工作区；nil 时退化为进程继承目录）
    let defaultWorkingDirectory: String?
    /// 会话工作区根：授权上下文组成部分（nil = 空间默认工作区）
    let workspaceRoot: String?
    /// 任务归属空间（授权按空间隔离）
    let space: AppSpace
    /// 授权策略（前台持久授权 / 无头逐次确认）
    let approvalPolicy: ShellApprovalPolicy
    /// 跨轮持久规则库（「始终允许 …」落盘处）；nil = 不提供持久授权按钮
    let ruleStore: ShellApprovalRuleStore?
    let environmentContext: [String: String]
    /// Frozen conversation folders; a working_directory argument cannot grant another workspace.
    let fileAreaService: FileAreaService?

    init(
        defaultWorkingDirectory: String? = nil,
        workspaceRoot: String? = nil,
        space: AppSpace = .work,
        approvalPolicy: ShellApprovalPolicy = .persistentPerSpace,
        ruleStore: ShellApprovalRuleStore? = nil,
        environmentContext: [String: String] = [:],
        sandboxBackend: SandboxBackend = .bundled,
        fileAreaService: FileAreaService? = nil
    ) {
        self.defaultWorkingDirectory = defaultWorkingDirectory
        self.workspaceRoot = workspaceRoot
        self.space = space
        self.approvalPolicy = approvalPolicy
        self.ruleStore = ruleStore
        self.environmentContext = environmentContext
        self.sandboxBackend = sandboxBackend
        self.fileAreaService = fileAreaService
    }

    /// Sendable 包装盒子（跨线程访问的非 Sendable 对象用盒子封装）
    private final class FlagBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    var definition: ToolDefinition {
        ToolDefinition(
            name: "shell_run",
            description: "Execute a command when the user needs that program run or no dedicated tool provides the required operation. Prefer program plus arguments (a JSON string array); arguments are literal bytes with no shell expansion, so dollar signs, regex and backslashes need no shell escaping. The alternative script field accepts only the legacy single-command syntax. Never supply both forms. Default execution_mode is sandbox, an independent offline App Sandbox with no child processes. "
                + "The working directory defaults to the conversation workspace. Statically read-only commands receive read-only inputs; single-target mkdir uses managed directory creation in scoped chats. Restricted Python has read-only workspace access. Other commands require approval and may write only the approved working directory, run temporary files, and their space-specific sandbox container. Workspace, skill and subtask write limits still apply. "
                + "Use managed file tools for file changes, python_execute for Python, and dedicated network tools for network access. Do not retry sandbox denials by changing to host mode. "
                + (fileAreaService?.scopedRoots != nil
                    ? "This conversation only supports sandbox execution inside its explicitly referenced folders. Host scripts cannot enforce that boundary and are unavailable. Use the dedicated project check tool only if available and authorized; do not run blocked builds via Shell. "
                    : "execution_mode=host runs arbitrary zsh scripts with host privileges, requires danger-full-access mode and a fresh hard confirmation on every call, and never uses remembered approvals. Use it only when the user intends an operation requiring host privileges. Sandboxing failure never falls back to host execution. ")
                + "Optional stdin_file freezes a regular input file; stdout_file/stderr_file save complete binary streams without routing them through the model. Files must be inside working_directory, with existing parent folders and no symlinks. output_mode defaults to create (fails if the file exists); overwrite and append always require a fresh hard confirmation. I/O calls never reuse approvals. Files are staged and published only after successful exit; each final output is limited to 64 MiB. Redirected execution also caps regular-file writes at 64 MiB. Standard I/O file fields are sandbox-only. Returns a bounded preview and saved file paths. "
                + "For writable commands, new or changed regular files in working_directory are retained as observed artifacts, including partial files after a known failure. Observation cannot distinguish other concurrent edits. Discovery is limited to 8192 entries and 24 levels; use artifact_paths to restrict discovery to expected output files/folders in a large workspace. These paths do not grant execution or file access. Linked, special and private files are excluded; files over 64 MiB retain a reference only. "
                + "Exact sandbox command approvals bind executable/script identity, arguments, directory and space. High-risk commands always ask.",
            parametersSchemaJSON: #"""
            {"type":"object","properties":{
              "program":{"type":"string","description":"Executable path or name resolved using a fixed system PATH or known ripgrep installation. Preferred with arguments."},
              "arguments":{"type":"array","items":{"type":"string"},"description":"Literal argv, excluding the program. Use [] for no arguments; no expansion or shell escaping."},
              "script":{"type":"string","description":"Alternative legacy single-command text; host mode accepts arbitrary zsh script. Mutually exclusive with program/arguments."},
              "execution_mode":{"type":"string","enum":["sandbox","host"],"description":"Default sandbox. Host requires full access and fresh hard confirmation; never switch to bypass denial."},
              "read_only_workspace":{"type":"boolean","description":"Scoped foreground Python only. Use true for isolated python3 -c CODE (default without artifact_paths) or a single workspace .py file. Uses -I -B -S, read-only working directory, no redirected streams, no project imports or site packages. File source is frozen and, with auto-review enabled, reviewed in full. Use python_execute for packages or artifacts. Set false only for intended writable runs requiring manual approval."},
              "working_directory":{"type":"string","description":"Absolute directory; defaults to the conversation workspace. Standard I/O files must be inside this directory."},
              "stdin_file":{"type":"string","description":"Regular file frozen as stdin, relative to working_directory or an absolute path inside it. Up to 64 MiB."},
              "stdout_file":{"type":"string","description":"Save complete stdout to this file after success; parent folder must exist. Up to 64 MiB."},
              "stderr_file":{"type":"string","description":"Save complete stderr separately after success. Must differ from stdin_file and stdout_file."},
              "output_mode":{"type":"string","enum":["create","overwrite","append"],"description":"For stdout/stderr files. Default create refuses existing files; overwrite/append require confirmation every time. Concurrently changed targets are refused."},
              "artifact_paths":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":32,"description":"Optional expected output files/folders inside working_directory, preferably relative. Restricts before/after artifact discovery for writable commands; it grants no additional permissions. Unchanged inputs are not recorded. Omit to inspect the whole working directory."},
              "timeout_seconds":{"type":"integer","description":"10-600 seconds. Default 120."}
            }}
            """#
        )
    }

    var requiresConfirmation: Bool { true }

    /// 仅校验调用，不初始化执行器或创建目录；无效请求不应进入审批队列。
    func validateArguments(argumentsJSON: String) throws {
        let args = ToolArguments.parse(argumentsJSON)
        func invalid(_ reason: String) -> ToolExecutionFailure {
            ToolExecutionFailure(message: "Invalid shell invocation: \(reason). Nothing was executed. Correct the arguments; do not switch to host mode to bypass a sandbox failure.")
        }
        let mode = executionMode(args)
        guard mode == "sandbox" || mode == "host" else { throw invalid("execution_mode must be sandbox or host") }
        guard args["working_directory"] == nil || args["working_directory"] is String,
              let path = resolvedWorkingDirectory(for: args), !path.contains("\0") else {
            throw invalid("a valid workspace working_directory is required")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw invalid("working_directory does not exist or is not a directory")
        }
        if let service = fileAreaService, service.scopedRoots != nil {
            guard mode == "sandbox" else { throw invalid("host scripts are unavailable in a workspace-scoped conversation; use project_build for approved project checks") }
            _ = try service.resolveManaged(path)
        }
        if mode == "host" {
            guard args["program"] == nil, args["arguments"] == nil,
                  let script = args["script"] as? String,
                  !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !script.contains("\0"), script.utf8.count <= 512 * 1024,
                  !ShellFileRedirection.isRequested(args) else { throw invalid("host mode requires script text without standard I/O file fields") }
        } else {
            guard let tokens = Self.commandTokens(args), let program = tokens.first else {
                throw invalid("provide program plus literal arguments for one command; pipes, redirection, expansion and compound scripts are unsupported; use repo_search/files_read_range or managed file tools")
            }
            guard Self.resolveExecutable(program, workingDirectory: URL(fileURLWithPath: path)) != nil else {
                throw invalid("the executable could not be resolved using the fixed command search locations")
            }
            let name = (program as NSString).lastPathComponent
            if fileAreaService?.scopedRoots != nil, name == "ls",
               Self.readOnlyCommand(args) != nil, scopedReadOnlyCommand(args) == nil {
                throw invalid("ls cannot list paths outside the referenced folders. Use files_list inside the workspace or ask the user to reference the required folder")
            }
            if name == "grep" || (name == "sed" && tokens.dropFirst().first == "-n") {
                guard scopedReadOnlyCommand(args) != nil else {
                    throw invalid("this search or line-read cannot be verified in the working folder; use repo_search or files_read_range, or pass a supported literal program and arguments")
                }
            }
        }
        if let value = args["read_only_workspace"] {
            guard CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(),
                  value as? Bool == false || limitedPlan(args)?.profile == .python else {
                throw invalid("read_only_workspace requires isolated python3 -c CODE or a single in-scope UTF-8 .py file (up to 32 KiB), without redirects or artifact_paths")
            }
        }
        for key in ["stdin_file", "stdout_file", "stderr_file"] where args[key] != nil {
            guard let value = args[key] as? String, !value.isEmpty,
                  !value.contains("\0"), !value.contains("\n"), !value.contains("\r") else {
                throw invalid("\(key) must be a nonempty file path")
            }
        }
        if let rawMode = args["output_mode"] {
            guard let value = rawMode as? String, ShellFileRedirection.Mode(rawValue: value) != nil,
                  args["stdout_file"] != nil || args["stderr_file"] != nil else {
                throw invalid("output_mode requires an output file and must be create, overwrite or append")
            }
        }
    }

    /// 脚本是否可以被静态证明为只读且完全落在会话工作区内。
    /// 这是自动审核与权限模式共用的唯一判定，避免两处白名单逐渐漂移。
    func isReadOnlyCommand(argumentsJSON: String) -> Bool {
        let args = ToolArguments.parse(argumentsJSON)
        guard args["stdout_file"] == nil, args["stderr_file"] == nil, args["output_mode"] == nil else { return false }
        return scopedReadOnlyCommand(args) != nil
    }

    func scopedReadOnlyCommand(_ args: [String: Any]) -> ShellReadOnlyCommand? {
        guard executionMode(args) == "sandbox", let command = Self.readOnlyCommand(args) else { return nil }
        guard let rootPath = workspaceRoot ?? defaultWorkingDirectory,
              let root = FileAreaService.expandHome(rootPath),
              let directoryPath = resolvedWorkingDirectory(for: args),
              let directory = FileAreaService.expandHome(directoryPath) else {
            return nil
        }
        let roots = fileAreaService?.scopedRoots ?? [root]
        guard command.isInside(workspaces: roots, directory: directory) else { return nil }
        if let service = fileAreaService, service.scopedRoots != nil {
            for url in [directory] + command.operandURLs(in: directory) {
                guard (try? service.resolveManaged(url.path)) != nil else { return nil }
            }
        }
        return command
    }

    /// For operands outside cwd, mount only a directory that was already granted
    /// to the conversation. A mutable operand path must never become a new bookmark root.
    func additionalReadRoots(_ command: ShellReadOnlyCommand?, in directory: URL) -> [URL] {
        guard let command else { return [] }
        let roots = fileAreaService?.scopedRoots ?? (workspaceRoot ?? defaultWorkingDirectory).flatMap(FileAreaService.expandHome).map { [$0] } ?? []
        let outside = command.operandURLs(in: directory).filter { !FileAreaService.isInside($0, root: directory) }
        let selected = outside.compactMap { target in
            roots.filter { FileAreaService.isInside(target, root: $0) }.max(by: { $0.path.count < $1.path.count })
        }
        return Array(Set(selected)).sorted { $0.path < $1.path }
    }

    /// These plans never grant a writable working directory. A missing plan cannot
    /// inherit the identity of one that was previously reviewed.
    struct LimitedPlan {
        enum Profile: String { case mkdir = "shell_mkdir", create = "shell_create", python = "shell_python" }
        let profile: Profile
        let directory: TaskDirectoryIdentity
        let executable: String
        let reads: [String]
        let writes: [String]
        var code: String? = nil
        var file: String? = nil
        var interpreterDigest: String? = nil

        // A conservative veto, never a proof of safety. Even after model approval
        // the signed runner receives no write grant for the working directory.
        var requiresManualReview: Bool {
            guard let code else { return false }
            return ShellRunTool.isHighRisk(code) || code.range(
                of: #"\b(os\.(remove|replace|system)|unlink|rmtree|rmdir|rename|truncate|chmod|chown|popen|exec|eval)\s*\(|\bsubprocess\b"#,
                options: .regularExpression) != nil
        }

        func identity(_ json: String, space: AppSpace) -> String {
            let evidence = ["space": space.rawValue, "profile": profile.rawValue, "executable": executable,
                "cwd": directory.canonicalPath, "device": String(directory.device), "inode": String(directory.inode),
                "interpreter_digest": interpreterDigest ?? "", "code": code ?? "", "reads": reads.joined(separator: "\0"), "writes": writes.joined(separator: "\0")]
            return "shell-limited#" + AutoReviewDigest.make(toolName: "shell_run", argumentsJSON: json,
                taskScope: nil, policyVersion: AutoReviewService.ruleVersion, evidence: evidence)
        }
    }

    // /usr/bin/python3 launches xcrun, which cannot run inside App Sandbox.
    // Only consider fixed Apple installations, never PATH or a project venv.
    private static let pythonLocations = ["/Library/Developer/CommandLineTools", "/Applications/Xcode.app/Contents/Developer"]
    private static func pythonInterpreter(_ program: String) -> URL? {
        for root in pythonLocations {
            let path = root + "/usr/bin/python3"
            guard program == "python3" || program == "/usr/bin/python3" || program == path else { continue }
            let interpreter = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            if interpreter.path.hasPrefix(root + "/Library/Frameworks/Python3.framework/Versions/"),
               FileManager.default.isExecutableFile(atPath: interpreter.path) { return interpreter }
        }
        return nil
    }

    static func verifiedPython(_ plan: LimitedPlan) -> Bool {
        let url = URL(fileURLWithPath: plan.executable)
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard let digest = plan.interpreterDigest,
              SecRequirementCreateWithString(#"anchor apple and identifier "com.apple.python3""# as CFString,
                                             [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures),
                                         requirement) == errSecSuccess else { return false }
        return ScriptFileIdentity.digest(at: url) == digest
    }

    func limitedPlan(_ args: [String: Any]) -> LimitedPlan? {
        guard approvalPolicy == .persistentPerSpace, executionMode(args) == "sandbox",
              let service = fileAreaService, service.scopedRoots != nil,
              args["stdin_file"] == nil, args["artifact_paths"] == nil,
              let tokens = Self.commandTokens(args), let program = tokens.first else { return nil }
        let output = args["stdout_file"] != nil || args["stderr_file"] != nil
        let python = (program as NSString).lastPathComponent == "python3"
        let mkdir = ["mkdir", "/bin/mkdir"].contains(program)
        guard output || python || mkdir,
              let path = resolvedWorkingDirectory(for: args),
              let cwd = try? service.resolveManaged(path), cwd.path == path,
              let directory = try? TaskDirectoryIdentity.capture(cwd),
              ScriptSandbox.permitsProjectRoot(cwd),
              python || !Self.isHighRisk(tokens.joined(separator: " ")) else { return nil }
        func target(_ raw: String) -> URL? {
            guard !raw.isEmpty, !raw.contains("\0"), !raw.split(separator: "/").contains("..") else { return nil }
            let url = (raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : cwd.appendingPathComponent(raw)).standardizedFileURL
            guard url.path.hasPrefix(path + "/"), (try? service.resolveManaged(url.path))?.path == url.path,
                  !ScriptSandbox.privateRoots(space: space).contains(where: { FileAreaService.isInside(url, root: $0) }) else { return nil }
            return url
        }
        if output {
            guard args["output_mode"] == nil || args["output_mode"] as? String == "create",
                  let command = scopedReadOnlyCommand(args),
                  command.executable.hasPrefix("/bin/") || command.executable.hasPrefix("/usr/bin/") else { return nil }
            let names = ["stdout_file", "stderr_file"].compactMap { args[$0] as? String }
            let writes = names.compactMap { target($0)?.path }
            guard !writes.isEmpty, writes.count == names.count, Set(writes).count == writes.count else { return nil }
            return LimitedPlan(profile: .create, directory: directory, executable: command.executable,
                reads: [path] + additionalReadRoots(command, in: cwd).map(\.path), writes: writes)
        }
        guard !ShellFileRedirection.isRequested(args) else { return nil }
        if mkdir {
            guard tokens.count == 2 || (tokens.count == 3 && tokens[1] == "-p"),
                  let name = tokens.last, !name.hasPrefix("-"), let url = target(name) else { return nil }
            return LimitedPlan(profile: .mkdir, directory: directory, executable: "/bin/mkdir",
                reads: [path], writes: [url.path])
        }
        guard python, args["program"] != nil, args["read_only_workspace"] as? Bool != false,
              let interpreter = Self.pythonInterpreter(program),
              let digest = ScriptFileIdentity.digest(at: interpreter) else { return nil }
        let code: String
        var file: String?
        if tokens.count == 3, tokens[1] == "-c" {
            code = tokens[2]
        } else {
            guard args["read_only_workspace"] as? Bool == true, tokens.count == 2,
                  !tokens[1].hasPrefix("-"), let url = target(tokens[1]), url.pathExtension == "py",
                  let bytes = try? ScriptFileIdentity.read(url, root: cwd, limit: 32 * 1024),
                  let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else { return nil }
            code = text
            file = url.path
        }
        guard code.utf8.count <= 32 * 1024, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return LimitedPlan(profile: .python, directory: directory, executable: interpreter.path,
            reads: [path], writes: [], code: code, file: file, interpreterDigest: digest)
    }

    func autoReviewEvidence(argumentsJSON: String) -> [String: String] {
        guard let plan = limitedPlan(ToolArguments.parse(argumentsJSON)) else { return [:] }
        var evidence = ["execution_profile": plan.profile.rawValue, "space": space.rawValue,
            "execution_identity": plan.identity(argumentsJSON, space: space),
            "working_directory": plan.directory.canonicalPath, "executable": plan.executable,
            "network": "false", "child_processes": "false", "workspace_writable": "false"]
        if let code = plan.code, !plan.requiresManualReview {
            let runner: ScriptAppSandbox?
            switch sandboxBackend {
            case .bundled: runner = try? .bundled(space: space)
            case .injected(let signed): runner = signed
            case .compatibility: runner = nil
            }
            evidence["interpreter_digest"] = plan.interpreterDigest
            evidence["executor_verified"] = Self.verifiedPython(plan) && runner?.identifier == "com.agroom.runner.\(space.rawValue)" ? "true" : "false"
            evidence["code"] = code
            evidence["flags"] = "-I -B -S"
            evidence["evidence_truncated"] = "false"
        }
        return evidence
    }

    func readTargets(argumentsJSON: String) -> [String] {
        let args = ToolArguments.parse(argumentsJSON)
        if let plan = limitedPlan(args) { return plan.reads }
        guard let command = scopedReadOnlyCommand(args), let cwd = resolvedWorkingDirectory(for: args) else { return [] }
        return [cwd] + additionalReadRoots(command, in: URL(fileURLWithPath: cwd)).map(\.path)
    }

    func approvalRoute(argumentsJSON: String) -> ApprovalRoute {
        if let plan = limitedPlan(ToolArguments.parse(argumentsJSON)) {
            if plan.requiresManualReview { return .manualOnly }
            return plan.profile == .python ? .modelReviewable : .deterministic
        }
        guard !ShellFileRedirection.isRequested(ToolArguments.parse(argumentsJSON)),
              approvalPolicy != .confirmEveryTime,
              isReadOnlyCommand(argumentsJSON: argumentsJSON) else {
            return .manualOnly
        }
        return .deterministic
    }

    /// 缺少调用参数时保守归类；具体调用按沙箱只读、沙箱工作区写、宿主执行区分。
    var permissionClass: PermissionClass { .codeExecution }

    func permissionClass(argumentsJSON: String) -> PermissionClass {
        let args = ToolArguments.parse(argumentsJSON)
        guard executionMode(args) == "sandbox", sandboxInvocation(for: args) != nil else { return .codeExecution }
        if limitedPlan(args)?.profile == .python { return .confinedCodeExecution }
        // 内核限制到工作目录；按文件写范围检查，不能绕过技能/子任务的交集。
        return isReadOnlyCommand(argumentsJSON: argumentsJSON) ? .readOnly : .workspaceMutation
    }

    func writeTargets(argumentsJSON: String) -> [String] {
        guard permissionClass(argumentsJSON: argumentsJSON) == .workspaceMutation else { return [] }
        let args = ToolArguments.parse(argumentsJSON)
        guard let path = resolvedWorkingDirectory(for: args) else { return [] }
        if let plan = limitedPlan(args) { return plan.writes }
        var targets = scopedReadOnlyCommand(args) == nil ? [path] : []
        for key in ["stdout_file", "stderr_file"] {
            guard let value = args[key] as? String, !value.isEmpty else { continue }
            targets.append((value.hasPrefix("/") ? URL(fileURLWithPath: value)
                : URL(fileURLWithPath: path).appendingPathComponent(value)).standardizedFileURL.path)
        }
        return targets
    }

    func executionMode(_ args: [String: Any]) -> String {
        guard let raw = args["execution_mode"] else { return "sandbox" }
        return raw as? String ?? "invalid"
    }

    func sandboxInvocation(for args: [String: Any]) -> (executable: URL, arguments: [String])? {
        guard let tokens = Self.commandTokens(args), let program = tokens.first,
              let directory = resolvedWorkingDirectory(for: args),
              let executable = Self.resolveExecutable(program, workingDirectory: URL(fileURLWithPath: directory)) else { return nil }
        return (executable, Array(tokens.dropFirst()))
    }

    /// 结构化参数原样传递。script 仅作旧调用兼容；两种形式必须互斥。
    static func commandTokens(_ args: [String: Any]) -> [String]? {
        if let program = args["program"] {
            guard args["script"] == nil, let program = program as? String, !program.isEmpty,
                  let arguments = args["arguments"] as? [String], arguments.count <= 4096,
                  ([program] + arguments).allSatisfy({ !$0.contains("\0") }),
                  ([program] + arguments).reduce(0, { $0 + $1.utf8.count }) <= 512 * 1024 else { return nil }
            return [program] + arguments
        }
        guard args["arguments"] == nil,
              let script = args["script"] as? String, script.utf8.count <= 512 * 1024,
              !script.contains("\0"), let segments = topLevelSegments(script), segments.count == 1 else { return nil }
        return strictTokens(segments[0])
    }

    static func readOnlyCommand(_ args: [String: Any]) -> ShellReadOnlyCommand? {
        guard let tokens = commandTokens(args) else { return nil }
        return ShellReadOnlyCommand.parse(arguments: tokens, stdinAvailable: args["stdin_file"] is String)
    }

    /// 授权范围：Shell 脚本（脚本 + 工作目录 + 空间 + 会话工作区）
    var confirmationScope: ConfirmationRequirement.Scope { .script }

    /// 「本轮允许此脚本」的授权键：由授权上下文确定性计算；
    /// 上下文不可构造（脚本为空）时不可授权
    func roundAuthorizationKey(argumentsJSON: String) -> String? {
        guard let context = approvalContext(for: argumentsJSON),
              let drafts = persistentRuleDrafts(for: argumentsJSON) else { return nil }
        return Self.executionKey(context: context, drafts: drafts)
    }

    func executionAuthorizationKey(argumentsJSON: String) -> String? {
        let args = ToolArguments.parse(argumentsJSON)
        if let plan = limitedPlan(args) { return plan.identity(argumentsJSON, space: space) }
        guard executionMode(args) == "sandbox", !ShellFileRedirection.isRequested(args),
              let context = approvalContext(for: argumentsJSON), let tokens = Self.commandTokens(args),
              let directory = resolvedWorkingDirectory(for: args),
              let drafts = Self.ruleDrafts(tokens: tokens, workingDirectory: directory,
                space: space.rawValue, workspaceRoot: workspaceRoot, reusableOnly: false) else { return nil }
        return Self.executionKey(context: context, drafts: drafts)
    }

    private static func executionKey(context: ShellApprovalContext, drafts: [ShellRuleDraft]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(drafts) else { return nil }
        return "shell_run#" + Self.approvalKey(for: context)
            + ":" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 持久规则（跨轮「始终允许」，结构化身份）

    /// 系统可执行文件搜索路径：持久规则的 executable identity 与执行环境都固定为它。
    /// 不继承用户 PATH，避免同名程序或 rc 文件改变实际执行目标。
    static let hardenedSearchPath = "/usr/bin:/bin:/usr/sbin:/sbin"

    /// 解释器型程序：只给「带脚本文件」的调用出规则。
    /// `python3 -c '…'` / `node -e '…'` / `python3 -m …` 这类内联代码不出规则。
    private static let interpreterPrograms: Set<String> = [
        "python", "python3", "node", "deno", "ruby", "perl", "php", "sh", "bash", "zsh"
    ]

    /// 包装 / 改变环境的段：不做“跳过”，直接拒绝生成持久规则。
    /// 这些结构会隐藏真正执行的命令（`source x && ls`、`env FOO=bar ls`、`nohup ls`）。
    private static let wrapperPrograms: Set<String> = [
        "cd", "export", "source", ".", "unset", "umask", "env", "nohup", "time",
        "command", "builtin", "exec", "eval", "xargs", "sudo", "doas"
    ]

    /// 不允许生成持久规则的程序：破坏性动词与网络/凭据类工具。
    private static let noRulePrograms: Set<String> = [
        "rm", "rmdir", "mv", "dd", "mkfs", "fdisk", "diskutil", "chmod", "chown", "chflags",
        "truncate", "tee", "kill", "pkill", "killall", "launchctl", "shutdown", "reboot", "halt",
        "sudo", "doas", "su", "security", "defaults", "dscl", "scutil", "systemsetup",
        "curl", "wget", "ssh", "scp", "nc", "osascript"
    ]

    /// 持久规则候选：只有能被严格解析成“固定可执行文件 + 固定 argv + 脚本摘要”的
    /// 调用才返回非 nil。包装结构、命令替换、环境赋值、未知语法、解析失败一律 nil。
    static func ruleDrafts(
        for script: String,
        workingDirectory: String,
        space: String,
        workspaceRoot: String?
    ) -> [ShellRuleDraft]? {
        guard let tokens = commandTokens(["script": script]) else { return nil }
        return ruleDrafts(tokens: tokens, workingDirectory: workingDirectory, space: space, workspaceRoot: workspaceRoot)
    }

    static func ruleDrafts(tokens: [String], workingDirectory: String, space: String,
                                   workspaceRoot: String?, reusableOnly: Bool = true) -> [ShellRuleDraft]? {
        let text = tokens.joined(separator: " ")
        guard !Self.isHighRisk(text), !text.contains("-delete"), !text.contains("-exec"),
              let rawProgram = tokens.first else { return nil }
        let directory = URL(fileURLWithPath: workingDirectory).standardizedFileURL.resolvingSymlinksInPath()
        // `FOO=bar cmd` 会改变执行环境；不再跳过赋值后继续归纳。
        if rawProgram.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil {
            return nil
        }
        let programName = (rawProgram as NSString).lastPathComponent.lowercased()
        guard !programName.isEmpty, !Self.wrapperPrograms.contains(programName),
              !Self.noRulePrograms.contains(programName),
              (!reusableOnly || !Self.interpreterPrograms.contains(programName)) else { return nil }
        guard let executable = Self.resolveExecutable(rawProgram, workingDirectory: directory) else {
            return nil
        }
        let systemRoots = ["/usr/bin/", "/bin/", "/usr/sbin/", "/sbin/"]
        let isSystem = systemRoots.contains { executable.path.hasPrefix($0) }
        // 可写目录内的内容可在两次调用之间变化。只读调用才可复用批准。
        guard !reusableOnly || Self.readOnlyCommand(["program": rawProgram, "arguments": Array(tokens.dropFirst())]) != nil else { return nil }
        let executableDigest: String?
        if isSystem {
            executableDigest = nil
        } else {
            guard let digest = ScriptFileIdentity.digest(at: executable) else { return nil }
            executableDigest = digest
        }
        let rest = Array(tokens.dropFirst())
        var arguments = rest
        var scriptPath: String?
        var scriptDigest: String?
        if Self.interpreterPrograms.contains(programName) {
            guard !rest.contains(where: { $0 == "-c" || $0 == "-e" || $0 == "-m" || $0 == "-" }) else {
                return nil
            }
            guard let scriptArgument = rest.first(where: { !$0.hasPrefix("-") }) else { return nil }
            let candidate = scriptArgument.hasPrefix("/")
                ? URL(fileURLWithPath: scriptArgument)
                : directory.appendingPathComponent(scriptArgument)
            let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: executable.path),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let data = try? Data(contentsOf: resolved) else { return nil }
            scriptPath = resolved.path
            scriptDigest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let index = arguments.firstIndex(of: scriptArgument) {
                arguments[index] = resolved.path
            }
        }
        return [ShellRuleDraft(
            executablePath: executable.path,
            executableDigest: executableDigest,
            arguments: arguments,
            scriptPath: scriptPath,
            scriptDigest: scriptDigest,
            workingDirectory: directory.path,
            space: space,
            workspaceRoot: workspaceRoot?.isEmpty == false ? workspaceRoot : nil,
            pathEnvironment: Self.hardenedSearchPath,
            policyVersion: ShellApprovalRule.currentPolicyVersion
        )]
    }

    /// 展示/兼容入口：返回已解析命令的展示前缀；不能解析时返回 nil。
    static func approvalPrefixes(for script: String) -> [[String]]? {
        guard let drafts = ruleDrafts(
            for: script,
            workingDirectory: FileManager.default.currentDirectoryPath,
            space: AppSpace.work.rawValue,
            workspaceRoot: nil
        ) else { return nil }
        return drafts.map { [$0.executablePath] + $0.arguments }
    }

    /// 按顶层分隔符切段。拒绝任何无法可靠解释的结构：
    /// 未闭合引号、命令替换、反引号、转义、重定向、后台执行、子 shell/分组、变量。
    private static func topLevelSegments(_ script: String) -> [String]? {
        var segments: [String] = []
        var current = ""
        var quote: Character?

        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { segments.append(trimmed) }
            current = ""
        }

        var index = script.startIndex
        while index < script.endIndex {
            let character = script[index]
            let after = script.index(after: index)

            if let open = quote {
                // 双引号内的 $/反引号仍是命令替换；单引号内虽为字面量，
                // 但为了规则可审计，统一拒绝任何 shell 展开字符。
                if character == "$" || character == "`" || character == "\\" {
                    return nil
                }
                current.append(character)
                if character == open { quote = nil }
                index = after
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                current.append(character)
            case "\\":
                return nil
            case "$":
                return nil
            case "`":
                return nil
            case ">", "<":
                return nil
            case "&":
                return nil
            case ";", "\n", "|", "(", ")", "{", "}", "*", "?", "[", "]", "~", "!", "=", "#":
                return nil
            default:
                current.append(character)
            }
            index = script.index(after: index)
        }
        guard quote == nil else { return nil }
        flush()
        return segments.isEmpty ? nil : segments
    }

    /// 严格分词：未闭合引号、变量、命令替换、转义一律返回 nil。
    private static func strictTokens(_ segment: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var started = false
        var quote: Character?
        for character in segment {
            if let open = quote {
                if character == "$" || character == "`" || character == "\\" {
                    return nil
                }
                if character == open {
                    quote = nil
                } else {
                    current.append(character)
                }
                started = true
                continue
            }
            if character == "\"" || character == "'" {
                quote = character
                started = true
            } else if character == "$" || character == "`" || character == "\\" {
                return nil
            } else if character == " " || character == "\t" {
                if started {
                    tokens.append(current)
                    current = ""
                    started = false
                }
            } else {
                current.append(character)
                started = true
            }
        }
        guard quote == nil else { return nil }
        if started { tokens.append(current) }
        return tokens
    }

    /// 解析可执行文件身份：程序名在固定 PATH 内查找；含 `/` 时相对工作目录解析。
    /// 返回解析符号链接后的绝对路径，避免同名程序或 PATH 变化复用旧授权。
    static func resolveExecutable(_ raw: String, workingDirectory: URL) -> URL? {
        let candidate: URL
        if raw.hasPrefix("/") {
            candidate = URL(fileURLWithPath: raw)
        } else if raw.contains("/") {
            candidate = workingDirectory.appendingPathComponent(raw)
        } else if raw == "rg" {
            // 仅对已知只读工具增加安装位置，不把整个 Homebrew PATH 交给脚本。
            let ripgrep = ShellReadOnlyCommand.resolvedRipgrepExecutable()
            guard !ripgrep.isEmpty else { return nil }
            candidate = URL(fileURLWithPath: ripgrep)
        } else {
            let matches = Self.hardenedSearchPath
                .split(separator: ":")
                .map { URL(fileURLWithPath: String($0)).appendingPathComponent(raw) }
                .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
            guard let first = matches.first else { return nil }
            candidate = first
        }
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        // /usr/bin/git 是 xcrun 跳板；真实 git 才能在 App Sandbox 中直接运行。
        if resolved.path == "/usr/bin/git" {
            let selected = URL(fileURLWithPath: "/var/db/xcode_select_link").resolvingSymlinksInPath()
            let developers = [ProcessInfo.processInfo.environment["DEVELOPER_DIR"], selected.path,
                              "/Library/Developer/CommandLineTools", "/Applications/Xcode.app/Contents/Developer"].compactMap { $0 }
            if let actual = developers.map({ URL(fileURLWithPath: $0).appendingPathComponent("usr/bin/git") })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
                return actual.resolvingSymlinksInPath()
            }
            return nil
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: resolved.path) else { return nil }
        return resolved
    }

    /// 系统目录前缀匹配：前为起始/空白/引号，后接 `/` 或空白/结束，避免 `/etcetera` 误命中
    /// 注意前置断言同时排除 `~` / `$` / `}`：`~/Library/Logs/x.log`、`${HOME}/Library`
    /// 是用户家目录下的日常写入，不该被当成系统路径而升级为逐次硬确认
    static let systemPathPattern =
        #"(?<![\w/~$}])/(system|library|etc|private|usr|bin|sbin|var)(?=/|\s|["']|$)"#
    /// 根路径 `/`：仅前后为分隔符/空白/结束时命中
    static let rootPathPattern = #"(?:^|[\s"'=(;|&])/(?=\s|$|["'])"#
}
