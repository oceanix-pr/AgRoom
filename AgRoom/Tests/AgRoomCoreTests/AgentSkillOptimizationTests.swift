import Foundation
import GRDB
import Testing
@testable import AgRoomCore

@Suite("Agent and skill reliability")
struct AgentSkillOptimizationTests {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func provider() -> CloudProvider {
        CloudProvider(config: .init(name: "Fixture", endpoint: "http://localhost/unused", model: "fixture"), apiKey: "")
    }

    @Test("Distinct agents with Chinese, duplicate, normalized and long names retain stable callable identities")
    func agentIdentity() throws {
        let names = ["翻译助手", "写作助手", "翻译助手", "Writer-A", "Writer A", String(repeating: "a", count: 80)]
        let agents = names.map { Agent(name: $0) }
        #expect(Set(agents.map(\.toolName)).count == agents.count)
        for agent in agents {
            var renamed = agent
            renamed.name = "另一个名称"
            #expect(renamed.toolName == agent.toolName)
            #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(agent)).toolName == agent.toolName)
            #expect(agent.toolName.count <= 64)
            #expect(agent.toolName.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil)
        }
        let tools = DispatcherToolFactory.buildTools(provider: provider(), agents: agents, memoryService: nil)
        let namesInTools = tools.map { $0.definition.name }
        #expect(agents.allSatisfy { agent in namesInTools.filter { $0 == agent.toolName }.count == 1 })
    }

    @Test("Nickname participates in bounded agent selection and the model sees the display name")
    func nicknameRouting() {
        let specialist = Agent(name: "specialist", nickname: "财务核对专家", description: "checks records")
        let distractors = (0..<8).map { Agent(name: "unrelated-\($0)") }
        let selected = PromptContextSelection.agents(distractors + [specialist], query: "请交给财务核对专家")
        #expect(selected.first?.id == specialist.id)
        let registry = DispatcherToolFactory.buildResourceRegistry(agents: selected, skills: [], memories: [])
        #expect(registry.contains(specialist.nickname))
    }

