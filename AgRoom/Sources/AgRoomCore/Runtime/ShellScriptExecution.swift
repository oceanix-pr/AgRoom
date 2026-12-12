import Foundation
import CryptoKit
import Darwin
import AgRoomScriptIPC

extension ShellRunTool {

    /// 解析调用的脚本文本（已去首尾空白）
    private func scriptText(of argumentsJSON: String) -> String {
        let args = ToolArguments.parse(argumentsJSON)
        if args["program"] != nil, let tokens = Self.commandTokens(args), let data = try? JSONEncoder().encode(tokens) {
            return String(decoding: data, as: UTF8.self)
        }
        return ToolArguments.string(args, "script").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func persistentRuleDrafts(for argumentsJSON: String) -> [ShellRuleDraft]? {
        let args = ToolArguments.parse(argumentsJSON)
        guard scopedReadOnlyCommand(args) != nil, !ShellFileRedirection.isRequested(args),
              let tokens = Self.commandTokens(args),
              let workingDirectory = resolvedWorkingDirectory(for: args) else { return nil }
        return Self.ruleDrafts(
            tokens: tokens,
            workingDirectory: workingDirectory,
            space: space.rawValue,
            workspaceRoot: workspaceRoot
        )
    }

    /// 持久规则覆盖判定：命中即免确认（跨轮、跨重启）。
    /// 硬确认在引擎侧先行判定；旧规则/过期规则不参与匹配。
    func isCoveredByPersistentRule(argumentsJSON: String) -> Bool {
        guard approvalPolicy == .persistentPerSpace, let ruleStore,
              let drafts = persistentRuleDrafts(for: argumentsJSON) else { return false }
        return ruleStore.covers(drafts)
    }

    /// 「始终允许 …」按钮候选（完整解析后的命令身份）；nil = 该脚本不出此按钮
    func persistentApprovalCandidates(argumentsJSON: String) -> [String]? {
        guard approvalPolicy == .persistentPerSpace, ruleStore != nil,
              let drafts = persistentRuleDrafts(for: argumentsJSON) else { return nil }
        return drafts.map { draft in
            ([draft.executablePath] + draft.arguments).map { String(reflecting: $0) }.joined(separator: " ")
        }
    }

    /// 把该脚本的结构化规则写进规则库；返回是否落盘成功
    func persistApprovalRule(argumentsJSON: String) -> Bool {
        guard approvalPolicy == .persistentPerSpace, let ruleStore,
              let drafts = persistentRuleDrafts(for: argumentsJSON) else { return false }
        return ruleStore.add(drafts, origin: scriptText(of: argumentsJSON))
    }

    func requiresHardConfirmation(argumentsJSON: String) -> Bool {
        requiredReason(for: argumentsJSON) != nil
    }

    func hardConfirmationReason(argumentsJSON: String) -> ConfirmationRequirement.HardReason {
        requiredReason(for: argumentsJSON, explainUnverified: true) ?? .unspecified
    }

    private func requiredReason(for argumentsJSON: String, explainUnverified: Bool = false) -> ConfirmationRequirement.HardReason? {
        let args = ToolArguments.parse(argumentsJSON)
        guard executionMode(args) == "sandbox" else { return .hostExecution }
        if let raw = args["output_mode"] as? String, let mode = ShellFileRedirection.Mode(rawValue: raw) {
            switch mode {
            case .overwrite: return .outputOverwrite
            case .append: return .outputAppend
            case .create: break
            }
        }
        if approvalPolicy == .confirmEveryTime { return .headlessContext }
        if approvalPolicy == .scopedBackground && !isReadOnlyCommand(argumentsJSON: argumentsJSON) { return .headlessContext }
        if let plan = limitedPlan(args) { return plan.requiresManualReview ? .highRiskCommand : nil }
        guard let command = scopedReadOnlyCommand(args) else {
            // This branch is always hard. Resolving the display label is unnecessary for policy checks.
            return explainUnverified ? unverifiedReason(args, source: argumentsJSON) : .readOnlyUnverified
        }
        // Only a verified grep/sed can exempt a literal pattern or filename from the verb check.
        if command.executable == "/usr/bin/grep" || command.executable == "/usr/bin/sed" { return nil }
        return Self.isHighRisk(Self.commandTokens(args)?.joined(separator: " ") ?? scriptText(of: argumentsJSON)) ? .highRiskCommand : nil
    }

    private func unverifiedReason(_ args: [String: Any], source: String) -> ConfirmationRequirement.HardReason {
        let tokens = Self.commandTokens(args)
        if Self.isHighRisk(tokens?.joined(separator: " ") ?? scriptText(of: source)) { return .highRiskCommand }
        // The executor requests a writable cwd. Only label
        // familiar system file utilities by resolved identity; never infer writes from argv text.
        if let program = tokens?.first, let cwd = resolvedWorkingDirectory(for: args),
           let executable = Self.resolveExecutable(program, workingDirectory: URL(fileURLWithPath: cwd)),
           ["/bin/cp", "/bin/mv", "/bin/rm", "/bin/mkdir", "/bin/rmdir", "/bin/chmod", "/usr/bin/touch"].contains(executable.path) {
            return .directoryWrite
        }
        return .readOnlyUnverified
    }

    /// 可信执行摘要：按实际解析结果披露读取/写入/产物范围与联网、子进程能力。
    /// 宿主执行明确标注为「无法核验强制边界」，不能展示成受控白名单。
    func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? {
        let args = ToolArguments.parse(argumentsJSON)
        let host = executionMode(args) == "host"
        let tokens = Self.commandTokens(args) ?? []
        let cwd = resolvedWorkingDirectory(for: args)
        var details: [String] = []
        if let program = tokens.first { details.append("program=\(program)") }
        if tokens.count > 1 { details.append("argv=\(tokens.dropFirst().joined(separator: " "))") }
        if let cwd { details.append("cwd=\(cwd)") }
        if let timeout = args["timeout_seconds"] as? Int { details.append("timeout=\(timeout)s") }

        if host {
            return ToolApprovalPresentation(
                executionKind: .hostCommand, startingDirectory: cwd,
                resourceAccess: .host,
                network: ToolApprovalPresentation.Capability(allowed: true, detail: "host_network"),
                childProcesses: ToolApprovalPresentation.Capability(allowed: true, detail: "host_processes"),
                reasonCode: "host_execution",
                constraintSources: ["space", "sessionWorkspace", "mode"],
                executionDetails: details
            )
        }

        guard let cwd else {
            return ToolApprovalPresentation(
                executionKind: .sandboxCommand,
                resourceAccess: .init(verified: false),
                network: .init(allowed: false),
                childProcesses: .init(allowed: false),
                reasonCode: "sandbox_command",
                constraintSources: ["space", "executor"],
                executionDetails: details
            )
        }
        let limited = limitedPlan(args)
        if let limited, limited.profile == .mkdir {
            return ToolApprovalPresentation(executionKind: .fileMutation,
                resourceAccess: .init(writable: limited.writes, verified: true),
                network: .init(allowed: false), childProcesses: .init(allowed: false),
                reasonCode: "file_mutation", constraintSources: ["space", "sessionWorkspace", "mode"],
                executionDetails: details)
        }
        if let limited, limited.profile == .python {
            details.append("interpreter=" + limited.executable)
            details.append("flags=-I -B -S")
        }
        let command = scopedReadOnlyCommand(args)
        let readOnly = command != nil || limited?.profile == .python
        var outputs: [String] = []
        for key in ["stdout_file", "stderr_file"] {
            guard let value = args[key] as? String, !value.isEmpty else { continue }
            let url = value.hasPrefix("/") ? URL(fileURLWithPath: value)
                : URL(fileURLWithPath: cwd).appendingPathComponent(value)
            outputs.append(url.standardizedFileURL.path)
        }
        var readable = [cwd] + additionalReadRoots(command, in: URL(fileURLWithPath: cwd)).map(\.path)
        if let stdin = args["stdin_file"] as? String, !stdin.isEmpty {
            let url = stdin.hasPrefix("/") ? URL(fileURLWithPath: stdin)
                : URL(fileURLWithPath: cwd).appendingPathComponent(stdin)
            readable.append(url.standardizedFileURL.path)
        }
        return ToolApprovalPresentation(
            executionKind: .sandboxCommand,
            resourceAccess: ToolApprovalPresentation.ResourceAccess(
                readable: readable,
                writable: readOnly ? outputs : [cwd],
                outputs: outputs,
                temporary: [ToolApprovalPresentation.ScopeToken.runTemporary],
                executorContainer: ToolApprovalPresentation.ScopeToken.executorContainer,
                systemBaseline: true,
                verified: true
            ),
            network: .init(allowed: false),
            childProcesses: .init(allowed: false),
            reasonCode: limited?.profile == .python ? "shell_python" :
                (readOnly && outputs.isEmpty ? "sandbox_read_only" : "sandbox_command"),
            constraintSources: ["space", "sessionWorkspace", "executor"],
            executionDetails: details
        )
    }

    /// 由调用参数构造授权上下文；脚本为空时返回 nil（无法授权）
    func approvalContext(for argumentsJSON: String) -> ShellApprovalContext? {
        let args = ToolArguments.parse(argumentsJSON)
        let script = scriptText(of: argumentsJSON)
        guard !script.isEmpty else { return nil }
        return ShellApprovalContext(
            script: script,
            resolvedWorkingDirectory: resolvedWorkingDirectory(for: args) ?? "",
            space: space.rawValue,
            workspaceRoot: workspaceRoot,
            policyVersion: Self.policyVersion
        )
    }

    /// 授权键：对授权上下文做确定性编码（键序固定）后取完整 SHA-256 hex。
    /// 完整脚本入键（不再截断），任一维度变化即产生新键
    static func approvalKey(for context: ShellApprovalContext) -> String {
        // 确定性编码：键排序固定，保证同一上下文在任意进程/任意时间得到同一字节序列
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(context)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 实际工作目录：显式参数 > 默认会话工作区 > nil（进程继承）。
    /// 解析符号链接并标准化——授权键与执行目录都用解析后的路径，
    /// 符号链接指向变化即视为新的授权上下文（必须重新确认）
    func resolvedWorkingDirectory(for args: [String: Any]) -> String? {
        let explicit = ToolArguments.string(args, "working_directory")
            .trimmingCharacters(in: .whitespaces)
        let chosen = explicit.isEmpty ? (defaultWorkingDirectory ?? "") : explicit
        guard !chosen.isEmpty else { return nil }
        return URL(fileURLWithPath: chosen)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    /// 高风险命令分级判定：命中即逐次硬确认（无视本轮授权）。
    /// 分级而非纯子串匹配——只读动词读取系统路径不再误报（如 `ls /private/tmp`），
    /// 破坏性动词只有在目标落在系统路径时才升级为硬确认。
    /// 此检查只标记高风险语法；未通过静态只读核验的命令仍需硬确认。
    static func isHighRisk(_ script: String) -> Bool {
        let lowered = script.lowercased()

        // 一、危险动词 / 结构：命中即硬确认，与目标路径无关
        let dangerousPatterns = [
            #"\bsudo\b"#, #"\bdoas\b"#, #"\bsu\b"#,
            #"\blaunchctl\b"#, #"\bcsrutil\b"#, #"\bspctl\b"#, #"\bnvram\b"#,
            #"\bbless\b"#, #"\bkmutil\b"#, #"\bsecurity\b"#, #"\bdscl\b"#,
            #"\bscutil\b"#, #"\bsystemsetup\b"#, #"\bdefaults\s+write\b"#,
            #"\bshutdown\b"#, #"\breboot\b"#, #"\bhalt\b"#, #"\bkillall\b"#, #"\bpkill\b"#,
            #"\bdiskutil\b"#, #"\bfdisk\b"#, #"\bmkfs\b"#,
            #"\bdd\s+(if|of)="#,
            #"\beval\b"#, #"\bbase64\s+-[a-z]*d"#, #"\|\s*(sh|bash|zsh)\b"#
        ]
        if dangerousPatterns.contains(where: { Self.matches($0, in: lowered) }) {
            return true
        }
        // 写重定向到 /dev 下的设备：/dev/null、/dev/stdout、/dev/stderr、/dev/tty 是常规
        // 丢弃/回显，其余（/dev/disk0、/dev/rdisk*…）视为破坏性系统写入。
        // 不能笼统匹配 `>\s*/dev/`——`2>/dev/null` 是只读命令的常见写法，误判会把只读
        // 脚本升级成逐次硬确认，自动审核和「本轮允许」都无法放行
        if Self.writesNonSinkDevice(lowered) {
            return true
        }

        // 二、破坏性文件动词 / 写重定向，且目标落在系统路径 → 硬确认
        let hitsSystemPath = Self.matches(Self.systemPathPattern, in: lowered)
            || Self.matches(Self.rootPathPattern, in: lowered)
        if hitsSystemPath {
            let destructive = #"(?<![\w-])(rm|mv|cp|chmod|chown|chflags|truncate|tee)(?![\w-])"#
            if Self.matches(destructive, in: lowered) || Self.matches(#">>?"#, in: lowered) {
                return true
            }
            // find 的删除 / 执行分支同样视为破坏性
            if Self.matches(#"\bfind\b[^\n]*(-delete|-exec)\b"#, in: lowered) {
                return true
            }
        }

        // 未命中高风险语法并不等同于已证明只读。
        return false
    }

    /// 正则命中（脚本已转小写，模式均为小写）
    static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    /// 写重定向目标是否落在 /dev 下的非丢弃设备。
    /// 只匹配重定向符号后的目标（`cat /dev/rdisk0` 这类只读读取不算写入）；
    /// 目标缺失、含子路径（/dev/fd/3）一律按危险处理。
    private static func writesNonSinkDevice(_ script: String) -> Bool {
        let pattern = #">>?\s*/dev/([^\s;&|)"'<>]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return true }
        let range = NSRange(script.startIndex..<script.endIndex, in: script)
        let sinks: Set<String> = ["null", "stdout", "stderr", "tty"]
        for match in regex.matches(in: script, range: range) {
            guard match.numberOfRanges > 1,
                  let targetRange = Range(match.range(at: 1), in: script) else { return true }
            if !sinks.contains(String(script[targetRange])) { return true }
        }
        return false
    }

    func execute(argumentsJSON: String) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: nil)
    }

    func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: authorizationKey,
            readOnlyRequired: false)
    }

    func sideEffectClass(argumentsJSON: String) -> ToolSideEffectClass {
        !ShellFileRedirection.isRequested(ToolArguments.parse(argumentsJSON)) && isReadOnlyCommand(argumentsJSON: argumentsJSON)
            ? .readOnly : .nonIdempotentWrite
    }

    func execute(argumentsJSON: String, authorizationKey: String?, permittedSideEffectClass: ToolSideEffectClass) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: authorizationKey,
                          readOnlyRequired: permittedSideEffectClass == .readOnly)
    }

    /// 受管只读工具复用 Shell 沙箱，但执行时不允许降级到可写命令。
    func executeVerifiedReadOnly(argumentsJSON: String) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: nil,
            readOnlyRequired: true)
    }

    func execute(argumentsJSON: String, authorizationKey: String?,
                         readOnlyRequired: Bool) async throws -> String {
        try validateArguments(argumentsJSON: argumentsJSON)
        let args = ToolArguments.parse(argumentsJSON)
        if readOnlyRequired && !isReadOnlyCommand(argumentsJSON: argumentsJSON) {
            throw ToolExecutionFailure(message: "The requested command no longer passes the sandbox read-only policy; nothing was executed.")
        }
        let script = ToolArguments.string(args, "script")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var timeout = Self.defaultTimeout
        if let seconds = args["timeout_seconds"] as? Int, seconds > 0 {
            timeout = TimeInterval(min(max(seconds, 10), Int(Self.maxTimeout)))
        }

        // 工作目录：显式指定 > 默认会话工作区 > 进程继承；解析符号链接后校验存在性
        // （防模型幻觉路径静默落空）
        let workingDirectory = resolvedWorkingDirectory(for: args)
        if let dir = workingDirectory {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw LLMError.configurationError(
                    reason: "shell_run working_directory does not exist or is not a directory: \(dir)"
                )
            }
        }

        let mode = executionMode(args)
        guard mode == "sandbox" || mode == "host" else {
            throw LLMError.configurationError(reason: "execution_mode must be sandbox or host. Nothing was executed.")
        }
        if let service = fileAreaService, service.scopedRoots != nil {
            guard let workingDirectory else {
                throw ToolExecutionFailure(message: "A referenced workspace folder is required. Nothing was executed.")
            }
            _ = try service.resolveManaged(workingDirectory)
            guard mode == "sandbox" else {
                throw ToolExecutionFailure(message: "Host scripts cannot enforce this workspace's referenced-folder boundary. Use sandbox execution or managed file tools; use project_build for explicitly approved project checks. Nothing was executed.")
            }
        }
        if mode == "sandbox" {
            return try await executeSandbox(argumentsJSON: argumentsJSON, args: args,
                timeout: timeout, authorizationKey: authorizationKey, readOnlyRequired: readOnlyRequired)
        }

        guard !script.isEmpty, !script.contains("\0"), args["program"] == nil, args["arguments"] == nil,
              !ShellFileRedirection.isRequested(args) else {
            throw ToolExecutionFailure(message: "Host execution requires script only. Structured commands and standard I/O file fields are sandbox-only. Nothing was executed.")
        }

        // 只读快速通道：解析成功直接 exec 固定路径程序（不经 zsh/PATH/启动脚本）。
        // git 命令还需确定会话工作区根以注入 ceiling 等硬化环境变量；
        // 根不可用时回退 zsh 普通路径——硬化不到位不享受免 shell 通道
        var repositoryCeiling: String?
        var fastPath = ShellReadOnlyCommand.parse(script)
        if let command = fastPath, command.needsRepositoryCeiling {
            if let rootPath = workspaceRoot ?? defaultWorkingDirectory,
               let expanded = FileAreaService.expandHome(rootPath) {
                let root = expanded.standardizedFileURL.resolvingSymlinksInPath()
                repositoryCeiling = root.deletingLastPathComponent().path
            } else {
                fastPath = nil
            }
        }
        // 只读复合脚本（连接符/管道/工作区内 cd/白名单重定向）：经 `zsh -f` 执行，
        // 这是逐次确认后的宿主入口；不读启动文件、PATH 固定为系统目录。
        var hardenedScript = false
        if fastPath == nil,
           let rootPath = workspaceRoot ?? defaultWorkingDirectory,
           let root = FileAreaService.expandHome(rootPath),
           let directoryPath = workingDirectory,
           let directory = FileAreaService.expandHome(directoryPath),
           ShellReadOnlyCommand.parseScript(script, workspaceRoot: root, initialDirectory: directory) != nil {
            hardenedScript = true
        }
        guard authorizationKey == nil else {
            throw ToolExecutionFailure(message: "Host execution cannot reuse a sandbox approval. Request a fresh hard confirmation.")
        }
        let executableURL: URL
        let processArguments: [String]
        if let command = fastPath {
            executableURL = URL(fileURLWithPath: command.executable)
            processArguments = command.injectedPrefix + command.arguments + command.injectedSuffix
        } else if hardenedScript {
            executableURL = URL(fileURLWithPath: "/bin/zsh")
            processArguments = ["-f", "-c", script]
        } else {
            executableURL = URL(fileURLWithPath: "/bin/zsh")
            processArguments = ["-c", script]
        }
        // 环境变量注入：AGROOM_SPACE_DIR / AGROOM_DATABASE_PATH 等上下文。
        // 可硬化的只读宿主脚本使用最小环境，避免宿主 RC、代理、动态库注入等
        // 无关配置改变命令行为；普通脚本保留完整继承环境。
        var environment: [String: String]
        if fastPath != nil || hardenedScript {
            environment = [:]
            for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "SHELL"] {
                if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
                    environment[key] = value
                }
            }
            environment["PATH"] = Self.hardenedSearchPath
        } else {
            environment = ProcessInfo.processInfo.environment
        }
        for (key, value) in environmentContext where !value.isEmpty {
            environment[key] = value
        }
        if hardenedScript {
            // 只读复合宿主脚本只能命中系统程序：覆盖继承/注入的 PATH
            environment["PATH"] = Self.hardenedSearchPath
        }
        if let dir = workingDirectory, environment["AGROOM_SPACE_DIR"] == nil {
            // 未提供空间上下文时至少暴露实际工作目录，脚本内 $AGROOM_SPACE_DIR 总是可用
            environment["AGROOM_SPACE_DIR"] = dir
        }
        if let ceiling = repositoryCeiling {
            // git 只读快速通道硬化（写在 environmentContext 之后，不允许被覆盖）：
            // 不读系统级配置、禁凭据提示挂起、限定仓库发现范围。
            environment["GIT_CONFIG_NOSYSTEM"] = "1"
            environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_CEILING_DIRECTORIES"] = ceiling
        }

        let plan = ScriptExecutionPlan(executable: executableURL, arguments: processArguments,
            directory: URL(fileURLWithPath: workingDirectory ?? FileManager.default.currentDirectoryPath),
            environment: environment, timeout: timeout, sandbox: nil)
        let observation = try await ShellArtifactObservation.prepare(directory: plan.directory, args: args,
            denied: ScriptSandbox.privateRoots(space: space), readOnly: fastPath != nil || hardenedScript)
        let result = await ChildProcessRunner.run(try plan.request(label: "shell_run",
            outputLimit: Self.maxOutputLength, mergeStandardError: true))
        let discovered = try await observedArtifacts(observation, result: result, directory: workingDirectory, timeout: timeout)
        return try resultText(result, workingDirectory: workingDirectory, timeout: timeout) + discovered
    }

    private func executeSandbox(argumentsJSON: String, args: [String: Any], timeout: TimeInterval,
                                authorizationKey: String?, readOnlyRequired: Bool) async throws -> String {
        guard let invocation = sandboxInvocation(for: args), let path = resolvedWorkingDirectory(for: args) else {
            throw ToolExecutionFailure(message: "Sandbox execution requires one executable command with literal arguments and a verified working directory. No pipes, redirection, expansion or background jobs were executed. Use file/Python tools for processing; do not retry a sandbox denial with host mode.")
        }
        guard ScriptSandbox.permitsProjectRoot(URL(fileURLWithPath: path)) else { throw ScriptIsolationError.invalidScope }
        let limited = limitedPlan(args)
        if let authorizationKey {
            let current = limited?.identity(argumentsJSON, space: space) ?? executionAuthorizationKey(argumentsJSON: argumentsJSON)
            guard authorizationKey == current, !authorizationKey.hasPrefix("shell-limited#") || limited != nil else {
                throw ToolExecutionFailure(message: "The approved command changed. Nothing was executed; request a fresh approval.")
            }
        }
        if let limited {
            guard limited.directory.canonicalPath == path,
                  limited.profile == .python || limited.executable == invocation.executable.path,
                  limited.directory.matches(URL(fileURLWithPath: path)) else { throw ScriptIsolationError.invalidScope }
            if limited.profile == .mkdir {
                guard !readOnlyRequired, let service = fileAreaService, let target = limited.writes.first else {
                    throw ScriptIsolationError.invalidScope
                }
                try Task.checkCancellation()
                _ = try service.createDirectory(at: target, parents: invocation.arguments.first == "-p", exactTarget: true)
                return "execution mode: managed mkdir\nworking dir: \(path); exit code: 0"
            }
        } else if args["read_only_workspace"] as? Bool == true {
            throw ScriptIsolationError.invalidScope
        }
        let runner: ScriptAppSandbox?
        switch sandboxBackend {
        case .bundled: runner = try ScriptAppSandbox.bundled(space: space)
        case .compatibility: runner = nil
        case .injected(let injected): runner = injected
        }
        let base: URL
        if case .bundled = sandboxBackend {
            base = PythonSpacePaths.root(space: space).appendingPathComponent("shell-runs")
        } else {
            base = FileManager.default.temporaryDirectory.appendingPathComponent("agroom-shell-tests")
        }
        let run = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let home = run.appendingPathComponent("home")
        let temporary = run.appendingPathComponent("tmp")
        for directory in [home, temporary] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: run) }
        let directory = URL(fileURLWithPath: path)
        // 静态只读程序即使重定向输出，也只获工作目录读取；输出由宿主按目标发布。
        let verifiedCommand = scopedReadOnlyCommand(args)
        if let limited, limited.profile == .create {
            guard verifiedCommand?.executable == limited.executable,
                  [path] + additionalReadRoots(verifiedCommand, in: directory).map(\.path) == limited.reads else {
                throw ScriptIsolationError.invalidScope
            }
        }
        let readOnly = verifiedCommand != nil || limited?.profile == .python
        if readOnlyRequired && (!readOnly || ShellFileRedirection.isRequested(args)) {
            throw ToolExecutionFailure(message: "The requested command no longer passes the sandbox read-only policy; nothing was executed.")
        }
        var environment = ["PATH": Self.hardenedSearchPath, "HOME": home.path, "TMPDIR": temporary.path,
                           "LANG": "en_US.UTF-8", "AGROOM_SPACE_DIR": path]
        var arguments = invocation.arguments
        if let limited, let code = limited.code {
            guard let runner, runner.identifier == "com.agroom.runner.\(space.rawValue)" else {
                throw ScriptIsolationError.unavailable
            }
            // Pass the exact reviewed UTF-8 source, never re-open the script by name.
            arguments = ["-I", "-B", "-S", "-c", code]
            if let file = limited.file {
                let bootstrap = "import sys; __file__ = sys.argv[1]; source = sys.argv[2]; sys.argv = [__file__]; exec(compile(source, __file__, 'exec'))"
                arguments = ["-I", "-B", "-S", "-c", bootstrap, file, code]
            }
        } else if let command = verifiedCommand {
            arguments = command.injectedPrefix + command.arguments + command.injectedSuffix
            if command.needsRepositoryCeiling {
                environment["GIT_CONFIG_NOSYSTEM"] = "1"
                environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
                environment["GIT_TERMINAL_PROMPT"] = "0"
                let repoRoot = fileAreaService?.scopedRoots?.filter { FileAreaService.isInside(directory, root: $0) }
                    .max(by: { $0.path.count < $1.path.count }) ?? URL(fileURLWithPath: workspaceRoot ?? path)
                environment["GIT_CEILING_DIRECTORIES"] = repoRoot.deletingLastPathComponent().path
            }
        }
        var denied = ScriptSandbox.privateRoots(space: space)
        if let workspaceRoot {
            let root = URL(fileURLWithPath: workspaceRoot).standardizedFileURL.resolvingSymlinksInPath()
            denied += ScriptSandbox.legacyRunRoots(in: fileAreaService?.scopedRoots ?? [root])
        }
        let io = try ShellFileRedirection.isRequested(args)
            ? ShellFileRedirection(args: args, directory: directory, denied: denied) : nil
        if let limited {
            guard (io?.destinations.map { $0.url.path } ?? []) == limited.writes,
                  io == nil || io?.mode == .create else { throw ScriptIsolationError.invalidScope }
        }
        let writes = [home, temporary] + (readOnly ? [] : [directory])
        let extraReads = additionalReadRoots(verifiedCommand, in: directory)
        let executable = (limited?.executable ?? verifiedCommand?.executable).map { URL(fileURLWithPath: $0) } ?? invocation.executable
        var plan = ScriptExecutionPlan(executable: executable, arguments: arguments, directory: directory,
            environment: environment, timeout: timeout,
            sandbox: ScriptSandbox(readRoots: [directory, run] + extraReads + PythonExecutor.systemReadRoots,
                writeRoots: writes, deniedRoots: denied))
        plan.standardIO = try io?.stage(in: temporary)
        plan.resourceBudget = ChildProcessBudget(maximumResidentBytes: ScriptRunnerLimits.maximumResidentBytes,
            maximumOutputBytes: ScriptRunnerLimits.maximumOutputBytes,
            maximumOutputFiles: ScriptRunnerLimits.maximumOutputFiles, outputRoots: [home, temporary])
        var request: ChildProcessRequest
        if let runner {
            request = try await runner.request(plan: plan, label: "shell_run", outputLimit: Self.maxOutputLength)
            request.mergeStandardError = io?.destinations.isEmpty != false
        } else {
            request = try plan.request(label: "shell_run", outputLimit: Self.maxOutputLength, mergeStandardError: true)
        }
        let observation = try await ShellArtifactObservation.prepare(directory: directory, args: args, denied: denied, readOnly: readOnly)
        if let limited {
            guard limited.directory.matches(directory),
                  limited.profile != .python || Self.verifiedPython(limited) else { throw ScriptIsolationError.invalidScope }
        }
        let result = await ChildProcessRunner.run(request)
        let discovered = try await observedArtifacts(observation, result: result, directory: path, timeout: timeout)
        if result.outcome.isCancelled { throw CancellationError() }
        if let io {
            let captured = try io.collect(result, temporary: temporary, previewLimit: Self.maxOutputLength)
            if !result.succeeded, captured.files.contains(where: { $0.1.count >= 64 * 1024 * 1024 }) {
                throw ToolExecutionFailure(message: "Redirected output reached the 64 MiB file limit. The command failed; no redirected files were published.")
            }
            let text = try resultText(captured.result, workingDirectory: path, timeout: timeout)
            try Task.checkCancellation()
            var files: [URL] = []
            var publicationError: (any Error)?
            var published = ""
            do { published = try io.publish(captured, expectedRoot: limited?.directory, didPublish: { files.append($0) }) }
            catch { publicationError = error }
            try await ToolArtifactCapture.recordAll(files, root: directory)
            if let publicationError { throw publicationError }
            return "execution mode: sandbox (offline)\n" + text + (published.isEmpty ? "" : "\n" + published) + discovered
        }
        return "execution mode: sandbox (offline)\n" + (try resultText(result, workingDirectory: path, timeout: timeout)) + discovered
    }

    private func observedArtifacts(_ observation: ShellArtifactObservation?, result: ChildProcessResult,
                                   directory: String?, timeout: TimeInterval) async throws -> String {
        do { return try await observation?.finish(result) ?? "" }
        catch {
            let execution: String
            do { execution = try resultText(result, workingDirectory: directory, timeout: timeout) }
            catch { execution = error.localizedDescription }
            throw ToolExecutionFailure(message: execution + "\n" + error.localizedDescription)
        }
    }

    private func resultText(_ result: ChildProcessResult, workingDirectory: String?, timeout: TimeInterval) throws -> String {
        let output = [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch result.outcome {
        case .cancelled:
            throw CancellationError()
        case .timedOut:
            throw LLMError.configurationError(
                reason: "shell_run timed out after \(Int(timeout))s and was terminated. "
                    + "Partial output:\n\(output)"
            )
        case .indeterminate(let reason):
            throw LLMError.configurationError(
                reason: "shell_run stopped, but the process tree's final state could not be confirmed "
                    + "(\(reason)). Do not retry this command automatically; check for side effects first."
            )
        case .launchFailed(let reason):
            throw LLMError.configurationError(reason: "shell_run could not start: \(reason)")
        case .resourceLimited(let reason):
            throw ToolExecutionFailure(message: "shell_run resource limit reached (\(reason)). No staged outputs were published. Check side effects before retrying.")
        case .exited:
            break
        }

        let exitLine = "exit code: \(result.exitCode)"
        let dirLine = workingDirectory.map { "working dir: \($0)" }
        let suffix = dirLine == nil ? exitLine : "\(dirLine!); \(exitLine)"
        let text = output.isEmpty
            ? "Command completed with no output (\(suffix))."
            : output + "\n(\(suffix))"
        // 非零退出是命令语义的一部分（如 grep 无匹配返回 1、测试失败返回非 0），
        // 必须如实标记为失败并保留完整输出与退出码，由模型按用途解释；
        // 统一显示「执行成功」会让轨迹与事实不符。
        if result.exitCode != 0 {
            throw ToolExecutionFailure(message: text)
        }
        return text
    }
}
