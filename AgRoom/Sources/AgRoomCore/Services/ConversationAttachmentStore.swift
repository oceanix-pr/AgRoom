import Darwin
import Foundation
import GRDB

/// A single space's archive and disposable run directories. No workspace gains a new write root.
public struct ConversationAttachmentStore: Sendable {
    let space: AppSpace
    let archive: URL
    let audio: URL
    var staging: URL { archive.deletingLastPathComponent().appendingPathComponent("staged-attachments", isDirectory: true) }

    public init(space: AppSpace) {
        self.space = space
        archive = AttachmentService.attachmentsDirectory(space: space.rawValue)
        audio = AttachmentService.meetMemoDirectory
    }
    init(archive: URL, audio: URL, space: AppSpace = .personal) { self.archive = archive; self.audio = audio; self.space = space }
    func directory(_ id: UUID) -> URL { staging.appendingPathComponent(id.uuidString, isDirectory: true) }

    public func stage(_ files: [URL], runID: UUID, workspace: FileAreaService) throws -> [String: String] {
        guard workspace.scopedRoots != nil else { throw SafeFileError.unsafePath }
        let external = Set(files).filter { (try? workspace.resolveManaged($0.path)) == nil }
        guard !external.isEmpty else { return [:] }
        guard external.count <= 100_000 else { throw SafeFileError.capacity }
        let parent = try SafeDirectoryHandle(url: staging, create: true)
        let target = try parent.child(runID.uuidString, create: true, exclusive: true)
        var finished = false
        defer { if !finished { try? parent.removeTree(runID.uuidString, entryLimit: 100_000) } }
        var replacements: [String: String] = [:]
        for file in external {
            try Task.checkCancellation()
            // History/backup metadata cannot authorize another space or an arbitrary host path.
            let source = file.deletingLastPathComponent().standardizedFileURL
            guard source.path == archive.standardizedFileURL.path ||
                    (source.path == audio.standardizedFileURL.path && AttachmentService.isAudio(url: file)) else {
                throw SafeFileError.unsafePath
            }
            let folder = try SafeDirectoryHandle(url: source, create: false)
            let name = UUID().uuidString + (file.pathExtension.isEmpty ? "" : "." + file.pathExtension)
            try folder.copyFile(file.lastPathComponent, to: target, as: name, limit: AttachmentService.maximumFileBytes)
            replacements[file.path] = directory(runID).appendingPathComponent(name).path
        }
        try target.verifyIdentity(at: directory(runID))
        finished = true
        return replacements
    }

    /// Both App and Daemon derive this path from their own bound space and trusted run identity.
    func mounting(runID: UUID, on service: FileAreaService) throws -> FileAreaService {
        let root = directory(runID)
        do {
            let handle = try SafeDirectoryHandle(url: root, create: false)
            return try service.readingAttachments(in: handle)
        } catch SafeFileError.missing { return service }
    }

    public func readImage(path: String, runID: UUID, workspace: FileAreaService, byteLimit: Int) throws -> EngineImage {
        let files = try mounting(runID: runID, on: workspace)
        return try ConversationImage.read(path: path, files: files, byteLimit: byteLimit)
    }

    public func discard(runID: UUID) {
        do {
            let root = try SafeDirectoryHandle(url: staging, create: false)
            guard root.exists(runID.uuidString) else { return }
            try root.removeTree(runID.uuidString, entryLimit: 100_000)
        } catch SafeFileError.missing {} catch { HubLogger.shared.warning("Run attachment cleanup deferred") }
    }

