import Foundation
import GRDB

/// The composer and its queued submissions share this value, never a live selection or API key.
public struct ChatModelChoice: Identifiable, Equatable, Sendable {
    public let provider: LLMProviderConfig
    public var parameters: ModelParameterService.Snapshot
    public var id: UUID { provider.id }
}

// MARK: - Provider Config Service

/// LLM 提供者配置服务（全局库）：配置入全局 sqlite，API Key 仅存 Keychain
public final class ProviderConfigService: @unchecked Sendable {
    public enum MoveDirection: Sendable { case up, down }
    public enum OrderingError: Error, Sendable { case providerNotFound }
    /// 只广播配置已提交，不携带提供商资料或凭据，也不代表远端连接测试成功。
    public static let configurationDidChange = Notification.Name("agroom.provider.configurationDidChange")
    private let databaseQueue: any DatabaseWriter
    public let modelParameters: ModelParameterService

    public init(databaseQueue: any DatabaseWriter) {
        self.databaseQueue = databaseQueue
        self.modelParameters = ModelParameterService(databaseQueue: databaseQueue)
    }

    /// 建表（由 `DatabaseBootstrap` 的迁移器集中调用）
    static func createSchema(_ database: Database) throws {
        try database.create(table: "llm_providers", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("name", .text).notNull()
            t.column("alias", .text).notNull().defaults(to: "")
            t.column("endpoint", .text).notNull()
            t.column("model", .text).notNull().defaults(to: "")
            t.column("promptCachingEnabled", .boolean).notNull().defaults(to: true)
            t.column("isEnabled", .boolean).notNull().defaults(to: true)
            t.column("createdAt", .datetime).notNull()
            t.column("sortOrder", .integer).notNull().defaults(to: 0)
        }
    }

    static func addAliasColumn(_ database: Database) throws {
        guard try !database.columns(in: "llm_providers").contains(where: { $0.name == "alias" }) else { return }
        try database.alter(table: "llm_providers") { table in
            table.add(column: "alias", .text).notNull().defaults(to: "")
        }
    }

    static func addPromptCachingColumn(_ database: Database) throws {
        guard try !database.columns(in: "llm_providers").contains(where: { $0.name == "promptCachingEnabled" }) else { return }
        try database.alter(table: "llm_providers") {
            $0.add(column: "promptCachingEnabled", .boolean).notNull().defaults(to: true)
        }
    }

    static func addSortOrderColumn(_ database: Database) throws {
        guard try !database.columns(in: "llm_providers").contains(where: { $0.name == "sortOrder" }) else { return }
        try database.alter(table: "llm_providers") { table in
            table.add(column: "sortOrder", .integer).notNull().defaults(to: 0)
        }
        // Retain the previous creation-time order, including insertion order for ties.
        let ids = try String.fetchAll(database, sql: "SELECT id FROM llm_providers ORDER BY createdAt ASC, rowid ASC")
        for (index, id) in ids.enumerated() {
            try database.execute(sql: "UPDATE llm_providers SET sortOrder=? WHERE id=?", arguments: [index, id])
        }
    }

    // MARK: - CRUD

    /// 保存提供者配置；apiKey 非空时先落 Keychain，失败则整体报错。
    /// 端点入库前规范化（补齐被截断的 API 路径），避免「检测可用但对话 404」
    public func save(_ config: LLMProviderConfig, apiKey: String?) async throws {
        if let apiKey, !apiKey.isEmpty {
            try KeychainService.saveAPIKey(apiKey, for: config.id)
        }
        var normalized = config
        normalized.endpoint = CloudProvider.normalizedEndpoint(config.endpoint)
        let row = ProviderRow(from: normalized)
        try await databaseQueue.write { db in
            var record = row
            if let existingOrder = try Int.fetchOne(db, sql: "SELECT sortOrder FROM llm_providers WHERE id=?", arguments: [record.id]) {
                record.sortOrder = existingOrder
            } else {
                record.sortOrder = (try Int.fetchOne(db, sql: "SELECT MAX(sortOrder) FROM llm_providers") ?? -1) + 1
            }
            try record.save(db)
        }
        NotificationCenter.default.post(name: Self.configurationDidChange, object: nil)
    }