    @Test("An explicit empty or disabled skill scope cannot restore access through either assembly path")
    func explicitSkillScope() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        let skill = Skill(name: "report", description: "Report", content: "Make a report")
        try store.save(skill)
        for mode in [Agent.SkillAccessMode.noSkills, .selected] {
            let agent = Agent(name: "Reader", skillAccessMode: mode)
            let direct = AgentTool(agent: agent, provider: provider(), skillStore: store, skills: [skill])
            #expect(direct.skills.isEmpty)
            #expect(!direct.makeNestedTools().contains { $0.definition.name.hasPrefix("skill_") })
            let assembled = try #require(DispatcherToolFactory.buildTools(provider: provider(), agents: [agent], memoryService: nil,
                skillStore: store, skills: [skill]).compactMap { $0 as? AgentTool }.first)
            #expect(assembled.skills.isEmpty)
        }
        #expect(Agent(name: "All", skillAccessMode: .all).permitsSkill(named: "report"))
        #expect(Agent(name: "Selected", skillNames: ["report"]).permitsSkill(named: "report"))
        #expect(!Agent(name: "Selected", skillNames: ["other"]).permitsSkill(named: "report"))
    }

    @Test("A large skill library does not duplicate the full catalog into the tool schema")
    func boundedSkillDefinition() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let names = (0..<1_000).map { "long-skill-name-\($0)" }
        let tool = SkillLoadTool(store: SkillStore(directoryURL: root), skillNames: names)
        #expect(tool.definition.description.utf8.count < 1_000)
        #expect(tool.definition.description.contains("skill_search"))
    }

    @Test("Old JSON and databases preserve their skill scope, including after reopening and space changes")
    func scopeMigrationAndIsolation() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("work.sqlite").path
        let queue = try DatabaseQueue(path: path)
        try DatabaseBootstrap.prepareSpace(queue)
        let service = AgentService(databaseQueue: queue)
        let all = Agent(name: "All")
        let selected = Agent(name: "Selected", skillNames: ["report"])
        for agent in [all, selected] {
            try await service.save(agent)
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
            json.removeValue(forKey: "skillAccessMode")
            let restored = try JSONDecoder().decode(Agent.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(restored.skillAccessMode == agent.skillAccessMode)
            json["skillAccessMode"] = "unrecognized"
            #expect(try JSONDecoder().decode(Agent.self, from: JSONSerialization.data(withJSONObject: json)).skillAccessMode == .noSkills)
        }
        try await queue.write { db in
            try db.execute(sql: "ALTER TABLE agents DROP COLUMN skillAccessMode")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v3_agent_skill_access'")
        }
        try DatabaseBootstrap.prepareSpace(queue)
        let migrated = try await service.getAll()
        #expect(migrated.first { $0.id == all.id }?.skillAccessMode == .all)
        #expect(migrated.first { $0.id == selected.id }?.skillAccessMode == .selected)
        try await service.updateSkillAccess(id: all.id, mode: .noSkills, names: [])
        let reopened = try DatabaseQueue(path: path)
        try DatabaseBootstrap.prepareSpace(reopened)
        #expect(try await AgentService(databaseQueue: reopened).getAll().first { $0.id == all.id }?.skillAccessMode == .noSkills)
        let personal = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(personal)
        let personalService = AgentService(databaseQueue: personal)
        try await personalService.save(all)
        #expect(try await personalService.getAll().first?.skillAccessMode == .all)
    }

    @Test("Editing agent information cannot overwrite a newer skill selection and vice versa")
    func independentAgentEdits() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = AgentService(databaseQueue: queue)
        let original = Agent(name: "Reader")
        try await service.save(original)
        try await service.updateSkillAccess(id: original.id, mode: .selected, names: ["report"])
        var staleForm = original
        staleForm.description = "New responsibilities"
        try await service.updateInfo(staleForm)
        var stored = try #require(try await service.getAll().first)
        #expect(stored.description == staleForm.description)
        #expect(stored.skillAccessMode == .selected && stored.skillNames == ["report"])
        try await service.updateSkillAccess(id: original.id, mode: .noSkills, names: [])
        stored = try #require(try await service.getAll().first)
        #expect(stored.description == staleForm.description && stored.skillAccessMode == .noSkills)
        try await service.delete(id: original.id)
        await #expect(throws: SpaceServiceError.self) { try await service.updateInfo(staleForm) }
        #expect(try await service.getAll().isEmpty)
    }

    @Test("Restoring a legacy backup into an existing agent cannot retain wider target skill access")
    func legacyBackupSkillScope() async throws {
        let source = try DatabaseQueue(), target = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(source)
        try DatabaseBootstrap.prepareSpace(target)
        let sourceService = AgentService(databaseQueue: source), targetService = AgentService(databaseQueue: target)
        let selected = Agent(name: "Reader", skillNames: ["report"])
        try await sourceService.save(selected)
        var targetAgent = selected
        targetAgent.skillAccessMode = .all
        try await targetService.save(targetAgent)
        let exporter = SpaceDatabaseBackupStore(queue: source, space: "work", noteCipher: .plaintext)
        var table = try #require(try await exporter.export().tables.first { $0.name == "agents" })
        let index = try #require(table.columns.firstIndex(of: "skillAccessMode"))
        table = .init(name: table.name, columns: table.columns.enumerated().filter { $0.offset != index }.map(\.element),
            primaryKey: table.primaryKey, rows: table.rows.map { row in row.enumerated().filter { $0.offset != index }.map(\.element) })
        let importer = SpaceDatabaseBackupStore(queue: target, space: "work", noteCipher: .plaintext)
        let plan = try await importer.plan(.init(space: "work", tables: [table]), sourceSpace: "work")
        _ = try await importer.apply(plan, willCommit: { _ in })
        var restored = try #require(try await targetService.getAll().first)
        #expect(restored.skillAccessMode == .selected)
        #expect(restored.permitsSkill(named: "report") && !restored.permitsSkill(named: "other"))
        try await sourceService.updateSkillAccess(id: selected.id, mode: .noSkills, names: [])
        let current = try await exporter.export()
        let currentTable = try #require(current.tables.first { $0.name == "agents" })
        let currentPlan = try await importer.plan(.init(space: "work", tables: [currentTable]), sourceSpace: "work")
        _ = try await importer.apply(currentPlan, willCommit: { _ in })
        restored = try #require(try await targetService.getAll().first)
        #expect(restored.skillAccessMode == .noSkills)
    }

    @Test("The management tools express all, selected and no skills without reopening an empty selection")
    func scopeManagementTools() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let service = AgentService(databaseQueue: queue)
        let tool = AgentsSaveTool(service: service)
        _ = try await tool.execute(argumentsJSON: #"{"name":"Reader","skills":[]}"#)
        #expect(try await service.getAll().first?.skillAccessMode == .noSkills)
        _ = try await tool.execute(argumentsJSON: #"{"name":"Reader","description":"Updated"}"#)
        #expect(try await service.getAll().first?.skillAccessMode == .noSkills)
        _ = try await tool.execute(argumentsJSON: #"{"name":"Reader","skill_access":"all"}"#)
        #expect(try await service.getAll().first?.skillAccessMode == .all)
        _ = try await tool.execute(argumentsJSON: #"{"name":"Reader","skills":["report"]}"#)
        #expect(try await service.getAll().first?.skillAccessMode == .selected)
        await #expect(throws: LLMError.self) {
            try await tool.execute(argumentsJSON: #"{"name":"Reader","skill_access":"invalid"}"#)
        }
    }

    @Test("Validation belongs to the checked package, and edits, external changes and stale results revoke it")
    func validationTracksPackage() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        var skill = Skill(name: "report", content: "Instructions")
        try store.save(skill)
        try store.writeFile(name: skill.name, relativePath: "scripts/run.py", content: "pass")
        try store.writeFile(name: skill.name, relativePath: "references/config.json", content: "{}")
        let passed = SkillValidationRecord(outcome: .runtimePassed, executed: true)
        store.saveValidationRecord(passed, name: skill.name)
        let previous = store.validationRecord(name: skill.name)
        #expect(previous.wasExecuted && previous.packageDigest != nil)
        try store.writeFile(name: skill.name, relativePath: "references/config.json", content: "{\"changed\":true}")
        #expect(store.validationRecord(name: skill.name).outcome == .unverified)
        store.saveValidationRecord(previous, name: skill.name)
        #expect(store.validationRecord(name: skill.name).outcome == .unverified)
        store.saveValidationRecord(passed, name: skill.name)
        try store.deleteFile(name: skill.name, relativePath: "scripts/run.py")
        #expect(store.validationRecord(name: skill.name).outcome == .unverified)
        store.saveValidationRecord(passed, name: skill.name)
        skill.content = "Updated instructions"
        try store.save(skill)
        #expect(store.validationRecord(name: skill.name).outcome == .unverified)
        store.saveValidationRecord(passed, name: skill.name)
        let resource = try store.folderURL(for: skill.name).appendingPathComponent("references/config.json")
        try Data("external edit".utf8).write(to: resource)
        #expect(SkillStore(directoryURL: root).validationRecord(name: skill.name).outcome == .unverified)
        try store.delete(name: skill.name)
        store.saveValidationRecord(passed, name: skill.name)
        #expect(!FileManager.default.fileExists(atPath: try store.folderURL(for: skill.name).path))
    }

    @Test("An imported package cannot carry a trusted runtime pass from another installation")
    func importedValidationIsUnverified() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = SkillStore(directoryURL: root.appendingPathComponent("source"))
        let target = SkillStore(directoryURL: root.appendingPathComponent("target"))
        let skill = Skill(name: "report", content: "Instructions")
        try source.save(skill)
        source.saveValidationRecord(.init(outcome: .runtimePassed, executed: true), name: skill.name)
        #expect(source.validationRecord(name: skill.name).wasExecuted)
        _ = try target.importFolder(from: source.folderURL(for: skill.name))
        #expect(target.validationRecord(name: skill.name).outcome == .unverified)
    }

    @Test("Rolling back the oldest retained version is complete, preserves scratch and stays disabled")
    func oldestVersionRollback() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        let name = "report"
        try store.save(Skill(name: name, content: "oldest"))
        try store.writeFile(name: name, relativePath: "scripts/old.py", content: "pass")
        let binary = Data([0, 255, 128, 1])
        let binaryURL = try store.folderURL(for: name).appendingPathComponent("template.bin")
        try binary.write(to: binaryURL)
        let oldest = try store.snapshotVersion(name: name)
        for index in 1..<SkillStore.maxVersions {
            try store.save(Skill(name: name, content: "version-\(index)"))
            _ = try store.snapshotVersion(name: name)
        }
        try store.save(Skill(name: name, content: "current"))
        try store.deleteFile(name: name, relativePath: "scripts/old.py")
        try store.writeFile(name: name, relativePath: "scripts/new.py", content: "pass")
        try store.writeFile(name: name, relativePath: "scratch/keep.txt", content: "Keep this output")
        try store.setEnabled(name: name, enabled: false)
        store.saveValidationRecord(.init(outcome: .runtimePassed, executed: true), name: name)
        try store.rollback(name: name, versionId: oldest.id)
        #expect(try store.loadBody(name: name).contains("oldest"))
        #expect(try store.files(for: name).contains("scripts/old.py"))
        #expect(try !store.files(for: name).contains("scripts/new.py"))
        #expect(try Data(contentsOf: binaryURL) == binary)
        #expect(try store.readFile(name: name, relativePath: "scratch/keep.txt") == "Keep this output")
        #expect(try store.list().first?.isEnabled == false)
        #expect(store.validationRecord(name: name).outcome == .unverified)
        #expect(try store.listVersions(name: name).count <= SkillStore.maxVersions)
    }

    @Test("A corrupt rollback version leaves all current files intact")
    func failedRollbackKeepsCurrentPackage() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root)
        try store.save(Skill(name: "report", content: "old"))
        let version = try store.snapshotVersion(name: "report")
        try store.save(Skill(name: "report", content: "current"))
        try store.writeFile(name: "report", relativePath: "scripts/current.py", content: "pass")
        let versionRoot = try store.versionsRootURL(for: "report").appendingPathComponent(version.id)
        try Data("invalid manifest".utf8).write(to: versionRoot.appendingPathComponent("SKILL.md"))
        #expect(throws: (any Error).self) { try store.rollback(name: "report", versionId: version.id) }
        #expect(try store.loadBody(name: "report").contains("current"))
        #expect(try store.readFile(name: "report", relativePath: "scripts/current.py") == "pass")
    }

    @Test("A failed script is counted once, so a skill with only failures has a 100 percent failure rate")
    func failureRateUsesActualEvents() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = SkillUsageLog(spaceDirectoryURL: root)
        log.record(.init(skill: "report", tool: "skill_run_script", time: Date(), success: false, detail: "fixture"))
        let stats = try #require(log.usageStats()["report"])
        #expect(stats.total == 1 && stats.failures == 1 && stats.failureRate == 1)
    }
}
