import Foundation
import CryptoKit
import Darwin
import AgRoomScriptIPC

/// 执行技能包内自带的 Python 脚本（OpenClaw 式"技能目录 = 工作目录"）：
/// 脚本以技能文件夹为工作目录原地运行，包内相对路径资源可直接访问；
/// 输出按约定写 scratch/（不进入技能资源清单）。
/// 策略：首次运行需用户确认；用户「本轮允许此脚本」后同一轮内不再询问。
/// 授权只属于当前一轮运行（RoundAuthorizationStore），不写 UserDefaults、不跨轮、不跨重启。
public struct SkillRunScriptTool: DispatcherTool {
    let store: SkillStore
    let executor: PythonExecutor
    let usageLog: SkillUsageLog
    /// nil = 不额外限制；子代理传挂载名单，未挂载技能不能执行脚本。
    let allowedSkillNames: Set<String>?
    /// 授权策略版本：升级即让旧的本轮授权失效。
    static let authorizationPolicyVersion = 7

    public var requiresConfirmation: Bool { true }
    /// 技能脚本只在强制离线的包快照中执行，写入限于运行产物。
    public var permissionClass: PermissionClass { .confinedCodeExecution }

    /// 离线技能脚本可按冻结包和实际脚本内容交给模型审核。
    public func approvalRoute(argumentsJSON: String) -> ApprovalRoute { .modelReviewable }

    public func autoReviewEvidence(argumentsJSON: String) -> [String: String] {
        let args = ToolArguments.parse(argumentsJSON)
        let name = ToolArguments.string(args, "name")
        let path = ToolArguments.string(args, "path")
        guard !name.isEmpty, !path.isEmpty,
              (try? validateArguments(argumentsJSON: argumentsJSON)) != nil,
              let scriptURL = try? store.scriptURL(name: name, relativePath: path),
              let skillRoot = try? store.folderURL(for: name),
              let data = try? ScriptFileIdentity.read(scriptURL, limit: 32 * 1024 + 1) else {
            return ["execution_profile": "skill_snapshot", "network": "false",
                    "child_processes": "false", "executor_verified": executor.hasVerifiedSandboxBackend ? "true" : "false",
                    "evidence_truncated": "true"]
        }
        let truncated = data.count > 32 * 1024
        let script = String(decoding: data.prefix(32 * 1024), as: UTF8.self)
        let digest = (try? ScriptBundleSnapshot(root: skillRoot).digest) ?? ""
        let requirements = (try? store.requirementsText(name: name)) ?? nil
        return [
            "execution_profile": "skill_snapshot",
            "network": "false",
            "child_processes": "false",
            "executor_verified": executor.hasVerifiedSandboxBackend ? "true" : "false",
            "environment_identity": executor.environmentIdentity ?? "",
            "package_digest": digest,
            "script_text": script,
            "requirements_text": String((requirements ?? "").prefix(8 * 1024)),
            "evidence_truncated": truncated ? "true" : "false",
        ]
    }

    /// 授权范围：脚本（技能名 + 相对路径）
    public var confirmationScope: ConfirmationRequirement.Scope { .script }

    /// 「本轮允许此脚本」的授权键：技能名 + 脚本路径 + 实际内容摘要 + 参数 + 实际工作目录 +
    /// 技能库位置（空间隔离）+ 环境标识 + 技能执行依赖摘要 + 策略版本。
    /// 任一项变化（含被导入的辅助脚本改动、解释器环境切换）都必须重新判定授权。
    public func roundAuthorizationKey(argumentsJSON: String) -> String? {
        guard let context = authorizationContext(argumentsJSON) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(context) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "skill_run_script#" + digest
    }

    public init(
        store: SkillStore,
        executor: PythonExecutor,
        usageLog: SkillUsageLog? = nil,
        allowedSkillNames: [String]? = nil
    ) {
        self.store = store
        self.executor = executor
        self.usageLog = usageLog ?? SkillUsageLog(skillsDirectoryURL: store.directoryURL)
        self.allowedSkillNames = allowedSkillNames.map(Set.init)
    }

