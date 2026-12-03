import Foundation
import Testing
@testable import AgRoomCore

private let countContract = #"{"type":"object","properties":{"count":{"type":"integer","minimum":1,"maximum":10},"label":{"type":"string","minLength":1,"maxLength":12}},"required":["count"],"additionalProperties":false}"#

@Suite("Skill frontmatter compatibility")
struct SkillFrontmatterTests {
    @Test("Block scalars and lists preserve opaque metadata without interpreting nested tool declarations")
    func yamlCompatibility() throws {
        let text = """
        ---
        name: report
        alias: 'O''Reilly'
        description: >-
          First line
          second line

          Another paragraph
        allowed-tools:
          - files_read
          - 'skill_file'
        variables: [city, "a,b"]
        outputs:
          - scratch/report.json
        metadata:
          name: wrong-name
          allowed-tools: web_fetch
        ---
        # Body
        ---
        Keep this rule.
        """
        let skill = try SkillDocument.parse(text)
        #expect(skill.name == "report" && skill.alias == "O'Reilly")
        #expect(skill.description == "First line second line\nAnother paragraph")
        #expect(SkillToolDeclaration(rawValue: skill.allowedTools).names == ["files_read", "skill_file"])
        #expect(skill.variables == ["city", "a,b"])
        #expect(skill.content.contains("---\nKeep this rule."))
        let roundTrip = try SkillDocument.parse(SkillDocument.render(skill))
        #expect(roundTrip.extraFrontmatter == skill.extraFrontmatter)
        #expect(roundTrip.description == skill.description && roundTrip.variables == skill.variables)
        #expect(roundTrip.allowedTools == skill.allowedTools)
    }

    @Test("Quoted escapes, multiline values and comma-containing paths round trip")
    func quotedRoundTrip() throws {
        let skill = Skill(name: "report", alias: "A \"quoted\" \\ path", description: "First\nSecond",
            content: "Use the template.", outputs: ["scratch/report,final.json"])
        let parsed = try SkillDocument.parse(SkillDocument.render(skill))
        #expect(parsed.alias == skill.alias && parsed.description == skill.description)
        #expect(parsed.outputs == skill.outputs)
        #expect(try SkillDocument.parse("\u{FEFF}---\r\nname: bom\r\n---\r\nbody").name == "bom")
        #expect(try SkillDocument.parse("---\nname: literal\ndescription: |\n  first\n  second\n---\nbody").description == "first\nsecond\n")
    }

    @Test("Malformed or ambiguous declarations are rejected", arguments: [
        "name: a\nname: b", "name: a\nallowed-tools: *defaults", "name: a\nAllowed-Tools: files_read",
        "name: a\ndescription:\n  nested: unsupported", "name: a\nallowed-tools: [files_read",
        "name: a\ninput-schema:", "name: a\noutput-schemas:", "name: a\ndescription: \"unfinished"
    ])
    func malformedFields(_ header: String) {
        #expect(throws: (any Error).self) { _ = try SkillDocument.parse("---\n" + header + "\n---\nbody") }
    }

    @Test("Explicit blank list entries never inherit all tools", arguments: ["[]", "['']", "[\"  \"]"])
    func explicitEmpty(_ value: String) throws {
        let skill = try SkillDocument.parse("---\nname: report\nallowed-tools: " + value + "\n---\nbody")
        #expect(SkillToolDeclaration(rawValue: skill.allowedTools) == .explicitEmpty)
    }

    @Test("Contracts survive SKILL.md and JSON serialization")
    func contractRoundTrip() throws {
        let skill = Skill(name: "report", inputSchema: countContract, outputSchemas: ["scratch/report.json": countContract])
        let parsed = try SkillDocument.parse(SkillDocument.render(skill))
        #expect(parsed.inputSchema == skill.inputSchema)
        let output = try #require(parsed.outputSchemas["scratch/report.json"])
        #expect(try SkillJSONContract.encode(JSONSerialization.jsonObject(with: Data(output.utf8)))
            == SkillJSONContract.encode(JSONSerialization.jsonObject(with: Data(countContract.utf8))))
        let decoded = try JSONDecoder().decode(Skill.self, from: JSONEncoder().encode(parsed))
        #expect(decoded.inputSchema == parsed.inputSchema && decoded.outputSchemas == parsed.outputSchemas)
        #expect(try SkillDocument.parse("---\nname: inline\ninput-schema: " + countContract + "\n---\nbody").inputSchema != nil)
    }
}