    public func getAll() async throws -> [LLMProviderConfig] {
        try await databaseQueue.read { db in
            try Self.orderedRows(in: db).compactMap { $0.toConfig() }
        }
    }

    /// Apply an adjacent move to the latest database order, updating only positions.
    /// A stale settings row cannot overwrite model details or concurrent additions.
    public func move(id: UUID, direction: MoveDirection) async throws -> [LLMProviderConfig] {
        let (changed, configurations) = try await databaseQueue.write { db in
            var rows = try Self.orderedRows(in: db).filter { UUID(uuidString: $0.id) != nil }
            guard let index = rows.firstIndex(where: { UUID(uuidString: $0.id) == id }) else { throw OrderingError.providerNotFound }
            let destination = index + (direction == .up ? -1 : 1)
            guard rows.indices.contains(destination) else { return (false, rows.compactMap { $0.toConfig() }) }
            rows.swapAt(index, destination)
            for (position, row) in rows.enumerated() {
                try db.execute(sql: "UPDATE llm_providers SET sortOrder=? WHERE id=?", arguments: [position, row.id])
            }
            return (true, rows.compactMap { $0.toConfig() })
        }
        if changed { NotificationCenter.default.post(name: Self.configurationDidChange, object: nil) }
        return configurations
    }

    private static func orderedRows(in db: Database) throws -> [ProviderRow] {
        try ProviderRow.order(Column("sortOrder").asc, Column("createdAt").asc, Column("id").asc).fetchAll(db)
    }

    /// A single local read snapshot: never load credentials or refresh remote capabilities for the menu.
    public func chatModelChoices() async throws -> [ChatModelChoice] {
        try await databaseQueue.read { db in
            try Self.orderedRows(in: db).compactMap { row in
                guard let provider = row.toConfig(), provider.isEnabled else { return nil }
                return ChatModelChoice(provider: provider, parameters: try ModelParameterService.snapshot(for: provider, in: db))
            }
        }
    }

    /// Only unbound consumers may fall back to the first enabled configuration.
    public static var defaultProviderID: UUID? {
        UserDefaults.standard.string(forKey: "agroom.chat.providerId").flatMap(UUID.init(uuidString:))
    }

    /// Optional lightweight provider for auxiliary background tasks (auto-title, memory extraction,
    /// memory classification, settings assist). When nil or disabled, falls back to the active provider.
    public static let auxiliaryProviderIDKey = "agroom.provider.auxiliaryId"

    public static var auxiliaryProviderID: UUID? {
        UserDefaults.standard.string(forKey: auxiliaryProviderIDKey).flatMap(UUID.init(uuidString:))
    }

    public static func setAuxiliaryProviderID(_ id: UUID?) {
        if let id {
            UserDefaults.standard.set(id.uuidString, forKey: auxiliaryProviderIDKey)
        } else {
            UserDefaults.standard.removeObject(forKey: auxiliaryProviderIDKey)
        }
        NotificationCenter.default.post(name: configurationDidChange, object: nil)
    }

    /// Global default for services without a conversation binding.
    public func activeProvider(usageRecorder: ProviderUsageRecorder? = nil, mode: ChatMode = .chat, space: AppSpace? = nil) async throws -> CloudProvider? {
        guard let config = try await activeConfiguration() else { return nil }
        let key = KeychainService.loadAPIKey(for: config.id) ?? ""
        return CloudProvider(config: config, apiKey: key, usageRecorder: usageRecorder, parameterService: modelParameters, parameterMode: mode, space: space)
    }

    public func activeConfiguration() async throws -> LLMProviderConfig? {
        let all = try await getAll()
        let enabled = all.filter { $0.isEnabled }
        guard !enabled.isEmpty else { return nil }
        let preferredID = Self.defaultProviderID
        let config = enabled.first(where: { $0.id == preferredID }) ?? enabled[0]
        return config
    }

    /// Returns the explicitly configured enabled auxiliary provider if available; otherwise nil.
    public func explicitAuxiliaryConfiguration() async throws -> LLMProviderConfig? {
        guard let preferredID = Self.auxiliaryProviderID else { return nil }
        let all = try await getAll()
        return all.first(where: { $0.id == preferredID && $0.isEnabled })
    }

