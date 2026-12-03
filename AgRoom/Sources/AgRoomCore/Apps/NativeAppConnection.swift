import Foundation
import Darwin

/// Active windows retain their installation actor. The registry never retains a space service.
final class NativeAppDiskRegistry: @unchecked Sendable {
    private struct Key: Hashable { let directory: String; let space: AppSpace; let appID: String }
    private final class Entry {
        weak var disk: NativeAppDisk?
        init(_ disk: NativeAppDisk) { self.disk = disk }
    }
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    func instance(root: URL, space: AppSpace, appID: String) -> NativeAppDisk {
        let key = Key(directory: ResourceMaintenance.directoryKey(root), space: space, appID: appID)
        return lock.withLock {
            if let disk = entries[key]?.disk { return disk }
            entries = entries.filter { $0.value.disk != nil }
            let disk = NativeAppDisk()
            entries[key] = Entry(disk)
            return disk
        }
    }

    func instances(for directory: String) -> [NativeAppDisk] {
        lock.withLock { entries.compactMap { $0.key.directory == directory ? $0.value.disk : nil } }
    }
}

/// Directory-relative stamps catch external changes to the installation, definition or database.
struct NativeAppConnection {
    enum Stamp: Equatable {
        case definition(FileIdentityStamp)
        case database(FileIdentityStamp.Identity)
    }
    let installation: UUID
    let database: NativeAppDatabase
    let leases: [ResourceMaintenance.Lease]
    let stamps: [Stamp]

    static func stamps(_ app: AppDirectory) throws -> [Stamp] {
        try ["app.zhiapp.json", "workspace.json", "data.sqlite"].map { name in
            var info = stat()
            guard fstatat(app.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  let stamp = try? FileIdentityStamp(info) else { throw NativeAppError(.unsafePath) }
            return name == "data.sqlite" ? .database(stamp.identity) : .definition(stamp)
        }
    }
}

extension NativeAppDisk {
    func maintain<T: Sendable>(root: URL, id: String,
                               _ operation: @Sendable (isolated NativeAppDisk) throws -> T) throws -> T {
        closeDatabase()
        let rootKey = ResourceMaintenance.directoryKey(root)
        return try ResourceMaintenance.withAccess(rootKey) {
            let lease = try ResourceMaintenance.Lease(key: rootKey + "/" + id, exclusive: true)
            defer { withExtendedLifetime(lease) {} }
            return try operation(self)
        }
    }

    func database(for workspace: NativeAppWorkspace) throws -> NativeAppDatabase {
        try Task.checkCancellation()
        if let cached = cachedConnection, cached.installation == workspace.identity {
            let app = cached.database.app
            try app.verifyIdentity(at: workspace.root.appendingPathComponent(workspace.appID))
            for name in ["data.sqlite-wal", "data.sqlite-shm", "data.sqlite-journal"] {
                try app.checkRegular(name, limit: Int.max)
            }
            if !app.exists("retained.zhiapp.json"), try NativeAppConnection.stamps(app) == cached.stamps {
                scheduleRelease()
                return cached.database
            }
        }
        closeDatabase()
        let key = ResourceMaintenance.directoryKey(workspace.root)
        let leases = try [key, key + "/" + workspace.appID].compactMap {
            ResourceMaintenance.owned.contains($0) ? nil : try ResourceMaintenance.Lease(key: $0, exclusive: false)
        }
        let app = try appDirectory(workspace)
        let database = try NativeAppDatabase(app: app)
        cachedConnection = try .init(installation: workspace.identity, database: database, leases: leases,
                                     stamps: NativeAppConnection.stamps(app))
        scheduleRelease()
        return database
    }

    private func scheduleRelease() {
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            await self?.closeDatabase()
        }
    }
}
