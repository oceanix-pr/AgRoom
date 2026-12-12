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

    @Test("Assembly preserves a deferred specialist roster and guidance before schema discovery")
    func deferredAgentAssembly() throws {
        let specialist = Agent(name: "Reviewer", description: "Swift source code investigation and independent review")
        let tools = DispatcherToolFactory.buildTools(provider: provider(), agents: [specialist], memoryService: nil)
        let available = Set(tools.map { $0.definition.name })
        let query = "Investigate the Swift source code and propose a fix"
        let routing = EngineAssembly.delegationRouting(agents: [specialist], availableToolNames: available,
            query: query, domains: [.coding])
        #expect(routing.recommendedToolNames == [specialist.toolName])
        // Exhaust the extra schema budget: the metadata and pre-discovery rules must survive.
        let additions = EngineAssembly.codingAgentDisclosures(definitions: tools.map(\.definition), query: query,
            recommendedToolNames: routing.recommendedToolNames, schemaBudget: 0)
        #expect(additions.isEmpty)
        let direct = ToolCatalog.codingCore.intersection(available)
        let registry = DispatcherToolFactory.buildResourceRegistry(agents: routing.agents, skills: [], memories: [],
            availableToolNames: direct, registeredAgentToolNames: available, includeToolGuidance: false)
        #expect(registry.contains(specialist.toolName))
        #expect(registry.contains(specialist.description))
        #expect(!registry.contains("[Delegation Guide]")) // Rules belong in trusted host context.
        let modules = DispatcherToolFactory.buildToolPromptModules(agents: [specialist], availableToolNames: available)
        let engine = DispatcherEngine(tools: tools, systemPrompt: "rules", toolDisclosure: .coding,
            disclosedToolNames: additions, contextPrompts: [DispatcherToolFactory.delegationDiscoveryGuidance],
            turnReferences: [registry], toolPromptModules: modules)
        #expect(!engine.effectiveTools().contains { $0.name == specialist.toolName })
        #expect(engine.contextPrompts.joined().contains("[Delegation Guide]"))
        #expect(engine.contextPrompts.joined().contains("tools_search"))
        #expect(engine.contextPrompts.joined().contains("read-only analysis"))
        #expect(engine.turnReferences.joined().contains(specialist.toolName))
        let catalog = try #require(engine.toolCatalog)
        let result = try catalog.search(argumentsJSON: "{\"query\":\"\(specialist.toolName)\",\"limit\":1}")
        #expect(result.contains(specialist.toolName))
        #expect(result.contains("parameters"))
        #expect(result.contains("Delegation Guide"))
    }

    @Test("Ordinary domains co-select specialists without requiring the agents domain")
    func crossDomainDelegation() {
        let cases: [(LocalIntentDomain, String, String)] = [
            (.coding, "Investigate the Swift repository", "Swift source code review"),
            (.web, "Research battery industry news", "battery industry research"),
            (.files, "分析这批合同文档", "合同文档审查")
        ]
        for (domain, query, specialty) in cases {
            let specialist = Agent(name: "Specialist", description: specialty)
            let definitions = [AgentTool(agent: specialist, provider: provider()).definition,
                ToolDefinition(name: "ask_user", description: "Ask", parametersSchemaJSON: "{}")]
            let available = Set(definitions.map(\.name))
            let routing = EngineAssembly.delegationRouting(agents: [specialist], availableToolNames: available,
                query: query, domains: [domain])
            let direct = LocalIntentRoute(domains: [domain]).directToolNames(definitions: definitions, query: query,
                recommendedAgentToolNames: routing.recommendedToolNames)
            #expect(routing.recommendedToolNames == [specialist.toolName])
            #expect(direct.contains(specialist.toolName))
            let wire = definitions.filter { direct.contains($0.name) } + [ToolSearchTool.schema, ToolInvokeTool().definition]
            #expect(TokenEstimator.estimate(messages: [], tools: wire) <= 4_096)
        }
    }

    @Test("Coding recommendations are ordered, bounded, budgeted and still optional")
    func codingAgentBudget() {
        let agents = (0..<12).map { Agent(name: "Reviewer-\($0)", description: "Swift code review") }
        let definitions = agents.map { AgentTool(agent: $0, provider: provider()).definition }
        let available = Set(definitions.map(\.name))
        let routing = EngineAssembly.delegationRouting(agents: agents, availableToolNames: available,
            query: "Review Swift code", domains: [.coding])
        let reversed = EngineAssembly.delegationRouting(agents: Array(agents.reversed()), availableToolNames: available,
            query: "Review Swift code", domains: [.coding])
        #expect(routing.recommendedToolNames.count == 2)
        #expect(routing.agents.count == 6)
        #expect(routing.recommendedToolNames == reversed.recommendedToolNames)
        #expect(routing.agents.map(\.id) == reversed.agents.map(\.id))
        #expect(Set(routing.recommendedToolNames).isSubset(of: Set(routing.agents.map(\.toolName))))
        let direct = EngineAssembly.codingAgentDisclosures(definitions: definitions, query: "Review Swift code",
            recommendedToolNames: routing.recommendedToolNames)
        #expect(!direct.isEmpty)
        #expect(direct == routing.recommendedToolNames.filter(Set(direct).contains))
        let wire = definitions.filter { direct.contains($0.name) } + [ToolSearchTool.schema, ToolInvokeTool().definition]
        #expect(TokenEstimator.estimate(messages: [], tools: wire) <= 1_024)
        let tiny = LocalIntentRoute(domains: [.files]).directToolNames(definitions: definitions, query: "Review Swift code",
            recommendedAgentToolNames: routing.recommendedToolNames, schemaBudget: 0)
        #expect(tiny.isEmpty)
    }

    @Test("Runtime exclusions and allowlists cannot be undone by the roster or recommendations")
    func delegationScopeFiltering() {
        let allowed = Agent(name: "Allowed", description: "Swift review")
        let excluded = Agent(name: "Excluded", description: "Swift review")
        var disabled = Agent(name: "Disabled", description: "Swift review")
        disabled.isEnabled = false
        let agents = [allowed, excluded, disabled]
        let candidates = DispatcherToolFactory.buildTools(provider: provider(), agents: agents, memoryService: nil)
        let tools = RuntimeProfile(.conversation, host: .headless, allowedNames: [allowed.toolName, excluded.toolName])
            .tools(candidates, excluding: [excluded.toolName])
        let available = Set(tools.map { $0.definition.name })
        let routing = EngineAssembly.delegationRouting(agents: agents, availableToolNames: available,
            query: "Swift review", domains: [.coding])
        #expect(routing.agents.map(\.id) == [allowed.id])
        #expect(routing.recommendedToolNames == [allowed.toolName])
        let registry = DispatcherToolFactory.buildResourceRegistry(agents: agents, skills: [], memories: [],
            availableToolNames: [], registeredAgentToolNames: available)
        #expect(registry.contains(allowed.toolName))
        #expect(!registry.contains(excluded.toolName))
        #expect(!registry.contains(disabled.toolName))
        let none = EngineAssembly.delegationRouting(agents: agents, availableToolNames: [], query: "Swift review", domains: [.coding])
        #expect(none.agents.isEmpty && none.recommendedToolNames.isEmpty)
        #expect(none.reason == "filteredByRuntimeOrTaskScope")
        let direct = LocalIntentRoute(domains: [.coding]).directToolNames(definitions: tools.map(\.definition), query: "Swift review",
            recommendedAgentToolNames: [excluded.toolName, disabled.toolName])
        #expect(!direct.contains(excluded.toolName) && !direct.contains(disabled.toolName))
        for policy in [TaskDataPolicy.modelOnly, .localOnly] {
            let scope = TaskExecutionScope.make(space: .work, sessionID: nil, runID: UUID(), parentRunID: nil,
                workspaceID: nil, workspacePath: "", readRoots: [], writeRoots: [], artifactRoots: [],
                mode: .readOnly, autoReviewEnabled: false, policyVersion: "fixture", userRequest: "Swift review", dataPolicy: policy)
            let localTools = candidates.filter { scope.allowsTool(named: $0.definition.name) }
            let local = EngineAssembly.delegationRouting(agents: agents,
                availableToolNames: Set(localTools.map { $0.definition.name }), query: "Swift review", domains: [.coding])
            #expect(local.agents.isEmpty && local.recommendedToolNames.isEmpty)
        }
        let nested = AgentTool(agent: allowed, provider: provider()).makeNestedTools().map { $0.definition.name }
        #expect(!nested.contains("files_edit") && !nested.contains("files_apply_changes"))
        #expect(!nested.contains("shell_run") && !nested.contains("project_build"))
    }

    @Test("Simple chat stays lightweight while explicitly named specialists remain discoverable")
    func independentChatDelegation() {
        let agent = Agent(name: "LanguageExpert", nickname: "语言专家", description: "translation grammar 词义 语法")
        for query in ["你好", "解释一下语法", "Translate hello into Chinese"] {
            let routing = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
                query: query, domains: [.conversation], independentChat: true)
            #expect(routing.agents.isEmpty && routing.recommendedToolNames.isEmpty)
            #expect(!routing.explicitlyNamed)
        }
        let named = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
            query: "请让语言专家解释这个词", domains: [.conversation], independentChat: true)
        #expect(named.explicitlyNamed)
        #expect(named.recommendedToolNames == [agent.toolName])
        let filtered = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [],
            query: "请让语言专家解释这个词", domains: [.conversation], independentChat: true)
        #expect(!filtered.explicitlyNamed && filtered.agents.isEmpty)
        // A conversation label alone must not hide experts for attachments, goals or follow-ups.
        let attached = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
            query: "Review grammar in the attached document", domains: [.conversation], independentChat: false)
        #expect(attached.agents.map(\.id) == [agent.id])
        #expect(attached.recommendedToolNames == [agent.toolName])
    }

    @Test("Restored selections keep their schema face and diagnostics expose counts, not private text")
    func restoredDelegationAndDiagnostics() {
        let agent = Agent(name: "PrivateName", description: "Swift private description sentinel")
        let routing = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
            query: "Swift private request sentinel", domains: [.coding], allowsRecommendations: false)
        #expect(routing.recommendedToolNames.isEmpty)
        #expect(routing.agents.map(\.id) == [agent.id])
        #expect(routing.reason == "preservedSnapshot")
        let fresh = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
            query: "Swift private request sentinel", domains: [.coding])
        let diagnostic = fresh.diagnostic(disclosedToolNames: [], rosterVisible: true)
        #expect(diagnostic.contains("eligible=1") && diagnostic.contains("recommendedDeferred=1"))
        #expect(!diagnostic.contains(agent.name) && !diagnostic.contains(agent.description))
        #expect(!diagnostic.contains("private request sentinel") && !diagnostic.contains(agent.toolName))
        #expect(fresh.diagnostic(disclosedToolNames: [agent.toolName], rosterVisible: true).contains("recommendedDeferred=0"))
        #expect(fresh.diagnostic(disclosedToolNames: [], rosterVisible: false).contains("reason=independentChat"))
        let unrelated = EngineAssembly.delegationRouting(agents: [agent], availableToolNames: [agent.toolName],
            query: "botanical taxonomy", domains: [.files])
        #expect(unrelated.recommendedToolNames.isEmpty)
        #expect(unrelated.reason == "noSpecialtyMatch")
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
