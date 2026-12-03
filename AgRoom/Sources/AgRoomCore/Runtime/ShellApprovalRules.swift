import Foundation
import CryptoKit
import Darwin
import AgRoomScriptIPC

// MARK: - Shell Approval

/// Shell 授权策略（决定本轮授权能否抑制确认）。
public enum ShellApprovalPolicy: Sendable {
    /// 前台 App：同一授权上下文（脚本 + 解析后工作目录 + 空间 + 会话工作区 + 策略版本）
    /// 在本轮内经用户授权后免确认（授权只属于当前一轮运行，不持久化）
    case persistentPerSpace
    /// 守护进程等无头上下文：不使用本轮授权，且对每次调用都走硬确认——
    /// 退出移交后没有用户在旁，不能凭 App 留下的授权自动执行 Shell
    case confirmEveryTime
    /// 后台续跑：仅允许已核验范围内的只读沙箱命令免确认；写入和宿主执行仍逐次确认。
    case scopedBackground
}

/// Shell 授权上下文：确定性编码后取 SHA-256 作为授权键。
///
/// 授权粒度必须覆盖脚本文本、实际工作目录、空间与会话工作区：
/// 只按脚本内容授权会让同一脚本换个目录（甚至换个空间）沿用旧授权而被静默放行。
/// 自由 Shell 无法可靠静态分析（`cd`、重定向、绝对路径、变量展开），
/// 因此工作目录只作为授权上下文的一部分，不构成文件系统沙箱。
public struct ShellApprovalContext: Codable, Hashable, Sendable {
    /// 完整脚本文本（不截断）
    public let script: String
    /// 解析符号链接并标准化后的实际工作目录（空串 = 进程继承目录）
    public let resolvedWorkingDirectory: String
    /// 空间标识（`personal` / `work`；两空间授权互不通用）
    public let space: String
    /// 会话工作区根（解析符号链接后的绝对路径；nil = 空间默认工作区）
    public let workspaceRoot: String?
    /// 授权策略版本：改动授权语义时递增，历史授权整体失效
    public let policyVersion: Int

    public init(
        script: String,
        resolvedWorkingDirectory: String,
        space: String,
        workspaceRoot: String?,
        policyVersion: Int
    ) {
        self.script = script
        self.resolvedWorkingDirectory = resolvedWorkingDirectory
        self.space = space
        self.workspaceRoot = workspaceRoot
        self.policyVersion = policyVersion
    }
}

// MARK: - Shell Approval Rule（跨轮持久结构化规则）

/// 持久规则的稳定输入：解析后的可执行文件身份 + 实际参数 + 脚本摘要 + 环境与范围。
/// 只有能被确定性解释的调用才会生成这个结构；包装结构、命令替换、未知语法一律不出规则。
public struct ShellRuleDraft: Codable, Hashable, Sendable {
    /// 解析符号链接后的可执行文件绝对路径（不是 lastPathComponent）
    public let executablePath: String
    /// 非系统可执行文件必须绑定实际内容，原路径替换后旧授权失效。
    public let executableDigest: String?
    /// 实际 argv（不含可执行文件本身）；逐项匹配，参数变化即失效
    public let arguments: [String]
    /// 解释器脚本：解析后的绝对路径与内容摘要；非解释器为 nil
    public let scriptPath: String?
    public let scriptDigest: String?
    /// 解析后的实际工作目录
    public let workingDirectory: String
    /// 空间与工作区：规则不得跨空间/跨工作区扩散
    public let space: String
    public let workspaceRoot: String?
    /// 执行环境约束（至少固定 PATH）
    public let pathEnvironment: String
    /// 策略版本：升版即失效
    public let policyVersion: Int
}

/// 持久化的 Shell 规则。旧版 JSON（只有 prefix/origin/createdAt）仍可解码用于展示，
/// 但 `requiresReauthorization` 为 true，不参与任何自动匹配。
public struct ShellApprovalRule: Codable, Hashable, Sendable, Identifiable {
    /// 稳定标识：旧规则为前缀编码；新规则为结构化摘要。
    public let id: String
    /// 展示用归一化命令段（旧规则也保留）
    public let prefix: [String]
    /// 规则来源脚本（截断；仅供用户在设置页辨认，不参与匹配）
    public let origin: String
    public let createdAt: Date

    // 结构化字段（旧规则缺失 → nil）
    public let executablePath: String?
    public let executableDigest: String?
    public let arguments: [String]?
    public let scriptPath: String?
    public let scriptDigest: String?
    public let workingDirectory: String?
    public let space: String?
    public let workspaceRoot: String?
    public let pathEnvironment: String?
    public let policyVersion: Int?
    public let expiresAt: Date?

    /// 当前规则策略版本；旧规则没有版本，必须重新授权。
    public static let currentPolicyVersion = 7

    public var label: String { prefix.joined(separator: " ") }