    public var definition: ToolDefinition {
        ToolDefinition(
            name: "skill_run_script",
            description: "Run a Python script bundled inside a skill folder. "
                + "The script runs offline in a frozen copy of the skill folder, preserving relative resources and local imports; "
                + "writes are limited to 'scratch/', and network access and child processes are blocked. "
                + "If the skill declares dependencies in scripts/requirements.txt, they are checked before running: "
                + "missing packages are reported with the target environment and nothing is executed — install them "
                + "with python_package_manage (which asks the user) and run again. "
                + "The first run of each script asks the user for approval; later runs of the same script in the same turn proceed automatically.",
            parametersSchemaJSON: #"{"type":"object","properties":{"name":{"type":"string","description":"Skill name"},"path":{"type":"string","description":"Script path relative to the skill folder, e.g. 'scripts/analyze.py'"},"args":{"type":"array","items":{"type":"string"},"description":"Optional command-line arguments passed to the script"},"parameters":{"type":"object","description":"Structured input required by skills with input-schema. The host validates it and passes --agroom-parameters plus one JSON argument; never place this reserved option in args."},"input_paths":{"type":"array","items":{"type":"string"},"maxItems":32,"description":"Absolute workspace inputs to grant read-only. Defaults to none."},"timeout_seconds":{"type":"number","description":"Optional timeout in seconds (5-120, default 30)"}},"required":["name","path"]}"#
        )
    }

    public func execute(argumentsJSON: String) async throws -> String {
        try await execute(argumentsJSON: argumentsJSON, authorizationKey: roundAuthorizationKey(argumentsJSON: argumentsJSON))
    }

    /// 确认前与执行前共用：停用技能不能进入审核或复用旧授权。
    public func validateArguments(argumentsJSON: String) throws {
        let args = ToolArguments.parse(argumentsJSON)
        let name = ToolArguments.string(args, "name")
        let path = ToolArguments.string(args, "path")
        guard !name.isEmpty, !path.isEmpty else {
            throw LLMError.configurationError(reason: "skill_run_script requires 'name' and 'path' arguments")
        }
        guard allowedSkillNames?.contains(name) != false else {
            throw LLMError.configurationError(reason: "Skill '\(name)' is not available in this context.")
        }
        _ = try executor.selectedInputs(args)
        try store.requireEnabled(name: name)
        guard let metadata = store.skill(named: name) else { throw SkillContractError.invalidSchema("SKILL.md") }
        _ = try Self.scriptArguments(args, metadata: metadata)
    }

    public func execute(argumentsJSON: String, authorizationKey: String?) async throws -> String {
        try validateArguments(argumentsJSON: argumentsJSON)
        let args = ToolArguments.parse(argumentsJSON)
        let name = ToolArguments.string(args, "name")
        let path = ToolArguments.string(args, "path")

        // 入口脚本、技能根目录与符号链接均由 SkillStore 校验（防目录穿越）
        let scriptURL = try store.scriptURL(name: name, relativePath: path)
        let skillRoot = try store.folderURL(for: name)
        guard let approvedContext = authorizationContext(argumentsJSON) else {
            throw ToolExecutionFailure(message: "The skill execution scope could not be verified. Nothing was executed.")
        }
        guard let authorizationKey, roundAuthorizationKey(argumentsJSON: argumentsJSON) == authorizationKey else {
            throw ToolExecutionFailure(message: "The approved skill package changed. Nothing was executed; request a fresh approval.")
        }

        // 依赖声明（scripts/requirements.txt）：执行前检查，缺失只上报、不隐式安装。
        // 安装必须走 python_package_manage 的既有确认策略；不依赖模型从 traceback 猜依赖。
        if let text = (try? store.requirementsText(name: name)) ?? nil,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = SkillRequirements.parse(text)
            guard parsed.rejected.isEmpty else {
                throw ToolExecutionFailure(message: Self.rejectedDeclarationMessage(
                    skill: name, rejected: parsed.rejected
                ))
            }
            let missing = await SkillRequirements.missing(
                requirements: parsed.requirements, executor: executor
            )
            guard missing.isEmpty else {
                let environment = await executor.currentEnvironment()
                throw ToolExecutionFailure(message: Self.missingDependenciesMessage(
                    skill: name, missing: missing, environment: environment
                ))
            }
        }

