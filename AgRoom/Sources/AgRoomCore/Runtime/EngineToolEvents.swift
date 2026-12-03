import Foundation
import CryptoKit

extension DispatcherEngine {

    static func fingerprint(of call: ToolCallRaw) -> String {
        let normalized = call.argumentsJSON
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined()
        return call.name + ":" + normalized
    }

    /// 追加轨迹条目并实时回调 UI
    func publishTrace(_ entry: DispatcherTraceEntry) {
        trace.append(entry)
        if let onTrace {
            Task { @MainActor in onTrace(entry) }
        }
    }

    /// 工具批检查点：把当前轮内状态快照交给接管方持久化（未注入回调时不做任何事）
    @discardableResult
    func publishCheckpoint() -> Bool {
        guard let onCheckpoint else { return true }
        let saved = onCheckpoint(takeSnapshot())
        if !saved { stateLock.withLock { _journalUnavailable = true } }
        return saved
    }

    /// 流式文本增量转发到主线程回调（onDelta 来自后台流解析任务）
    func publishDelta(_ delta: String) {
        guard let onDelta, !delta.isEmpty else { return }
        Task { @MainActor in onDelta(delta) }
    }

    func publishGenerationMetrics(_ event: StreamGenerationEvent) {
        let (callback, snapshot) = stateLock.withLock {
            _generationMetrics.accept(event)
            return (_onGenerationMetrics, _generationMetrics.snapshot)
        }
        guard let callback else { return }
        Task { @MainActor in callback(snapshot) }
    }

    /// 推理增量转发到主线程回调（思考型模型 reasoning_content / thinking_delta）
    func publishReasoningDelta(_ delta: String) {
        guard let onReasoningDelta, !delta.isEmpty else { return }
        Task { @MainActor in onReasoningDelta(delta) }
    }

    func recordReasoningUsage(_ tokens: Int?) {
        let (callback, usage) = stateLock.withLock {
            _reasoningTokenUsage.record(tokens)
            return (_onReasoningUsage, _reasoningTokenUsage)
        }
        guard let callback else { return }
        Task { @MainActor in callback(usage) }
    }

    /// 思维链文本转发到主线程回调（该轮以工具调用结束时触发）
    func publishThought(_ text: String) {
        guard let onThought else { return }
        Task { @MainActor in onThought(text) }
    }

    /// 追加一条引擎产生的思维链（技能激活说明等）：入列持久化 + 实时转发 UI
    func appendThought(_ text: String) {
        thoughts = thoughts + [text]
        publishThought(text)
    }

    /// 技能激活一行说明（可解释性）：激活了什么、约束如何变化，降低工具面/写范围收敛的黑盒感
    static func skillActivationNote(
        skillName: String,
        restrictedTools: Set<String>?,
        declaration: SkillToolDeclaration = .undeclared,
        workspace: String?,
        workspaceError: String? = nil,
        defaultWriteRoots: [URL]?
    ) -> String {
        var parts: [String] = ["[Skill] \(skillName) loaded"]
        if let error = declaration.errorDescription {
            parts.append("invalid allowed-tools declaration (\(error)); only skill navigation remains available")
        } else if let restricted = restrictedTools {
            if restricted.isEmpty {
                parts.append("allowed-tools is an explicit empty set; only skill navigation remains available")
            } else {
                let names = restricted.sorted().joined(separator: ", ")
                parts.append("tools restricted to: \(names)")
            }
        } else {
            parts.append("no tool restriction declared (full tool face; inherits the parent)")
        }
        if let error = workspaceError, !error.isEmpty {
            parts.append("write scope invalid: \(error); all file writes are blocked for this skill")
        } else if let workspace = workspace?.trimmingCharacters(in: .whitespacesAndNewlines), !workspace.isEmpty {
            parts.append("write scope: \(workspace) (intersected with the session scope)")
        } else if let roots = defaultWriteRoots, !roots.isEmpty {
            parts.append("write scope: default (\(roots.map(\.lastPathComponent).joined(separator: " / ")))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Helpers

    /// 用户/工具内容统一包裹分隔符（注入缓解）
    public static func wrap(_ content: String) -> String {
        contentStart + "\n" + content + "\n" + contentEnd
    }

    /// 确认卡片用的完整参数文本：长字段（代码/SQL 等）原样展开、不做截断，
    /// 保证用户批准的内容与将要执行的内容完全一致
    public static func confirmationText(for argumentsJSON: String) -> String {
        let args = ToolArguments.parse(argumentsJSON)
        guard !args.isEmpty else { return argumentsJSON }
        var parts: [String] = []
        for key in args.keys.sorted() {
            guard let value = args[key] else { continue }
            if let text = value as? String {
                if text.contains("\n") || text.count > 100 {
                    parts.append("\(key):\n\(text)")
                } else {
                    parts.append("\(key): \(text)")
                }
            } else if let array = value as? [Any] {
                let joined = array.map { String(describing: $0) }.joined(separator: ", ")
                parts.append("\(key): \(joined)")
            } else {
                parts.append("\(key): \(String(describing: value))")
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// 喂给模型的工具结果（超长截断，附说明）
    static func modelClippedResult(_ result: String, limit: Int = modelResultLimit) -> String {
        let bounded = max(1, min(32_000, limit))
        return result.count > bounded
            ? String(result.prefix(bounded))
                + "\n... [output truncated at \(bounded) characters; full output is kept in the execution trace]"
            : result
    }

    /// 工具内部挂起时写回的占位文本（恢复后被真实结果替换）
    static let suspensionPlaceholder =
        "[This tool call is paused waiting for the user's confirmation. Its final result will replace this message once the user decides.]"
    static let suspensionPreview = "waiting for user confirmation…"

    static func preview(_ text: String) -> String {
        let oneLine = text.replacingOccurrences(of: "\n", with: " ")
        return String(oneLine.prefix(200))
    }

    /// 全量记录（16KB 上限）：详情 Sheet 展示与复制用，保留原始换行与结构
    static func fullText(_ text: String) -> String {
        String(text.prefix(16_384))
    }
}
