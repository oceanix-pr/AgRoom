import Foundation
import GRDB

public struct NativeAppFileImport: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let data: Data
    public init(id: UUID = UUID(), name: String, data: Data) {
        self.id = id; self.name = name; self.data = data
    }
}

extension NativeAppWorkspace {
    public func makeImportFilesCommand(space: AppSpace, files: [NativeAppFileImport]) throws -> (DispatcherEngine, ToolCallRaw) {
        try NativeAppDisk.validateImports(files)
        let summary = files.map { ["id": $0.id.uuidString, "name": $0.name, "bytes": String($0.data.count), "sha256": NativeAppDisk.digest($0.data)] }
        let arguments = ["files": String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)]
        return try command(space: space, name: "nativeapp_files_import", arguments: arguments) {
            try await nativeAppStorageOperation(maintenanceKey: root.path) {
                try await disk.importFiles(self, files: files)
            }
            return "Imported \(files.count) app files."
        }
    }

    /// UI supplies an explicitly selected directory. The token and URL stay in its fixed-space runtime.
    public static func validateSelectedDirectory(_ url: URL, space: AppSpace) throws {
        let areas = FileAreaService()
        let forbidden = ScriptSandbox.privateRoots(space: space) + AppSpace.allCases.filter { $0 != space }.flatMap {
            areas.defaultWriteRoots(for: $0) + [areas.defaultChatRoot(for: $0)]
        }
        guard url.isFileURL, WorkspaceRegistry.isAcceptableWorkspaceRoot(url), ScriptSandbox.permitsProjectRoot(url),
              !forbidden.contains(where: { FileAreaService.isInside(url, root: $0) || FileAreaService.isInside($0, root: url) }) else {
            throw NativeAppError(.unsafePath)
        }
        _ = try AppDirectory(url: url, create: false)
    }
}

extension NativeAppDisk {
    static func validateImports(_ files: [NativeAppFileImport]) throws {
        guard !files.isEmpty, files.count <= 32, Set(files.map(\.id)).count == files.count,
              files.allSatisfy({ validFileName($0.name) && $0.data.count <= NativeAppWorkspace.maximumFileBytes }),
              files.reduce(0, { $0 + $1.data.count }) <= 32 * 1024 * 1024 else { throw NativeAppError(.tooLarge) }
    }

    func importFiles(_ workspace: NativeAppWorkspace, files imports: [NativeAppFileImport]) throws {
        try Self.validateImports(imports)
        let app = try appDirectory(workspace)
        let database = try NativeAppDatabase(app: app)
        try reconcileFiles(app: app, database: database)
        let files = try app.child("files", create: true)
        for file in imports {
            guard !files.exists(file.id.uuidString.lowercased()) else { throw NativeAppError(.conflict) }
        }
        let bytes = imports.reduce(0, { $0 + $1.data.count })
        try database.queue.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM files") ?? 0 <= NativeAppWorkspace.maximumFiles - imports.count,
                  try Int.fetchOne(db, sql: "SELECT coalesce(sum(byteCount), 0) FROM files") ?? 0 <= NativeAppWorkspace.maximumTotalFileBytes - bytes else {
                throw NativeAppError(.capacity)
            }
            for file in imports {
                try Task.checkCancellation()
                try files.write(file.data, name: file.id.uuidString.lowercased())
                try db.execute(sql: "INSERT INTO files(id,name,byteCount,sha256,recordID,createdAt) VALUES (?,?,?,?,NULL,?)",
                    arguments: [file.id.uuidString, file.name, file.data.count, Self.digest(file.data), Date().timeIntervalSince1970])
            }
        }
    }
}

extension NativeAppWorkspace {
    public func makeExportFileCommand(space: AppSpace, data: Data, destination: URL) async throws -> (DispatcherEngine, ToolCallRaw) {
        guard destination.isFileURL, data.count <= Self.maximumFileBytes,
              NativeAppDisk.validFileName(destination.lastPathComponent) else { throw NativeAppError(.unsafePath) }
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let previous = try await disk.exportRevision(destination, workspace: self)
        return try command(space: space, name: "nativeapp_file_export",
            arguments: ["name": destination.lastPathComponent, "bytes": String(data.count), "sha256": NativeAppDisk.digest(data), "previous": previous]) {
                let access = destination.startAccessingSecurityScopedResource()
                defer { if access { destination.stopAccessingSecurityScopedResource() } }
                try await nativeAppStorageOperation(maintenanceKey: root.path) {
                    try await disk.exportFile(self, data: data, destination: destination, previous: previous)
                }
                return "Exported app file."
            }
    }
}

extension NativeAppDisk {
    func exportRevision(_ destination: URL, workspace: NativeAppWorkspace) throws -> String {
        var forbidden = ScriptSandbox.privateRoots(space: workspace.space) + [PythonRuntimeManager.shared.supportRoot, workspace.root]
        let spaceFolder = workspace.root.deletingLastPathComponent()
        if spaceFolder.lastPathComponent == workspace.space.rawValue {
            let other: AppSpace = workspace.space == .personal ? .work : .personal
            forbidden.append(spaceFolder.deletingLastPathComponent().appendingPathComponent(other.rawValue))
        }
        guard !forbidden.contains(where: { FileAreaService.isInside(destination, root: $0) }) else { throw NativeAppError(.unsafePath) }
        let directory = try AppDirectory(url: destination.deletingLastPathComponent(), create: false)
        if !directory.exists(destination.lastPathComponent) { return "new" }
        return Self.digest(try directory.read(destination.lastPathComponent, limit: NativeAppWorkspace.maximumFileBytes))
    }

    func exportFile(_ workspace: NativeAppWorkspace, data: Data, destination: URL, previous: String) throws {
        _ = try appDirectory(workspace)
        guard try exportRevision(destination, workspace: workspace) == previous else { throw NativeAppError(.conflict) }
        try Task.checkCancellation()
        try AppDirectory(url: destination.deletingLastPathComponent(), create: false).write(data, name: destination.lastPathComponent)
    }
}
