import Foundation
import CryptoKit
import Darwin

public enum NativeAppIconColor: String, CaseIterable, Codable, Sendable {
    case space, blue, teal, green, orange, rose, purple, gray
}

struct NativeAppAppearance: Codable, Sendable {
    let iconColor: NativeAppIconColor
}

public struct NativeAppSnapshot: Sendable, Equatable {
    public let definition: NativeAppDefinition
    public let revision: String
    public let hasPrevious: Bool
    public var isInstalled = true
}

public struct NativeAppSummary: Sendable, Identifiable {
    public let id: String
    public let version: Int
    public let icon: String
    public let names: [String: String]
    public let summaries: [String: String]
    public var iconColor: NativeAppIconColor = .space
    public var iconColorNeedsReset = false
    public func name(language: String) -> String { names[language] ?? names["en"] ?? id }
    public func summary(language: String) -> String { summaries[language] ?? summaries["en"] ?? "" }
}

public struct NativeAppCatalog: Sendable {
    public let apps: [NativeAppSummary]
    public let invalidIDs: [String]
    public var retainedApps: [NativeAppSummary] = []
}

/// Value factory bound to one space directory. The disk actor serializes publication,
/// including stores freshly constructed by different windows; it caches no space data.
public struct NativeAppStore: Sendable {
    public let directoryURL: URL
    public let space: AppSpace
    public init(directoryURL: URL, space: AppSpace) {
        self.directoryURL = directoryURL.standardizedFileURL; self.space = space
    }

    func disk(for id: String) -> NativeAppDisk {
        NativeAppDisk.registry.instance(root: directoryURL, space: space, appID: id)
    }

    public func catalog() async throws -> NativeAppCatalog {
        try await NativeAppDisk.shared.catalog(root: directoryURL)
    }
    /// User-triggered visual preference, independent of the app definition and business state.
    public func setIconColor(_ color: NativeAppIconColor, id: String) async throws {
        try Task.checkCancellation()
        try await ResourceMaintenance.withAsyncAccess(ResourceMaintenance.directoryKey(directoryURL)) { try await disk(for: id).setIconColor(root: directoryURL, id: id, color: color) }
    }
    public func load(id: String) async throws -> NativeAppSnapshot {
        try await disk(for: id).load(root: directoryURL, id: id)
    }
    public func install(_ definition: NativeAppDefinition, replacing revision: String?) async throws {
        try Task.checkCancellation()
        try await disk(for: definition.id).maintain(root: directoryURL, id: definition.id) { disk in
            try disk.install(root: directoryURL, definition: definition, expected: revision)
        }
    }
    public func restore(id: String, replacing revision: String) async throws {
        try await disk(for: id).maintain(root: directoryURL, id: id) { disk in
            try disk.restore(root: directoryURL, id: id, expected: revision)
        }
    }
    public func remove(id: String, revision: String, keepData: Bool = false) async throws {
        try await disk(for: id).maintain(root: directoryURL, id: id) { disk in
            try disk.remove(root: directoryURL, id: id, expected: revision, keepData: keepData)
        }
    }
    public func loadState(for definition: NativeAppDefinition) async throws -> [String: NativeAppValue] {
        try await disk(for: definition.id).loadState(root: directoryURL, definition: definition)
    }
    public func saveState(_ values: [String: NativeAppValue], for definition: NativeAppDefinition) async throws {
        try Task.checkCancellation()
        try await ResourceMaintenance.withAsyncAccess(ResourceMaintenance.directoryKey(directoryURL)) { try await disk(for: definition.id).saveState(root: directoryURL, definition: definition, values: values) }
    }

    /// Called only for a URL explicitly selected by the user. Bounded even if the
    /// selected file grows after selection; symlinks and non-regular files are rejected.
    public static func importDefinition(from url: URL) async throws -> NativeAppDefinition {
        guard url.isFileURL else { throw NativeAppError(.unsafePath) }
        return try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw NativeAppError(.unsafePath) }
            defer { Darwin.close(fd) }
            return try NativeAppDefinition.decode(AppDirectory.read(fd: fd, limit: NativeAppDefinition.maximumBytes))
        }.value
    }
}