    /// Resolves the auxiliary provider configuration, falling back to `activeConfiguration()`.
    public func auxiliaryConfiguration() async throws -> LLMProviderConfig? {
        if let explicit = try await explicitAuxiliaryConfiguration() {
            return explicit
        }
        return try await activeConfiguration()
    }

    public func auxiliaryProvider(usageRecorder: ProviderUsageRecorder? = nil, mode: ChatMode = .chat, space: AppSpace? = nil) async throws -> CloudProvider? {
        guard let config = try await auxiliaryConfiguration() else { return nil }
        let key = KeychainService.loadAPIKey(for: config.id) ?? ""
        return CloudProvider(config: config, apiKey: key, usageRecorder: usageRecorder, parameterService: modelParameters, parameterMode: mode, space: space)
    }

    /// A frozen run remains bound to its selected provider/model, even if the composer changes.
    public func provider(matching parameters: ResolvedModelParameters, usageRecorder: ProviderUsageRecorder?, mode: ChatMode, space: AppSpace? = nil) async throws -> CloudProvider? {
        try await matchingProvider(id: parameters.providerID, model: parameters.config.modelName, endpoint: parameters.endpoint,
                                   usageRecorder: usageRecorder, mode: mode, space: space)
    }

    func provider(matching submitted: LLMProviderConfig, usageRecorder: ProviderUsageRecorder?, mode: ChatMode, space: AppSpace) async throws -> CloudProvider? {
        try await matchingProvider(id: submitted.id, model: submitted.model, endpoint: ModelParameterService.endpointIdentity(submitted),
                                   usageRecorder: usageRecorder, mode: mode, space: space)
    }

    private func matchingProvider(id: UUID?, model: String, endpoint: String?, usageRecorder: ProviderUsageRecorder?, mode: ChatMode, space: AppSpace?) async throws -> CloudProvider? {
        guard let config = try await getAll().first(where: {
            $0.id == id && $0.isEnabled && $0.model == model && ModelParameterService.endpointIdentity($0) == endpoint
        }) else { return nil }
        return CloudProvider(config: config, apiKey: KeychainService.loadAPIKey(for: config.id) ?? "",
            usageRecorder: usageRecorder, parameterService: modelParameters, parameterMode: mode, space: space)
    }

    /// Reuses the central configuration and Keychain without creating a second credential store.
    public func provider(id: UUID, usageRecorder: ProviderUsageRecorder?, space: AppSpace? = nil) async throws -> CloudProvider {
        guard let config = try await getAll().first(where: { $0.id == id && $0.isEnabled }) else { throw AgentModelError.providerUnavailable }
        try EndpointSafety.validate(config.endpoint)
        return CloudProvider(config: config, apiKey: KeychainService.loadAPIKey(for: id) ?? "", usageRecorder: usageRecorder, parameterService: modelParameters, space: space)
    }

