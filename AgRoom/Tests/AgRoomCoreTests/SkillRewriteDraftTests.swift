import Foundation
import Testing
@testable import AgRoomCore

@Suite("Skill rewrite review and conflict safety")
struct SkillRewriteDraftTests {
    private func waitFor(_ signal: DispatchSemaphore, until deadline: DispatchTime) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: signal.wait(timeout: deadline) == .success)
            }
        }
    }
    private func fixture() throws -> (root: URL, store: SkillStore, other: SkillStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SkillStore(directoryURL: root.appendingPathComponent("work/skills"))
        let other = SkillStore(directoryURL: root.appendingPathComponent("personal/skills"))
        let schema = #"{"type":"object","properties":{"count":{"type":"integer"}},"required":["count"]}"#
        let original = Skill(name: "report", content: "Original", allowedTools: "skill_run_script",
            workspaceFolder: "/workspace/scoped", outputs: ["scratch/report.json"],
            outputRequiredFields: ["count"], inputSchema: schema,
            outputSchemas: ["scratch/report.json": schema], extraFrontmatter: ["metadata": "\n  owner: local"])
        try store.save(original)
        try store.writeFile(name: "report", relativePath: "scripts/helper.py", content: "pass")
        try store.writeFile(name: "report", relativePath: "references/keep.md", content: "Keep this resource")
        try other.save(Skill(name: "report", content: "Other space"))
        return (root, store, other)
    }

    private func proposed() -> GeneratedSkillPackage {
        GeneratedSkillPackage(skill: Skill(name: "renamed-by-model", content: "Revised"),
            scripts: [.init(path: "scripts/run.py", content: "raise RuntimeError('must not run while saving')")])
    }

    @Test("Preview changes no files; apply preserves contracts, other resources and space ownership")
    func previewAndApply() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try SkillRewriteSource(store: f.store, name: "report")
        let otherDigest = try f.other.executionDependencyDigest(name: "report")
        let preview = try SkillRewriteDraft(source: source, package: proposed(), validation: .unverified)
        #expect(try f.store.executionDependencyDigest(name: "report") == source.digest)
        #expect(try f.store.listVersions(name: "report").isEmpty)
        #expect(preview.changes.contains { $0.path == "SKILL.md" && $0.before?.contains("Original") == true && $0.after.contains("Revised") })
        #expect(preview.changes.contains { $0.path == "scripts/run.py" && !$0.existed })
        #expect(preview.package.skill.name == "report")
        _ = try preview.apply()
        let saved = try #require(f.store.skill(named: "report"))
        #expect(saved.inputSchema != nil && !saved.outputSchemas.isEmpty)
        #expect(saved.outputs == ["scratch/report.json"] && saved.outputRequiredFields == ["count"])
        #expect(saved.workspaceFolder == "/workspace/scoped" && saved.allowedTools == "skill_run_script")
        #expect(saved.extraFrontmatter["metadata"]?.contains("owner: local") == true)
        #expect(try f.store.readFile(name: "report", relativePath: "references/keep.md") == "Keep this resource")
        #expect(try f.store.readFile(name: "report", relativePath: "scripts/helper.py") == "pass")
        #expect(try f.store.listVersions(name: "report").count == 1)
        #expect(try f.other.executionDependencyDigest(name: "report") == otherDigest)
        #expect(f.store.validationRecord(name: "report").outcome == .unverified)
    }

    @Test("A stale preview cannot overwrite edits, state changes or deletion", arguments: ["reference", "disabled", "deleted"])
    func stalePreview(_ edit: String) throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try SkillRewriteSource(store: f.store, name: "report")
        let preview = try SkillRewriteDraft(source: source, package: proposed(), validation: .unverified)
        let anotherStore = SkillStore(directoryURL: f.store.skillsDirectoryURL)
        switch edit {
        case "reference": try anotherStore.writeFile(name: "report", relativePath: "references/keep.md", content: "Newer edit")
        case "disabled": try anotherStore.setEnabled(name: "report", enabled: false)
        default: try anotherStore.delete(name: "report")
        }
        #expect(throws: SkillStore.StoreError.packageChanged) { _ = try preview.apply() }
        #expect(try f.store.listVersions(name: "report").isEmpty)
        if edit == "reference" {
            #expect(try f.store.readFile(name: "report", relativePath: "references/keep.md") == "Newer edit")
        } else if edit == "disabled" {
            #expect(try f.store.list().first?.isEnabled == false)
        } else {
            #expect(!FileManager.default.fileExists(atPath: try f.store.folderURL(for: "report").path))
        }
    }

    @Test("Cancelling a preview needs no rollback because the original has not been touched")
    func discardedPreview() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try SkillRewriteSource(store: f.store, name: "report")
        _ = try SkillRewriteDraft(source: source, package: proposed(), validation: .unverified)
        #expect(try f.store.executionDependencyDigest(name: "report") == source.digest)
        #expect(try f.store.listVersions(name: "report").isEmpty)
        #expect(try !f.store.files(for: "report").contains("scripts/run.py"))
    }

    @Test("Syntax success cannot cover preserved scripts that were not checked")
    func validationCoverage() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try SkillRewriteSource(store: f.store, name: "report")
        let onlyNew = SkillValidationRecord(outcome: .syntaxPassed,
            scripts: [.init(path: "scripts/run.py", outcome: .syntaxPassed)])
        let draft = try SkillRewriteDraft(source: source, package: proposed(), validation: onlyNew)
        #expect(draft.validation.outcome == .unverified)
        let oldRuntimePass = try SkillRewriteDraft(source: source, package: proposed(),
            validation: .init(outcome: .runtimePassed, executed: true))
        #expect(oldRuntimePass.validation.outcome == .unverified)
    }

    @Test("Duplicate output paths and invalid contracts are rejected before apply")
    func invalidDraft() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try SkillRewriteSource(store: f.store, name: "report")
        let duplicated = GeneratedSkillPackage(skill: Skill(name: "report", content: "New"),
            scripts: [.init(path: "scripts/run.py", content: "pass"), .init(path: "scripts/run.py", content: "raise RuntimeError()")])
        #expect(throws: SkillStore.StoreError.unsafePath) {
            _ = try SkillRewriteDraft(source: source, package: duplicated, validation: .unverified)
        }
        let invalid = GeneratedSkillPackage(skill: Skill(name: "report", inputSchema: #"{"type":"string","pattern":"x"}"#))
        #expect(throws: SkillContractError.self) { _ = try SkillRewriteDraft(source: source, package: invalid, validation: .unverified) }
        #expect(try f.store.executionDependencyDigest(name: "report") == source.digest)
    }

    @Test("A failed script only disables the skill after the reviewed version is applied")
    func deferredDisable() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let draft = try SkillRewriteDraft(source: SkillRewriteSource(store: f.store, name: "report"),
            package: proposed(), validation: .init(outcome: .failed), disableForRepair: true)
        #expect(draft.willDisable)
        #expect(try f.store.list().first?.isEnabled == true)
        _ = try draft.apply()
        #expect(try f.store.list().first?.isEnabled == false)
    }

    @Test("Independent store instances serialize mutations of one skill without blocking the other space", .responsiveExecutor)
    func sharedWriteCoordination() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let attempted = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        let first = Task.detached {
            try f.store.withSkillWriteLock("report") {
                entered.signal()
                guard release.wait(timeout: .now() + 10) == .success else { throw SkillStore.StoreError.unreadableFile }
                try f.store.writeFile(name: "report", relativePath: "references/keep.md", content: "First")
            }
        }
        defer { release.signal() }
        let acquired = await waitFor(entered, until: .now() + 5)
        #expect(acquired)
        guard acquired else { _ = try await first.value; return }
        let another = SkillStore(directoryURL: f.store.skillsDirectoryURL)
        let second = Task.detached {
            attempted.signal()
            try another.writeFile(name: "report", relativePath: "references/keep.md", content: "Second")
            finished.signal()
        }
        #expect(await waitFor(attempted, until: .now() + 5))
        // A different space has its own queue even when the skill name is identical.
        try f.other.writeFile(name: "report", relativePath: "references/other.md", content: "Independent")
        let raced = await waitFor(finished, until: .now() + .milliseconds(150))
        release.signal()
        try await first.value
        try await second.value
        #expect(!raced)
        #expect(try f.store.readFile(name: "report", relativePath: "references/keep.md") == "Second")
    }
}