actor NativeAppDisk {
    static let shared = NativeAppDisk() // catalog enumeration only
    static let registry = NativeAppDiskRegistry()
    var cachedConnection: NativeAppConnection?
    var releaseTask: Task<Void, Never>?

    func closeDatabase() {
        releaseTask?.cancel()
        releaseTask = nil
        cachedConnection = nil
    }

    func catalog(root: URL) throws -> NativeAppCatalog {
        let directory: AppDirectory
        do { directory = try AppDirectory(url: root, create: false) }
        catch let error as NativeAppError where error.code == .missing { return NativeAppCatalog(apps: [], invalidIDs: []) }
        var apps: [NativeAppSummary] = []
        var invalid: [String] = []
        var retained: [NativeAppSummary] = []
        let ids = try directory.names().filter(NativeAppDefinition.validID).sorted()
        guard ids.count <= 64 else { throw NativeAppError(.capacity) }
        for id in ids {
            do {
                let snapshot = try load(directory: directory, id: id, includingRetained: true)
                let definition = snapshot.definition
                var summary = NativeAppSummary(id: id, version: definition.manifest.version, icon: definition.manifest.icon,
                    names: definition.i18n.mapValues { $0[definition.manifest.nameKey] ?? id },
                    summaries: definition.i18n.mapValues { $0[definition.manifest.summaryKey] ?? "" })
                do { summary.iconColor = try iconColor(app: directory.child(id, create: false)) }
                catch { summary.iconColorNeedsReset = true }
                if snapshot.isInstalled { apps.append(summary) } else { retained.append(summary) }
            } catch { invalid.append(id) }
        }
        return NativeAppCatalog(apps: apps, invalidIDs: invalid, retainedApps: retained)
    }

    func iconColor(app: AppDirectory) throws -> NativeAppIconColor {
        guard app.exists("appearance.json") else { return .space }
        do { return try JSONDecoder().decode(NativeAppAppearance.self, from: app.read("appearance.json", limit: 1024)).iconColor }
        catch let error as NativeAppError { throw error }
        catch { throw NativeAppError(.corruptData) }
    }

    func setIconColor(root: URL, id: String, color: NativeAppIconColor) throws {
        try Task.checkCancellation()
        let directory = try AppDirectory(url: root, create: false)
        _ = try load(directory: directory, id: id)
        let app = try directory.child(id, create: false)
        if color == .space { try app.removeFile("appearance.json", missingOK: true) }
        else { try app.write(JSONEncoder().encode(NativeAppAppearance(iconColor: color)), name: "appearance.json") }
    }

    func load(root: URL, id: String) throws -> NativeAppSnapshot {
        try load(directory: AppDirectory(url: root, create: false), id: id)
    }

    func load(directory: AppDirectory, id: String, includingRetained: Bool = false) throws -> NativeAppSnapshot {
        guard NativeAppDefinition.validID(id) else { throw NativeAppError(.unsafePath) }
        let app = try directory.child(id, create: false)
        let installed = !app.exists("retained.zhiapp.json")
        guard installed || includingRetained else { throw NativeAppError(.missing) }
        let data = try app.read(installed ? "app.zhiapp.json" : "retained.zhiapp.json", limit: NativeAppDefinition.maximumBytes)
        let definition = try NativeAppDefinition.decode(data)
        guard definition.id == id else { throw NativeAppError(.invalidDefinition, path: "manifest.id") }
        return NativeAppSnapshot(definition: definition, revision: Self.digest(data),
            hasPrevious: app.exists("previous.zhiapp.json"), isInstalled: installed)
    }

    func install(root: URL, definition: NativeAppDefinition, expected: String?) throws {
        try Task.checkCancellation()
        try definition.validate()
        let directory = try AppDirectory(url: root, create: true)
        let existing: NativeAppSnapshot?
        do { existing = try load(directory: directory, id: definition.id, includingRetained: true) }
        catch let error as NativeAppError where error.code == .missing { existing = nil }
        guard existing?.revision == expected else { throw NativeAppError(.conflict) }
        if let existing {
            guard !existing.isInstalled || definition.manifest.version > existing.definition.manifest.version else { throw NativeAppError(.conflict, path: "manifest.version") }
            guard definition.acceptsStateSchema(of: existing.definition) else { throw NativeAppError(.incompatibleState) }
            guard definition.dataVersion == existing.definition.dataVersion else { throw NativeAppError(.incompatibleState) }
            let app = try directory.child(definition.id, create: false)
            if app.exists("state.json") {
                try definition.validateSavedDraft(NativeAppDraftState.decode(
                    app.read("state.json", limit: NativeAppDefinition.maximumStateBytes)))
            }
        } else {
            guard try directory.names().filter(NativeAppDefinition.validID).count < 64 else { throw NativeAppError(.capacity) }
            if directory.exists(definition.id) {
                guard try directory.child(definition.id, create: false).names().isEmpty else { throw NativeAppError(.conflict) }
            }
        }
        let app = try directory.child(definition.id, create: true)
        if let existing { try app.write(try existing.definition.encoded(), name: "previous.zhiapp.json") }
        try Task.checkCancellation()
        try app.removeFile(Self.scriptReviewFile, missingOK: true)
        try app.write(try definition.encoded(), name: "app.zhiapp.json")
        if !((existing?.isInstalled) ?? true) { try app.removeFile("retained.zhiapp.json") }
        _ = try workspaceIdentity(app: app, create: true)
    }

    func restore(root: URL, id: String, expected: String) throws {
        try Task.checkCancellation()
        let directory = try AppDirectory(url: root, create: false)
        let current = try load(directory: directory, id: id)
        guard current.revision == expected else { throw NativeAppError(.conflict) }
        let app = try directory.child(id, create: false)
        let data = try app.read("previous.zhiapp.json", limit: NativeAppDefinition.maximumBytes)
        let previous = try NativeAppDefinition.decode(data)
        guard previous.id == id, previous.hasSamePersistentSchema(as: current.definition) else { throw NativeAppError(.incompatibleState) }
        guard previous.dataVersion == current.definition.dataVersion else { throw NativeAppError(.incompatibleState) }
        if app.exists("state.json") {
            try previous.validateSavedDraft(NativeAppDraftState.decode(app.read("state.json", limit: NativeAppDefinition.maximumStateBytes)))
        }
        // Leave the recovery copy intact until the restored definition is published.
        try app.removeFile(Self.scriptReviewFile, missingOK: true)
        try app.write(data, name: "app.zhiapp.json")
    }

    func remove(root: URL, id: String, expected: String, keepData: Bool) throws {
        try Task.checkCancellation()
        let directory = try AppDirectory(url: root, create: false)
        let current = try load(directory: directory, id: id, includingRetained: true)
        guard current.revision == expected else { throw NativeAppError(.conflict) }
        let app = try directory.child(id, create: false)
        if keepData {
            try app.removeFile(Self.scriptReviewFile, missingOK: true)
            try app.write(JSONEncoder().encode(NativeAppWorkspaceIdentity(id: UUID(), dataVersion: 1)), name: "workspace.json")
            try app.write(try current.definition.encoded(), name: "retained.zhiapp.json")
            try app.removeFile("app.zhiapp.json", missingOK: true)
            try app.removeFile("previous.zhiapp.json", missingOK: true)
            return
        }
        let tombstone = ".removed-" + UUID().uuidString
        guard renameat(directory.fd, id, directory.fd, tombstone) == 0 else { throw NativeAppError(.storage) }
        try directory.removeTree(tombstone)
        if directory.exists(".recovery") {
            let recovery = try directory.child(".recovery", create: false)
            try recovery.removeFile(id + ".json", missingOK: true)
            if recovery.exists("raw-" + id) { try recovery.removeTree("raw-" + id) }
        }
    }

    func loadState(root: URL, definition: NativeAppDefinition) throws -> [String: NativeAppValue] {
        let directory = try AppDirectory(url: root, create: false)
        let current = try load(directory: directory, id: definition.id)
        guard current.definition.hasSamePersistentSchema(as: definition) else { throw NativeAppError(.incompatibleState) }
        let app = try directory.child(definition.id, create: false)
        guard app.exists("state.json") else { return [:] }
        do {
            let data = try app.read("state.json", limit: NativeAppDefinition.maximumStateBytes)
            let draft = try NativeAppDraftState.decode(data)
            try definition.validateSavedDraft(draft)
            return draft.values
        } catch let error as NativeAppError { throw error }
        catch { throw NativeAppError(.incompatibleState) }
    }

    func saveState(root: URL, definition: NativeAppDefinition, values: [String: NativeAppValue]) throws {
        try Task.checkCancellation()
        try definition.validateSavedState(values)
        let directory = try AppDirectory(url: root, create: false)
        let current = try load(directory: directory, id: definition.id)
        guard current.definition.hasSamePersistentSchema(as: definition) else { throw NativeAppError(.incompatibleState) }
        try current.definition.validateSavedState(values)
        let app = try directory.child(definition.id, create: false)
        let saved = try app.exists("state.json") ? NativeAppDraftState.decode(app.read("state.json", limit: NativeAppDefinition.maximumStateBytes)) : NativeAppDraftState(values: [:])
        let draft = NativeAppDraftState(values: values, editors: saved.editors, boards: saved.boards)
        try current.definition.validateSavedDraft(draft)
        let data = try draft.encoded()
        guard data.count <= NativeAppDefinition.maximumStateBytes else { throw NativeAppError(.tooLarge) }
        try app.write(data, name: "state.json")
    }

    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// Translate filesystem failures at the native application boundary.
final class AppDirectory {
    private let handle: SafeDirectoryHandle
    var fd: Int32 { handle.fd }

    private static func mapped<T>(_ action: () throws -> T) throws -> T {
        do { return try action() }
        catch let error as SafeFileError {
            let code: NativeAppError.Code = switch error {
            case .missing: .missing
            case .unsafePath: .unsafePath
            case .tooLarge: .tooLarge
            case .capacity: .capacity
            case .changed, .exists: .conflict
            case .storage: .storage
            }
            throw NativeAppError(code)
        }
    }
    private init(_ handle: SafeDirectoryHandle) { self.handle = handle }
    convenience init(url: URL, create: Bool) throws {
        try self.init(Self.mapped { try SafeDirectoryHandle(url: url, create: create) })
    }
    func child(_ name: String, create: Bool, exclusive: Bool = false) throws -> AppDirectory {
        try Self.mapped { AppDirectory(try handle.child(name, create: create, exclusive: exclusive)) }
    }
    func exists(_ name: String) -> Bool { handle.exists(name) }
    func names(limit: Int = 512) throws -> [String] { try Self.mapped { try handle.names(limit: limit) } }
    func read(_ name: String, limit: Int) throws -> Data { try Self.mapped { try handle.read(name, limit: limit) } }
    static func read(fd: Int32, limit: Int) throws -> Data { try mapped { try SafeDirectoryHandle.read(fd: fd, limit: limit) } }
    func write(_ data: Data, name: String) throws { try Self.mapped { try handle.write(data, name: name) } }
    func checkRegular(_ name: String, missingOK: Bool = true, limit: Int = 64 * 1024 * 1024) throws {
        try Self.mapped { try handle.checkRegular(name, missingOK: missingOK, limit: limit) }
    }
    func kernelURL() throws -> URL { try Self.mapped { try handle.kernelURL() } }
    func verifyIdentity(at url: URL) throws { try Self.mapped { try handle.verifyIdentity(at: url) } }
    func removeFile(_ name: String, missingOK: Bool = false) throws { try Self.mapped { try handle.removeFile(name, missingOK: missingOK) } }
    func removeTree(_ name: String, depth: Int = 0) throws { try Self.mapped { try handle.removeTree(name, depth: depth) } }
}