    /// 旧规则或缺字段规则只能查看，不能用于免确认。
    public var requiresReauthorization: Bool {
        guard executablePath != nil, arguments != nil, workingDirectory != nil,
              space != nil, pathEnvironment != nil, expiresAt != nil,
              policyVersion == Self.currentPolicyVersion else { return true }
        if let expiresAt, expiresAt <= Date() { return true }
        return false
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    /// 旧版前缀规则（仅用于读取历史文件与展示）。
    public init(prefix: [String], origin: String, createdAt: Date = Date()) {
        self.id = Self.id(for: prefix)
        self.prefix = prefix
        self.origin = String(origin.prefix(200))
        self.createdAt = createdAt
        self.executablePath = nil
        self.executableDigest = nil
        self.arguments = nil
        self.scriptPath = nil
        self.scriptDigest = nil
        self.workingDirectory = nil
        self.space = nil
        self.workspaceRoot = nil
        self.pathEnvironment = nil
        self.policyVersion = nil
        self.expiresAt = nil
    }

    public init(draft: ShellRuleDraft, origin: String, createdAt: Date = Date()) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(draft)) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        self.id = digest
        self.prefix = [draft.executablePath] + draft.arguments
        self.origin = String(origin.prefix(200))
        self.createdAt = createdAt
        self.executablePath = draft.executablePath
        self.executableDigest = draft.executableDigest
        self.arguments = draft.arguments
        self.scriptPath = draft.scriptPath
        self.scriptDigest = draft.scriptDigest
        self.workingDirectory = draft.workingDirectory
        self.space = draft.space
        self.workspaceRoot = draft.workspaceRoot
        self.pathEnvironment = draft.pathEnvironment
        self.policyVersion = draft.policyVersion
        self.expiresAt = createdAt.addingTimeInterval(90 * 24 * 60 * 60)
    }

    func matches(_ draft: ShellRuleDraft) -> Bool {
        guard !requiresReauthorization else { return false }
        return executablePath == draft.executablePath
            && executableDigest == draft.executableDigest
            && arguments == draft.arguments
            && scriptPath == draft.scriptPath
            && scriptDigest == draft.scriptDigest
            && workingDirectory == draft.workingDirectory
            && space == draft.space
            && workspaceRoot == draft.workspaceRoot
            && pathEnvironment == draft.pathEnvironment
            && policyVersion == draft.policyVersion
    }

    /// 旧规则前缀标识（兼容历史调用方）。
    public static func id(for prefix: [String]) -> String {
        prefix.map { $0.lowercased() }.joined(separator: "\u{1F}")
    }
}

/// Shell 授权规则库：按空间落盘为可读 JSON
/// （`<appSupport>/AgRoom/<space>/shell-approval-rules.json`），空间物理隔离。
///
/// 磁盘读写全部在独立串行队列上执行，并用 `flock` 做跨实例的读-改-写保护；
/// 不再在 NSLock 锁内读文件或写回调。多个进程同时更新会串行合并，后写者基于最新内容。
public final class ShellApprovalRuleStore: @unchecked Sendable {
    /// 读取结果：区分「没有规则」与「读取/解码失败」，避免管理页把损坏当成空列表。
    public enum LoadResult: Sendable, Equatable {
        case loaded([ShellApprovalRule])
        case missing
        case corrupt(String)
        case unavailable(String)
    }

    /// 规则库写失败：调用方据此提示，不把失败伪装成已撤销。
    public enum StoreError: LocalizedError, Sendable {
        case corrupt(String)
        case unavailable(String)
        case writeFailed

        public var errorDescription: String? {
            switch self {
            case .corrupt(let detail):
                return "The approval rule file is unreadable; no changes were written. \(detail)"
            case .unavailable(let detail):
                return "The approval rule file is temporarily unavailable. \(detail)"
            case .writeFailed:
                return "The approval rule file could not be updated."
            }
        }
    }

    public let fileURL: URL
    private let ioQueue = DispatchQueue(label: "agroom.shellApprovalRuleStore.io")

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// 标准位置：`<appSupport>/AgRoom/<space>/shell-approval-rules.json`
    public static func standard(space: AppSpace) -> ShellApprovalRuleStore {
        ShellApprovalRuleStore(fileURL: standardFileURL(space: space))
    }

