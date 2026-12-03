import Foundation

/// An immutable, space-bound source for generation and later conflict detection.
public struct SkillRewriteSource: Sendable {
    public let name: String
    public let document: String
    public let resourceContents: [String: String]
    public let digest: String
    fileprivate let original: Skill
    fileprivate let files: [String: Data]
    fileprivate let store: SkillStore
    public var resourcePaths: [String] { files.keys.filter { $0 != "SKILL.md" && !$0.hasPrefix(".") }.sorted() }

    public init(store: SkillStore, name: String) throws {
        let snapshot = try ScriptBundleSnapshot(root: store.folderURL(for: name))
        let files = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.path, $0.data) })
        guard let bytes = files["SKILL.md"], let document = String(data: bytes, encoding: .utf8) else { throw SkillStore.StoreError.unreadableFile }
        var original = try SkillDocument.parse(document)
        original.name = name
        original.isEnabled = files[SkillStore.disabledMarker] == nil
        let extensions: Set<String> = ["py", "sh", "md", "txt", "json", "csv", "yaml", "yml", "toml", "js", "ts", "sql"]
        var resources: [String: String] = [:], total = 0
        for path in files.keys.sorted() where path != "SKILL.md" && !path.hasPrefix(".") {
            guard extensions.contains((path as NSString).pathExtension.lowercased()), let data = files[path],
                  let text = String(data: data, encoding: .utf8) else { continue }
            total += data.count
            guard data.count <= 200_000, total <= 512 * 1024 else { throw SkillStore.StoreError.resourceTooLarge }
            resources[path] = text
        }
        guard try store.executionDependencyDigest(name: name) == snapshot.digest else { throw SkillStore.StoreError.packageChanged }
        self.name = name; self.document = document; self.original = original
        self.files = files; self.resourceContents = resources; self.digest = snapshot.digest; self.store = store
    }
}

/// Preparing a rewrite never writes a package or executes a script. Apply is a separate action.
public struct SkillRewriteDraft: Sendable, Identifiable {
    public let id = UUID()
    public struct Change: Sendable, Identifiable, Equatable {
        public let path: String
        public let existed: Bool
        public let before: String?
        public let after: String
        public var id: String { path }
    }

    public let package: GeneratedSkillPackage
    public let changes: [Change]
    public let validation: SkillValidationRecord
    public let willDisable: Bool
    private let source: SkillRewriteSource

    public init(source: SkillRewriteSource, package: GeneratedSkillPackage, validation: SkillValidationRecord,
                disableForRepair: Bool = false) throws {
        var skill = package.skill.preservingMetadata(from: source.original)
        skill.name = source.name
        skill.isEnabled = source.original.isEnabled && !disableForRepair
        let document = SkillDocument.render(skill)
        _ = try SkillDocument.parse(document)
        let resources = package.scripts + package.references
        guard Set(resources.map(\.path)).count == resources.count else { throw SkillStore.StoreError.unsafePath }
        for file in resources {
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            guard file.path.hasPrefix("scripts/") || file.path.hasPrefix("references/"),
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !file.path.contains("\\"), file.path.rangeOfCharacter(from: .controlCharacters) == nil else { throw SkillStore.StoreError.unsafePath }
        }
        var proposed = Dictionary(uniqueKeysWithValues: resources.map { ($0.path, $0.content) })
        guard proposed["SKILL.md"] == nil else { throw SkillStore.StoreError.protectedFile }
        proposed["SKILL.md"] = document
        self.changes = proposed.keys.sorted().compactMap { path in
            guard let text = proposed[path], source.files[path] != Data(text.utf8) else { return nil }
            return Change(path: path, existed: source.files[path] != nil,
                before: source.files[path].flatMap { String(data: $0, encoding: .utf8) }, after: text)
        }
        self.package = GeneratedSkillPackage(skill: skill, scripts: package.scripts, references: package.references)
        var required = Set(source.files.keys.filter { $0.hasSuffix(".py") })
        required.formUnion(package.scripts.map(\.path).filter { $0.hasSuffix(".py") })
        let checked = Set(validation.scripts.filter { $0.outcome == .syntaxPassed }.map(\.path))
        self.validation = validation.outcome == .runtimePassed
            || (validation.outcome == .syntaxPassed && !required.isSubset(of: checked)) ? .unverified : validation
        self.willDisable = source.original.isEnabled && !skill.isEnabled
        self.source = source
    }

    @discardableResult
    public func apply() throws -> String {
        let name = try source.store.installPackage(package.skill,
            scripts: package.scripts.map { ($0.path, $0.content) },
            references: package.references.map { ($0.path, $0.content) },
            overwrite: true, preserveExistingResources: true, expectedDigest: source.digest)
        source.store.saveValidationRecord(validation, name: name)
        return name
    }
}