        // 依赖核对含 await：恢复后再次检查，停用时不创建产物目录。
        try store.requireEnabled(name: name)
        // 预建输出目录（scratch/ 约定）：工作目录是技能根目录，因此落在技能根下；
        // 落在 scripts/ 下会被资源清单当成技能文件列出（运行产物应被 isRuntimeArtifact 过滤）
        try? FileManager.default.createDirectory(
            at: skillRoot.appendingPathComponent("scratch", isDirectory: true),
            withIntermediateDirectories: true
        )

        guard let currentMetadata = store.skill(named: name) else { throw SkillContractError.invalidSchema("SKILL.md") }
        let cliArgs = try Self.scriptArguments(args, metadata: currentMetadata)
        var timeout = PythonExecutor.defaultTimeout
        if let seconds = args["timeout_seconds"] as? Double {
            timeout = min(max(seconds, 5), 120)
        }

        // 经统一启动器执行：工作目录 = 技能根目录，模块搜索路径含入口脚本目录与技能根目录
        guard let metadata = store.skill(named: name), authorizationContext(argumentsJSON) == approvedContext else {
            throw ToolExecutionFailure(message: "The skill package or environment changed after approval. Nothing was executed; request a fresh approval.")
        }
        let result = try await executor.executeSkillScript(
            entryURL: scriptURL,
            skillRoot: skillRoot,
            arguments: cliArgs,
            timeout: timeout,
            expectedDependencyDigest: approvedContext.dependencyDigest,
            expectedEnvironmentIdentity: approvedContext.environmentIdentity,
            workspaceInputs: approvedContext.inputs,
            validateBeforeLaunch: { [store] in try store.requireEnabled(name: name) }
        )
        let header = "exit=\(result.exitCode) duration=\(String(format: "%.2f", result.duration))s"
            + (result.timedOut ? " TIMED_OUT" : "")
        // 使用记录：脚本执行成败（失败详情是 AI 重写最有价值的反馈源）
        usageLog.record(SkillUsageEntry(
            skill: name, tool: "skill_run_script", time: Date(),
            success: result.succeeded,
            detail: "script \(path): \(header)\n\(result.displayOutput)"
        ))
        var output = header + "\n" + result.displayOutput
        if let directory = result.outputDirectory {
            var failed = false
            for item in result.skillOutputs.values.sorted(by: { $0.path < $1.path }) {
                do {
                    let published = skillRoot.appendingPathComponent("scratch").appendingPathComponent(item.path)
                    try await ToolArtifactCapture.record(directory.appendingPathComponent(item.path), root: directory,
                        logicalPath: result.succeeded ? published.path : nil,
                        expected: item.stamp)
                } catch { failed = true }
            }
            if failed {
                ToolArtifactCapture.current?.evidence = .init(requiresManualRecovery: true)
                throw ToolExecutionFailure(message: output + "\nSome output versions could not be saved. Inspect the existing files before retrying.")
            }
        }
        if !result.succeeded {
            if case .indeterminate = result.outcome {
                ToolArtifactCapture.current?.evidence = .init(requiresManualRecovery: true)
            }
            if let directory = result.outputDirectory {
                output += "\nPartial artifacts retained in the run directory: " + directory.path
            }
            throw ToolExecutionFailure(message: output)
        }
        // 产物契约校验：写入机器可读回执，供引擎做「已完成 / 未完成」判定
        if let receipt = Self.artifactReceipt(metadata: metadata, result: result, output: output) {
            ToolArtifactCapture.current?.evidence = ToolExecutionEvidence(skillAssessment: receipt)
            output += "\n" + Self.completionMarker(receipt)
        }
        return output
    }

    // MARK: 产物契约校验

    /// 可读输出保留兼容标记。引擎通过调用专属的结构化回执取得可信结论。
    static let completionMarkerPrefix = "[agroom-completion] "
    /// 脚本声明产出路径的回执标记行前缀
    static let outputMarkerPrefix = "[agroom-output] "

    static func completionMarker(_ assessment: TaskCompletionAssessment) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(assessment),
              let json = String(data: data, encoding: .utf8) else {
            return completionMarkerPrefix + "{}"
        }
        return completionMarkerPrefix + json
    }

    /// 产物校验：只依据实际执行与文件校验，不从模型自然语言里猜路径。
    /// 候选路径 = 技能声明的 outputs ∪ 脚本回执 `[agroom-output] <相对路径>`。
    /// 没有候选（技能未声明产物契约）时返回 nil → 引擎按「未评估」收尾。
    static func artifactReceipt(
        metadata: Skill,
        result: PythonExecutionResult,
        output: String
    ) -> TaskCompletionAssessment? {
        let declared = Array(Set(metadata.outputs).union(metadata.outputSchemas.keys)).sorted()
        let reported = reportedOutputPaths(in: output).filter { !declared.contains($0) }
        let candidates = declared + reported
        guard !candidates.isEmpty else { return nil }
        for relative in candidates {
            if let failure = verifyArtifact(
                result: result,
                skill: metadata.name,
                relativePath: relative,
                requiredFields: metadata.outputRequiredFields,
                schema: metadata.outputSchemas[relative]
            ) {
                return failure
            }
        }
        return TaskCompletionAssessment(status: .completed, skill: metadata.name)
    }

    /// 脚本回执声明的产出相对路径
    private static func reportedOutputPaths(in output: String) -> [String] {
        output.split(separator: "\n").compactMap { line in
            guard line.hasPrefix(outputMarkerPrefix) else { return nil }
            let path = line.dropFirst(outputMarkerPrefix.count).trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path
        }
    }

    /// 单个产物校验：存在、可读、由本轮生成、格式与必需字段符合契约。
    /// 返回 nil 表示通过；返回评估表示「未完成 + 原因」。
    private static func verifyArtifact(
        result: PythonExecutionResult,
        skill: String,
        relativePath: String,
        requiredFields: [String],
        schema: String?
    ) -> TaskCompletionAssessment? {
        let parts = relativePath.split(separator: "/").filter { $0 != "." }
        guard !relativePath.hasPrefix("/"), !parts.contains(".."), parts.first == "scratch", parts.count > 1 else {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillArtifactInvalid,
                skill: skill, path: relativePath, detail: "expected a path in skill scratch"
            )
        }
        let path = parts.dropFirst().joined(separator: "/")
        guard let data = result.skillOutputs[path]?.data else {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillArtifactMissing,
                skill: skill, path: relativePath,
                detail: result.inheritedSkillPaths.contains(path) ? "predates this run" : "file not found"
            )
        }
        guard (path as NSString).pathExtension.lowercased() == "json" else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillArtifactInvalid,
                skill: skill, path: relativePath, detail: "not valid JSON"
            )
        }
        if let schema {
            do { try SkillJSONContract.validate(object, schema: schema) }
            catch {
                return TaskCompletionAssessment(status: .incomplete, code: .skillArtifactInvalid,
                    skill: skill, path: relativePath, detail: "output contract failed at " + ((error as? SkillContractError)?.field ?? "$"))
            }
        }
        guard !requiredFields.isEmpty else { return nil }
        guard let dictionary = object as? [String: Any] else {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillArtifactInvalid,
                skill: skill, path: relativePath, detail: "JSON is not an object"
            )
        }
        let missing = requiredFields.filter { dictionary[$0] == nil }
        guard missing.isEmpty else {
            return TaskCompletionAssessment(
                status: .incomplete, code: .skillArtifactInvalid,
                skill: skill, path: relativePath,
                detail: "missing fields: " + missing.joined(separator: ", ")
            )
        }
        return nil
    }

    /// 缺失依赖的结构化提示：列出缺少的包、版本要求与目标环境，
    /// 并说明安装入口与「未执行」事实，避免模型从 traceback 猜依赖或重复试跑
    static func missingDependenciesMessage(
        skill: String,
        missing: [SkillRequirements.Missing],
        environment: PythonEnvironment?
    ) -> String {
        let interpreter = environment?.interpreter ?? PythonRuntimeManager.shared.status().pythonPath ?? "unavailable"
        let environmentKind: String
        if let environment {
            environmentKind = environment.isVirtual ? "space virtual environment" : "base interpreter"
        } else {
            environmentKind = "base interpreter"
        }
        let lines = missing.map { item -> String in
            let requirement = item.specifier.isEmpty ? "" : " (declared: \(item.specifier))"
            let state = item.installedVersion.map { "installed \($0)" } ?? "not installed"
            return "- \(item.name) — \(state)\(requirement)"
        }
        return "Skill '\(skill)' needs dependencies declared in scripts/requirements.txt that are not "
            + "available, so the script was not executed.\n"
            + "Environment: \(interpreter) [\(environmentKind)]\n"
            + "Missing:\n" + lines.joined(separator: "\n") + "\n"
            + "Install them with python_package_manage (each install asks the user for approval), "
            + "then run this script again. Nothing was executed."
    }

    /// 声明文件不合规的提示：拒绝 pip 选项、URL、本地路径与直接引用等取值
    static func rejectedDeclarationMessage(skill: String, rejected: [String]) -> String {
        "Skill '\(skill)' has an invalid scripts/requirements.txt, so nothing was executed.\n"
            + "Only plain distribution names with restricted version specifiers are accepted "
            + "(for example 'pandas' or 'python-docx==0.8.11'); pip options, URLs, local paths, "
            + "direct references and environment markers are rejected.\n"
            + "Rejected lines:\n" + rejected.map { "- \($0)" }.joined(separator: "\n")
    }

    /// 可信摘要：技能包只读、运行产物写 scratch/；执行器容器与系统基线仍可访问。
    public func approvalPresentation(argumentsJSON: String) -> ToolApprovalPresentation? {
        let args = ToolArguments.parse(argumentsJSON)
        let name = ToolArguments.string(args, "name")
        let path = ToolArguments.string(args, "path")
        guard (try? validateArguments(argumentsJSON: argumentsJSON)) != nil else { return nil }
        guard let inputs = try? executor.selectedInputs(args) else { return nil }
        let root = (try? store.folderURL(for: name))?.standardizedFileURL.path
        let timeout = Int((args["timeout_seconds"] as? Double)
            ?? (args["timeout_seconds"] as? Int).map(Double.init)
            ?? PythonExecutor.defaultTimeout)
        guard let metadata = store.skill(named: name), let cliArgs = try? Self.scriptArguments(args, metadata: metadata) else { return nil }
        var details = ["skill=\(name)", "script=\(path)", "timeout=\(timeout)s"]
        if !cliArgs.isEmpty { details.append("args=\(cliArgs.joined(separator: " "))") }
        if let environment = executor.environmentIdentity { details.append("environment=\(environment)") }
        return ToolApprovalPresentation(
            executionKind: .offlineSkill,
            resourceAccess: ToolApprovalPresentation.ResourceAccess(
                readable: [root].compactMap { $0 } + [ToolApprovalPresentation.ScopeToken.skillPackage]
                    + executor.approvalPaths(for: inputs),
                writable: [ToolApprovalPresentation.ScopeToken.skillScratch],
                outputs: [ToolApprovalPresentation.ScopeToken.skillScratch],
                temporary: [ToolApprovalPresentation.ScopeToken.runTemporary],
                executorContainer: ToolApprovalPresentation.ScopeToken.executorContainer,
                systemBaseline: true,
                verified: true
            ),
            network: .init(allowed: false),
            childProcesses: .init(allowed: false),
            reasonCode: "offline_skill",
            constraintSources: ["space", "skill", "executor"],
            executionDetails: details
        )
    }

    private struct AuthorizationContext: Codable, Equatable {
        let skill: String
        let path: String
        let arguments: [String]
        let timeoutSeconds: Int
        let scriptDigest: String
        let skillStorePath: String
        /// 实际工作目录（技能根目录，解析符号链接后）
        let workingDirectory: String
        /// 执行环境标识（空间 + 解释器；环境切换必须重新授权）
        let environmentIdentity: String
        /// 技能执行依赖摘要（包内全部脚本 + 依赖声明）
        let dependencyDigest: String
        let inputs: [PythonExecutor.WorkspaceInput]
        let policyVersion: Int
    }

    private func authorizationContext(_ json: String) -> AuthorizationContext? {
        let args = ToolArguments.parse(json)
        let name = ToolArguments.string(args, "name")
        let path = ToolArguments.string(args, "path")
        guard (try? validateArguments(argumentsJSON: json)) != nil,
              let scriptURL = try? store.scriptURL(name: name, relativePath: path),
              let skillRoot = try? store.folderURL(for: name),
              let data = try? ScriptFileIdentity.read(scriptURL),
              let dependencies = try? store.executionDependencyDigest(name: name),
              let inputs = try? executor.selectedInputs(args),
              let environment = executor.environmentIdentity else { return nil }
        guard let metadata = store.skill(named: name), let cliArgs = try? Self.scriptArguments(args, metadata: metadata) else { return nil }
        let timeout = Int((args["timeout_seconds"] as? Double)
            ?? (args["timeout_seconds"] as? Int).map(Double.init)
            ?? PythonExecutor.defaultTimeout)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return AuthorizationContext(
            skill: name,
            path: path,
            arguments: cliArgs,
            timeoutSeconds: timeout,
            scriptDigest: digest,
            skillStorePath: store.directoryURL.standardizedFileURL.resolvingSymlinksInPath().path,
            workingDirectory: skillRoot.standardizedFileURL.resolvingSymlinksInPath().path,
            environmentIdentity: environment,
            dependencyDigest: dependencies,
            inputs: inputs,
            policyVersion: Self.authorizationPolicyVersion
        )
    }

    /// A structured contract is opt-in. Existing scripts receive their original argument vector.
    static func scriptArguments(_ args: [String: Any], metadata: Skill) throws -> [String] {
        let argv: [String]
        if let raw = args["args"] {
            guard let values = raw as? [String] else { throw SkillContractError.invalidInput("args") }
            argv = values
        } else { argv = [] }
        guard let schema = metadata.inputSchema else {
            guard args["parameters"] == nil else { throw SkillContractError.invalidInput("parameters") }
            return argv
        }
        guard !argv.contains(where: { $0 == "--agroom-parameters" || $0.hasPrefix("--agroom-parameters=") }) else {
            throw SkillContractError.invalidInput("args.--agroom-parameters")
        }
        let parameters = args["parameters"] ?? [String: Any]()
        try SkillJSONContract.validate(parameters, schema: schema)
        let json = try SkillJSONContract.encode(parameters)
        guard json.utf8.count <= 32 * 1024 else { throw SkillContractError.invalidInput("parameters") }
        return ["--agroom-parameters", json] + argv
    }
}
