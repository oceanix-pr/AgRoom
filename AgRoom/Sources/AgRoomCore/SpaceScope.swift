import Foundation
import GRDB

/// An immutable space identity. Services always use the current mount for this space.
@MainActor
public struct SpaceScope {
    private let hub: Hub
    public let space: AppSpace
    public var isCurrent: Bool { hub.spaceStore.current == space }

    init(hub: Hub, space: AppSpace) {
        self.hub = hub
        self.space = space
    }

    public var selectionGeneration: UInt64 { hub.spaceStore.selectionGeneration }
    public var selectedSpace: AppSpace { hub.spaceStore.current }
    public var namespace: ObjectIdentifier { ObjectIdentifier(hub) }
    public var database: (any DatabaseWriter)? { hub.spaceStore.queue(for: space) }
    var globalDatabase: (any DatabaseWriter)? { hub.spaceStore.globalQueue }
    public var databasePath: String? { hub.spaceStore.databasePath(for: space) }
    public var noteCaptureRoot: URL? { hub.noteCaptureRoot(for: space) }
    public func makeConfiguredProvider(configurationID: UUID?, source: String) async throws -> CloudProvider? {
        try await hub.makeConfiguredProvider(for: space, configurationID: configurationID, source: source)
    }
    public var providerService: ProviderConfigService? { hub.providerService }

    public func makeUsageRecorder(source: String, sessionID: UUID? = nil) -> ProviderUsageRecorder? {
        hub.makeUsageRecorder(for: space, source: source, sessionID: sessionID)
    }

    public func makeActiveProvider(source: String, sessionID: UUID? = nil, dataPolicy: TaskDataPolicy = .configuredServices) async throws -> CloudProvider? {
        try await hub.makeActiveProvider(for: space, source: source, sessionID: sessionID, dataPolicy: dataPolicy)
    }

    public func makeAuxiliaryProvider(source: String, sessionID: UUID? = nil, dataPolicy: TaskDataPolicy = .configuredServices) async throws -> CloudProvider? {
        try await hub.makeAuxiliaryProvider(for: space, source: source, sessionID: sessionID, dataPolicy: dataPolicy)
    }

    public func makeProductPreferencesService() -> ProductPreferencesService? {
        hub.makeProductPreferencesService(for: space)
    }

    public func makeNoteStore() -> NoteStore? {
        hub.makeNoteStore(for: space)
    }

    public func makeMySQLConnectorService() -> MySQLConnectorService? {
        hub.makeMySQLConnectorService(for: space)
    }

    public func makeMCPServerConfigService() -> MCPServerConfigService? {
        hub.makeMCPServerConfigService(for: space)
    }

    public func makeTaskFileRecoveryStore() -> TaskFileRecoveryStore? {
        hub.makeTaskFileRecoveryStore(for: space)
    }

    public func makeUsageService() -> UsageService? {
        hub.makeUsageService(for: space)
    }

    public func makeSessionService() -> SessionService? {
        hub.makeSessionService(for: space)
    }

    public func makeTaskRunStore() -> ProductTaskRunStore? {
        hub.makeTaskRunStore(for: space)
    }

    public func makeGoalStore() -> GoalStore? {
        hub.makeGoalStore(for: space)
    }

    public func makeTaskCenterStore() -> ProductTaskCenterStore? {
        hub.makeTaskCenterStore(for: space)
    }

    public func makeSpaceSearchService() -> SpaceSearchService? {
        hub.makeSpaceSearchService(for: space)
    }

    public func makeJobRunStore() -> ProductJobRunStore? {
        hub.makeJobRunStore(for: space)
    }

    public func makeWorkspaceProjectStore() -> WorkspaceProjectStore? {
        hub.makeWorkspaceProjectStore(for: space)
    }

    public func makeArtifactStore() -> TaskArtifactStore? {
        hub.makeArtifactStore(for: space)
    }

    public func makeBackupService() -> BackupService? {
        hub.makeBackupService(for: space)
    }

    public func makeTeamDiscussionStore() -> TeamDiscussionStore? {
        hub.makeTeamDiscussionStore(for: space)
    }

    public func makeTeamTaskStore() -> TeamTaskStore? {
        hub.makeTeamTaskStore(for: space)
    }

    public func makeTeamWriteStore() -> TeamWriteStore? {
        hub.makeTeamWriteStore(for: space)
    }

    public func makeScheduledTaskStore() -> ScheduledTaskStore? {
        hub.makeScheduledTaskStore(for: space)
    }

    public func makeScheduledRunStore() -> ScheduledRunStore? {
        hub.makeScheduledRunStore(for: space)
    }

    public func makeAgentService() -> AgentService? {
        hub.makeAgentService(for: space)
    }

    public func makeSkillStore() -> SkillStore? {
        hub.makeSkillStore(for: space)
    }

    public func makeSkillService() -> SkillService? {
        hub.makeSkillService(for: space)
    }

    public func makeMemoryService() -> MemoryService? {
        hub.makeMemoryService(for: space)
    }

    public func makeKnowledgeService() -> KnowledgeService? {
        hub.makeKnowledgeService(for: space)
    }

    public func makeNativeAppStore() -> NativeAppStore? {
        hub.makeNativeAppStore(for: space)
    }

    public func makeNativeAppResources() -> NativeAppResources? {
        hub.makeNativeAppResources(for: space)
    }

    public func makeNativeAppDraftStore() -> NativeAppDraftStore? {
        hub.makeNativeAppDraftStore(for: space)
    }

    public func makeMailAccountService() -> MailAccountService? {
        hub.makeMailAccountService(for: space)
    }

    public func makeMailService() -> MailService? {
        hub.makeMailService(for: space)
    }

    public func makeMailSyncService() -> MailSyncService? {
        hub.makeMailSyncService(for: space)
    }
}