@Suite("Skill typed input and output contracts")
struct SkillContractTests {
    @Test("Types, required values, bounds and extra fields are checked", arguments: [
        #"{"count":true}"#, #"{"count":0}"#, #"{"count":11}"#, #"{"count":1.5}"#, #"{}"#,
        #"{"count":2,"label":null}"#, #"{"count":2,"label":""}"#, #"{"count":2,"extra":"PRIVATE_VALUE"}"#
    ])
    func invalidInputs(_ json: String) throws {
        let value = try JSONSerialization.jsonObject(with: Data(json.utf8))
        #expect(throws: SkillContractError.self) { try SkillJSONContract.validate(value, schema: countContract) }
    }

    @Test("Nested, enum and Unicode constraints validate precisely")
    func validInputs() throws {
        try SkillJSONContract.validate(["count": 3, "label": "报告"], schema: countContract)
        let schema = #"{"type":"array","minItems":1,"maxItems":2,"items":{"type":"object","properties":{"state":{"type":"string","enum":["ready","done"]},"icon":{"type":"string","maxLength":1}},"required":["state"]}}"#
        try SkillJSONContract.validate([["state": "ready", "icon": "🚀"]], schema: schema)
        #expect(throws: SkillContractError.self) { try SkillJSONContract.validate([["state": "other"]], schema: schema) }
        #expect(throws: SkillContractError.self) { try SkillJSONContract.validate([], schema: schema) }
    }

    @Test("Unsupported assertions never silently pass", arguments: [
        #"{"type":"string","pattern":".*"}"#, #"{"type":"object","$ref":"somewhere"}"#,
        #"{"type":"integer","minimum":true}"#, #"{"type":"integer","minLength":1}"#,
        #"{"type":"array","items":true}"#, #"{"type":"object","additionalProperties":{"type":"string"}}"#,
        #"{"type":"number","minimum":5,"maximum":1}"#
    ])
    func unsupportedSchema(_ schema: String) {
        #expect(throws: SkillContractError.self) { try SkillJSONContract.validateDefinition(schema) }
    }