    /// Resolves the provider for a scheduled run using strict precedence and fail-closed semantics:
    /// 1. Explicit task provider (+ optional task model name)
    /// 2. Selected agent's bound provider (+ optional agent model name)
    /// 3. Global active provider (+ optional agent model name when agent inherits global provider)
    public func scheduledProvider(
        taskProviderID: UUID?,
        taskModelName: String?,
        agent: Agent?,
        usageRecorder: ProviderUsageRecorder?,
        mode: ChatMode = .chat,
        space: AppSpace? = nil
    ) async throws -> CloudProvider? {
        if let pinnedID = taskProviderID {
            return try await resolvedScheduledProvider(
                id: pinnedID,
                modelOverride: taskModelName,
                usageRecorder: usageRecorder,
                mode: mode,
                space: space
            )
        }
        if let agent {
            if let agentProviderID = agent.providerID {
                return try await resolvedScheduledProvider(
                    id: agentProviderID,
                    modelOverride: agent.modelName,
                    usageRecorder: usageRecorder,
                    mode: mode,
                    space: space
                )
            }
            let agentModel = agent.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !agentModel.isEmpty {
                guard var active = try await activeConfiguration() else { return nil }
                active.model = agentModel
                guard !active.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ScheduledExecutionError.providerUnavailable
                }
                do { try EndpointSafety.validate(active.endpoint) }
                catch { throw ScheduledExecutionError.providerUnavailable }
                return CloudProvider(
                    config: active,
                    apiKey: KeychainService.loadAPIKey(for: active.id) ?? "",
                    usageRecorder: usageRecorder,
                    parameterService: modelParameters,
                    parameterMode: mode,
                    space: space
                )
            }
        }
        return try await activeProvider(usageRecorder: usageRecorder, mode: mode, space: space)
    }

    private func resolvedScheduledProvider(
        id: UUID,
        modelOverride: String?,
        usageRecorder: ProviderUsageRecorder?,
        mode: ChatMode,
        space: AppSpace?
    ) async throws -> CloudProvider {
        guard var config = try await getAll().first(where: { $0.id == id && $0.isEnabled }) else {
            throw ScheduledExecutionError.providerUnavailable
        }
        let override = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !override.isEmpty {
            config.model = override
        }
        guard !config.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScheduledExecutionError.providerUnavailable
        }
        do { try EndpointSafety.validate(config.endpoint) }
        catch { throw ScheduledExecutionError.providerUnavailable }
        return CloudProvider(
            config: config,
            apiKey: KeychainService.loadAPIKey(for: id) ?? "",
            usageRecorder: usageRecorder,
            parameterService: modelParameters,
            parameterMode: mode,
            space: space
        )
    }

    /// Automatic graph work stays pinned to the provider/model explicitly enabled by the user.
    public func graphProvider(id: UUID, model: String, usageRecorder: ProviderUsageRecorder?, space: AppSpace? = nil) async throws -> CloudProvider {
        guard let config = try await getAll().first(where: { $0.id == id && $0.isEnabled && $0.model == model }) else {
            throw KnowledgeGraphError.configurationChanged
        }
        return CloudProvider(config: config, apiKey: KeychainService.loadAPIKey(for: id) ?? "", usageRecorder: usageRecorder, parameterService: modelParameters, space: space)
    }

    public func delete(id: UUID) async throws {
        try await databaseQueue.write { db in
            _ = try ProviderRow.filter(Column("id") == id.uuidString).deleteAll(db)
        }
        do {
            try KeychainService.deleteAPIKey(for: id)
        } catch {
            HubLogger.shared.warning("Failed to remove API key from Keychain: \(HubLogger.safeErrorSummary(error))")
        }
        NotificationCenter.default.post(name: Self.configurationDidChange, object: nil)
    }

    // MARK: - Connection Test

    /// 真实连接测试：发一次最小请求验证端点/密钥/模型可用
    public func testConnection(config: LLMProviderConfig, apiKey: String, usageRecorder: ProviderUsageRecorder? = nil) async -> Result<String, Error> {
        do {
            try EndpointSafety.validate(config.endpoint)
            let provider = CloudProvider(config: config, apiKey: apiKey, usageRecorder: usageRecorder)
            if provider.isImageGenerationModel() {
                guard try await provider.listModels().contains(config.model) else {
                    throw ImageGenerationError.modelUnavailable
                }
                return .success("image-model-metadata")
            }
            let probeConfig = LLMConfig(modelName: config.model, maxTokens: 8, temperature: 0)
            let output = try await provider.generate(prompt: "ping", config: probeConfig)
            return .success(String(output.prefix(100)))
        } catch {
            return .failure(error)
        }
    }
}

// MARK: - GRDB Row

private struct ProviderRow: Codable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "llm_providers"

    var id: String
    var name: String
    var alias: String
    var endpoint: String
    var model: String
    var isEnabled: Bool
    var promptCachingEnabled: Bool
    var createdAt: Date
    var sortOrder: Int

    init(from config: LLMProviderConfig) {
        self.id = config.id.uuidString
        self.name = config.name
        self.alias = config.alias
        self.endpoint = config.endpoint
        self.model = config.model
        self.promptCachingEnabled = config.promptCachingEnabled
        self.isEnabled = config.isEnabled
        self.createdAt = config.createdAt
        self.sortOrder = 0
    }

    func toConfig() -> LLMProviderConfig? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        var config = LLMProviderConfig(
            id: uuid,
            name: name,
            endpoint: endpoint,
            model: model,
            isEnabled: isEnabled,
            alias: alias, promptCachingEnabled: promptCachingEnabled
        )
        config.createdAt = createdAt
        return config
    }
}