    /// 标准文件路径（取不到 Application Support 时退化为用户主目录下的同构路径）
    public static func standardFileURL(space: AppSpace) -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("AgRoom", isDirectory: true)
            .appendingPathComponent(space.rawValue, isDirectory: true)
            .appendingPathComponent("shell-approval-rules.json")
    }

    /// 当前全部规则（按加入时间升序；旧规则保留展示）。
    /// 读取失败保守返回空列表；需要区分失败原因的管理页使用 `loadResult()`。
    public func all() -> [ShellApprovalRule] {
        ioQueue.sync {
            withFileLock(fallback: []) {
                loadFromDisk().sorted { $0.createdAt < $1.createdAt }
            }
        }
    }

    /// 带失败语义的读取：管理页据此展示「无规则 / 解码失败 / 文件不可用」。
    public func loadResult() -> LoadResult {
        ioQueue.sync {
            withFileLockResult {
                switch readResultLocked() {
                case .loaded(let rules):
                    return .loaded(rules.sorted { $0.createdAt < $1.createdAt })
                case .missing:
                    return .missing
                case .corrupt(let detail):
                    return .corrupt(detail)
                case .unavailable(let detail):
                    return .unavailable(detail)
                }
            } ?? .unavailable("The rule file lock could not be acquired.")
        }
    }

    /// 删除一条规则；遇到损坏/不可用文件时抛错且不写入。
    public func removeChecked(id: String) throws {
        try mutateChecked { rules in
            rules.removeAll { $0.id == id }
        }
    }

    /// 清空全部规则；遇到损坏/不可用文件时抛错且不写入。
    public func removeAllChecked() throws {
        try mutateChecked { rules in
            rules.removeAll()
        }
    }

    /// 全部规则是否都已被当前版本的结构化规则覆盖（**全部命中**才免确认）。
    public func covers(_ drafts: [ShellRuleDraft]) -> Bool {
        guard !drafts.isEmpty else { return false }
        let rules = all().filter { !$0.requiresReauthorization }
        return drafts.allSatisfy { draft in rules.contains { $0.matches(draft) } }
    }

    /// 写入规则（同一结构化摘要重复添加视为覆盖）。返回是否落盘成功。
    @discardableResult
    public func add(_ drafts: [ShellRuleDraft], origin: String) -> Bool {
        guard !drafts.isEmpty else { return false }
        return ioQueue.sync {
            withFileLock(fallback: false) {
                guard var rules = try? readableRulesForMutation() else { return false }
                for draft in drafts {
                    let rule = ShellApprovalRule(draft: draft, origin: origin)
                    if let index = rules.firstIndex(where: { $0.id == rule.id }) {
                        rules[index] = rule
                    } else {
                        rules.append(rule)
                    }
                }
                return writeToDisk(rules)
            }
        }
    }

    /// 删除一条规则；返回是否落盘成功
    @discardableResult
    public func remove(id: String) -> Bool {
        ioQueue.sync {
            withFileLock(fallback: false) {
                guard var rules = try? readableRulesForMutation() else { return false }
                rules.removeAll { $0.id == id }
                return writeToDisk(rules)
            }
        }
    }

    /// 清空全部规则；返回是否落盘成功。损坏文件不覆盖，保留原始内容供恢复。
    @discardableResult
    public func removeAll() -> Bool {
        ioQueue.sync {
            withFileLock(fallback: false) {
                guard (try? readableRulesForMutation()) != nil else { return false }
                return writeToDisk([])
            }
        }
    }

    // MARK: 内部（调用方已持有 ioQueue / flock）

    private enum MutationOutcome {
        case success
        case failure(StoreError)
    }

    /// 读-改-写统一的失败语义：损坏/不可用不写入，返回明确错误。
    private func mutateChecked(_ transform: (inout [ShellApprovalRule]) -> Void) throws {
        let outcome: MutationOutcome = ioQueue.sync {
            withFileLockResult {
                do {
                    var rules = try readableRulesForMutation()
                    transform(&rules)
                    return writeToDisk(rules) ? .success : .failure(.writeFailed)
                } catch let error as StoreError {
                    return .failure(error)
                } catch {
                    return .failure(.writeFailed)
                }
            } ?? .failure(.unavailable("The rule file lock could not be acquired."))
        }
        if case .failure(let error) = outcome { throw error }
    }

    private func loadFromDisk() -> [ShellApprovalRule] {
        switch readResultLocked() {
        case .loaded(let rules): return rules
        case .missing, .corrupt, .unavailable: return []
        }
    }

    private func readResultLocked() -> LoadResult {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return .missing }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            do {
                return .loaded(try decoder.decode([ShellApprovalRule].self, from: data))
            } catch {
                return .corrupt(error.localizedDescription)
            }
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// 变动前的读取：缺失视为空规则；损坏/不可用直接拒绝写入，避免覆盖原始内容。
    private func readableRulesForMutation() throws -> [ShellApprovalRule] {
        switch readResultLocked() {
        case .loaded(let rules):
            return rules
        case .missing:
            return []
        case .corrupt(let detail):
            throw StoreError.corrupt(detail)
        case .unavailable(let detail):
            throw StoreError.unavailable(detail)
        }
    }

    private func writeToDisk(_ rules: [ShellApprovalRule]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(rules.sorted { $0.createdAt < $1.createdAt })
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            HubLogger.shared.warning("Shell approval rule write failed: \(HubLogger.safeErrorSummary(error))")
            return false
        }
    }

    /// 跨进程读-改-写锁：同一个规则文件同时被 App、守护进程或设置页更新时，
    /// 后写者必须基于已提交内容合并，不能整份覆盖。
    private func withFileLock<T>(fallback: T, _ body: () -> T) -> T {
        withFileLockResult(body) ?? fallback
    }

    /// 与 `withFileLock` 相同，但锁获取失败返回 nil，供管理页区分「不可用」。
    private func withFileLockResult<T>(_ body: () -> T) -> T? {
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // 锁独立 inode；JSON 的原子替换不能改变其他实例竞争的锁对象。
        let descriptor = open(fileURL.path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        guard flock(descriptor, LOCK_EX) == 0 else { return nil }
        return body()
    }
}