    @Test("Structured input stays in one argument, while legacy argv is unchanged")
    func structuredArguments() throws {
        let metadata = Skill(name: "report", inputSchema: countContract)
        let args = try SkillRunScriptTool.scriptArguments(["parameters": ["count": 2, "label": "$(ignored)"]], metadata: metadata)
        #expect(args.count == 2 && args[0] == "--agroom-parameters")
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(args[1].utf8)) as? [String: Any])
        #expect(parsed["label"] as? String == "$(ignored)")
        #expect(try SkillRunScriptTool.scriptArguments(["args": ["--input", "a.csv"]], metadata: Skill(name: "legacy")) == ["--input", "a.csv"])
        #expect(throws: SkillContractError.self) { _ = try SkillRunScriptTool.scriptArguments([:], metadata: metadata) }
        #expect(throws: SkillContractError.self) { _ = try SkillRunScriptTool.scriptArguments(["parameters": [:]], metadata: Skill(name: "legacy")) }
        #expect(throws: SkillContractError.self) {
            _ = try SkillRunScriptTool.scriptArguments(["parameters": ["count": 2], "args": ["--agroom-parameters={}"]], metadata: metadata)
        }
    }

    @Test("Input is rejected before process execution; load usage is counted once")
    func runtimePreflight() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SkillStore(directoryURL: root.appendingPathComponent("work/skills"))
        try store.save(Skill(name: "report", content: "Do the task.", inputSchema: countContract))
        try store.writeFile(name: "report", relativePath: "scripts/run.py", content: "raise RuntimeError('must not run')")
        let executor = PythonExecutor(workspaceName: "contract-check", workspaceRoot: root)
        let run = SkillRunScriptTool(store: store, executor: executor, allowedSkillNames: ["report"])
        await #expect(throws: SkillContractError.self) {
            _ = try await run.execute(argumentsJSON: #"{"name":"report","path":"scripts/run.py","parameters":{"count":false}}"#)
        }
        let validator = SkillValidationService(store: store, executor: executor)
        #expect(await validator.smokeTest(name: "report", relativePath: "scripts/run.py").outcome == .unverified)
        let log = SkillUsageLog(skillsDirectoryURL: store.skillsDirectoryURL)
        let load = SkillLoadTool(store: store, skillNames: ["report"], usageLog: log)
        _ = try await load.execute(argumentsJSON: #"{"name":"report","parameters":{"count":1}}"#)
        await #expect(throws: SkillContractError.self) {
            _ = try await load.execute(argumentsJSON: #"{"name":"report","parameters":{"count":"PRIVATE_VALUE"}}"#)
        }
        let stats = try #require(log.usageStats()["report"])
        #expect(stats.total == 2 && stats.loads == 1 && stats.failures == 1)
        #expect(!log.entries(for: "report").contains { $0.detail.contains("PRIVATE_VALUE") })
    }

    @Test("Output schemas check frozen invocation bytes and reject inherited output")
    func artifactValidation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("report.json")
        let metadata = Skill(name: "report", outputSchemas: ["scratch/report.json": countContract])
        try Data(#"{"count":2}"#.utf8).write(to: file)
        var result = PythonExecutionResult(outcome: .exited(0), stdout: "", stderr: "", duration: 0)
        result.skillOutputs = Dictionary(uniqueKeysWithValues: try ScriptBundleSnapshot(root: root, outputs: true).entries.map { ($0.path, $0) })
        try Data(#"{"count":false}"#.utf8).write(to: file)
        #expect(SkillRunScriptTool.artifactReceipt(metadata: metadata, result: result, output: "")?.status == .completed)
        result.skillOutputs = Dictionary(uniqueKeysWithValues: try ScriptBundleSnapshot(root: root, outputs: true).entries.map { ($0.path, $0) })
        #expect(SkillRunScriptTool.artifactReceipt(metadata: metadata, result: result, output: "")?.code == .skillArtifactInvalid)
        result.skillOutputs = [:]; result.inheritedSkillPaths = ["report.json"]
        #expect(SkillRunScriptTool.artifactReceipt(metadata: metadata, result: result, output: "")?.code == .skillArtifactMissing)
    }

    @Test("Structured input distinguishes completion steps, independent of key ordering")
    func receiptIdentity() throws {
        let trace = DispatcherTraceEntry(toolName: "skill_run_script", argumentsPreview: "", resultPreview: "", duration: 0, succeeded: true)
        func step(_ parameters: String) throws -> DispatcherEngine.SkillScriptReceipt {
            try #require(DispatcherEngine.SkillScriptReceipt.from(.init(id: "call", name: "skill_run_script",
                argumentsJSON: "{\"name\":\"report\",\"path\":\"scripts/run.py\",\"parameters\":" + parameters + "}"), record: trace))
        }
        #expect(try step(#"{"count":1,"label":"a"}"#).isSameStep(as: step(#"{"label":"a","count":1}"#)))
        #expect(try !step(#"{"count":1}"#).isSameStep(as: step(#"{"count":2}"#)))
    }

    @Test("Generation and review serialization retain contracts")
    func generationRoundTrip() throws {
        let original = GeneratedSkillPackage(skill: Skill(name: "report", content: "Do the task.",
            inputSchema: countContract, outputSchemas: ["scratch/report.json": countContract]))
        let decoded = try SkillGenerator.decode(SkillGenerator.encodePackage(original))
        #expect(decoded.inputSchema != nil && decoded.outputSchemas["scratch/report.json"] != nil)
        #expect(throws: SkillContractError.self) {
            _ = try SkillGenerator.decode(#"{"name":"bad","content":"x","input_schema":{"type":"string","pattern":".*"}}"#)
        }
    }
}