    private func oldRunIDs(before cutoff: Date) throws -> Set<UUID> {
        do {
            let root = try SafeDirectoryHandle(url: staging, create: false)
            return Set(try root.names(limit: 100_000).compactMap { name in
                guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
                var info = stat()
                guard fstatat(root.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_mtimespec.tv_sec < Int(cutoff.timeIntervalSince1970) else { return nil }
                return id
            })
        } catch SafeFileError.missing { return [] }
    }

    // Only names issued by AttachmentService qualify. An arbitrary file placed in the
    // archive, a symlink, and a file hard-linked outside the archive are never deleted.
    private static let managedStem = try! NSRegularExpression(
        pattern: #"generated-[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}|[0-9]{14}(?:-[0-9]+)?"#)
    private func managedStem(_ name: String) -> String? {
        let stem = (name as NSString).deletingPathExtension
        let range = NSRange(stem.startIndex..., in: stem)
        guard let match = Self.managedStem.firstMatch(in: stem, range: range), match.range == range,
              !stem.hasPrefix("generated-") || name == stem + ".png" else { return nil }
        return stem
    }
    private static func isOldFile(_ folder: SafeDirectoryHandle, _ name: String, before cutoff: Date) -> Bool {
        var info = stat()
        guard fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { return false }
        return max(info.st_mtimespec.tv_sec, info.st_ctimespec.tv_sec) < Int(cutoff.timeIntervalSince1970)
    }

    /// A public caller supplies only a scope. Its database and the archive must have the same owner.
    public func prune(in scope: SpaceScope, handoffs: DaemonHandoffStore, workspaces: [URL],
                      activeRuns: Set<UUID>, archiveIdle: Bool, whileStable: @escaping @Sendable () -> Bool) async throws {
        guard let sessions = await MainActor.run(body: {
            scope.space == space && scope.isCurrent ? scope.makeSessionService() : nil
        }) else { return }
        try await prune(sessions: sessions, handoffs: handoffs, workspaces: workspaces, activeRuns: activeRuns,
                        archiveIdle: archiveIdle, whileStable: whileStable)
    }

    func prune(sessions: SessionService, handoffs: DaemonHandoffStore, workspaces: [URL],
               activeRuns: Set<UUID> = [], archiveIdle: Bool = true, before cutoff: Date = Date().addingTimeInterval(-86_400),
               whileStable: @escaping @Sendable () -> Bool) async throws {
        @Sendable func daemonRuns() -> Set<UUID>? {
            let state = handoffs.ownershipSnapshot()
            guard !state.hasUnattributedQuarantine, !state.unattributedSpaces.contains(space),
                  state.ambiguousRunIDsBySpace[space, default: []].isEmpty else { return nil }
            let held = handoffs.records(in: space).map(\.record).filter { $0.state != .completed }
            let owners = Set(held.map(\.sessionId))
            guard state.blockedSessionIdsBySpace[space, default: []].isSubset(of: owners),
                  state.recoverySessionIds[space, default: []].isSubset(of: owners) else { return nil }
            return Set(held.flatMap { [$0.id, $0.settings.taskAuthorization?.runID].compactMap { $0 } })
        }
        guard whileStable(), let daemon = daemonRuns() else { return }
        for url in workspaces where whileStable() { Self.removeEmptyLegacyDirectory(in: url) }
        let folder: SafeDirectoryHandle?
        do { folder = try SafeDirectoryHandle(url: archive, create: false) } catch SafeFileError.missing { folder = nil }
        let names = !archiveIdle || !activeRuns.isEmpty || !daemon.isEmpty ? [] : try folder.map { dir in try dir.names(limit: 100_000).filter {
            managedStem($0) != nil && Self.isOldFile(dir, $0, before: cutoff)
        } } ?? []
        let oldRuns = try oldRunIDs(before: cutoff)
        guard !names.isEmpty || !oldRuns.isEmpty else { return }
        // Reopen the archive inside the transaction. No mutable descriptor crosses executors.
        try await sessions.databaseQueue.maintenanceWrite { db in
            guard whileStable() else { return }
            if try db.tableExists("chat_message_quarantine"),
               try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM chat_message_quarantine)") == true { return }

            struct Card: Hashable { let session: String; let message: UUID }
            let decoder = JSONDecoder()
            let cards = try Row.fetchCursor(db, sql: """
                SELECT id,pendingConfirmationJSON,pendingQuestionJSON FROM chat_sessions
                WHERE length(pendingConfirmationJSON)>0 OR length(pendingQuestionJSON)>0
                """)
            var pending = Set<Card>()
            while let row = try cards.next() {
                let session: String = row["id"]
                if let value: String = row["pendingConfirmationJSON"], !value.isEmpty {
                    let card = try decoder.decode(PendingConfirmationSnapshot.self, from: Data(value.utf8))
                    pending.insert(.init(session: session, message: card.messageId))
                }
                if let value: String = row["pendingQuestionJSON"], !value.isEmpty {
                    let card = try decoder.decode(PendingQuestionSnapshot.self, from: Data(value.utf8))
                    pending.insert(.init(session: session, message: card.messageId))
                }
            }
            var referenced = Set<String>(), protectedRuns = Set<UUID>(), unknownOwner = false, unfinished = false
            func protect(_ id: UUID?) {
                if let id { protectedRuns.insert(id) } else { unknownOwner = true }
            }
            func record(_ status: TaskRunStatus?, _ id: UUID?) {
                guard let status, !status.isTerminal || status == .recoveryRequired else { return }
                unfinished = true
                // A crashed process leaves a .running message behind. The foreground
                // registry, daemon record and OS read lease identify actual owners.
                if status != .running { protect(id) }
            }
            func inspect(_ message: ChatMessage, session: String) {
                if pending.remove(.init(session: session, message: message.id)) != nil { protect(message.taskRun?.id) }
                record(message.runStatus, message.taskRun?.id)
                for variant in message.variations ?? [] { record(variant.runStatus, variant.taskRun?.id) }
                for item in message.allAttachments {
                    if let stem = managedStem((item.path as NSString).lastPathComponent) { referenced.insert(stem) }
                }
            }
            // Stream one payload at a time. Include inactive answer variants, text/tool
            // references and older unsplit sessions. Unreadable evidence defers the sweep.
            let rows = try Row.fetchCursor(db, sql: """
                SELECT 0 AS legacy,sessionId,payload FROM chat_messages
                UNION ALL SELECT 1,id,messagesJSON FROM chat_sessions WHERE messagesJSON != '[]'
                """)
            while let row = try rows.next() {
                guard whileStable() else { return }
                let text: String = row["payload"], legacy: Bool = row["legacy"], session: String = row["sessionId"]
                let data = Data(text.utf8)
                if legacy { for message in try decoder.decode([ChatMessage].self, from: data) { inspect(message, session: session) } }
                else { inspect(try decoder.decode(ChatMessage.self, from: data), session: session) }
                if !names.isEmpty {
                    let textRange = NSRange(text.startIndex..., in: text)
                    Self.managedStem.enumerateMatches(in: text, range: textRange) { match, _, _ in
                        if let match, let range = Range(match.range, in: text) { referenced.insert(String(text[range])) }
                    }
                }
            }
            guard pending.isEmpty, !unknownOwner, whileStable(), let latest = daemonRuns() else { return }
            protectedRuns.formUnion(activeRuns.union(daemon).union(latest))
            for run in oldRuns.subtracting(protectedRuns) {
                guard whileStable() else { return }
                let url = directory(run)
                do {
                    let handle = try SafeDirectoryHandle(url: url, create: false)
                    // The kernel releases a dead process's shared directory lease.
                    // Even another App process reading this run vetoes removal.
                    guard flock(handle.fd, LOCK_EX | LOCK_NB) == 0 else { unfinished = true; continue }
                    try handle.verifyIdentity(at: url)
                    withExtendedLifetime(handle) { discard(runID: run) }
                } catch SafeFileError.missing {}
            }
            guard !unfinished, protectedRuns.isEmpty, !names.isEmpty else { return }
            let current = try SafeDirectoryHandle(url: archive, create: false)
            for name in names {
                guard whileStable() else { return }
                guard let stem = managedStem(name), !referenced.contains(stem),
                      Self.isOldFile(current, name, before: cutoff) else { continue }
                try current.removeFile(name, missingOK: true)
            }
        }
    }

    /// Only an empty legacy directory is removed. User/project files are never enumerated or unlinked.
    public static func removeEmptyLegacyDirectory(in workspace: URL) {
        guard let root = try? SafeDirectoryHandle(url: workspace, create: false) else { return }
        _ = unlinkat(root.fd, ".agroom-attachments", AT_REMOVEDIR)
    }
}
