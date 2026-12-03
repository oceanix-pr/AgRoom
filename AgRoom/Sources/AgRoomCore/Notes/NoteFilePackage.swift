import Foundation
import GRDB

/// File-backed preview. A collection inventory never loads the library's media into memory.
public struct NoteFilePackage: Sendable, Identifiable {
    public struct Media: Codable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let bytes: Int
        public let sha256: String
        public var file: URL
    }
    public var id: UUID { note.id }
    public var note: WorkNote
    public let media: [Media]
    public var sourceIdentity: String?
    public var visual: Visual?
    public struct Visual: Sendable {
        public let mediaID: UUID
        public let name: String
        public let source: String
        public let sourceRemoved: Bool
        public let frames: [Frame]
    }
    public struct Frame: Sendable {
        public let id: UUID
        public let seconds: Double
        public let bytes: Int
        public let sha256: String
        public let file: URL
    }
    public init(note: WorkNote, media: [Media], sourceIdentity: String? = nil, visual: Visual? = nil) {
        self.note = note; self.media = media; self.sourceIdentity = sourceIdentity; self.visual = visual
    }
    struct Index: Codable { let format: String; let note: WorkNote; let media: [IndexMedia]; var visual: IndexVisual? }
    struct IndexMedia: Codable { let id: UUID; let name: String; let bytes: Int; let sha256: String }
    struct IndexVisual: Codable {
        let mediaID: UUID; let name: String; let source: String; let sourceRemoved: Bool
        let frames: [IndexFrame]
    }
    struct IndexFrame: Codable { let id: UUID; let seconds: Double; let bytes: Int; let sha256: String }
    var visualIndex: IndexVisual? {
        visual.map { .init(mediaID: $0.mediaID,name: $0.name,source: $0.source,sourceRemoved: $0.sourceRemoved,frames: $0.frames.map { .init(id: $0.id,seconds: $0.seconds,bytes: $0.bytes,sha256: $0.sha256) }) }
    }
    public static func read(_ directory: URL) async throws -> Self {
        try NoteCaptureRecovery.regularDirectory(directory)
        let index = try JSONDecoder().decode(Index.self, from: NoteCaptureRecovery.read(directory.appendingPathComponent("note.json"), maximum: 8 * 1024 * 1024))
        guard index.format == "agroom-note-v1", index.media.count <= 10_000, Set(index.media.map(\.id)).count == index.media.count else { throw NoteStoreError.invalidContent }
        var files: [Media] = []
        for item in index.media {
            try Task.checkCancellation()
            guard !item.name.isEmpty, item.name == URL(fileURLWithPath: item.name).lastPathComponent, item.bytes > 0, item.bytes <= NoteStore.maximumFileBytes else { throw NoteStoreError.invalidContent }
            let file = directory.appendingPathComponent(item.id.uuidString + ".bin")
            guard try NoteMediaFileStamp.read(file).bytes == item.bytes, try await NoteStore.digest(file) == item.sha256 else { throw NoteStoreError.invalidContent }
            files.append(.init(id: item.id, name: item.name, bytes: item.bytes, sha256: item.sha256, file: file))
        }
        let visual = try await readVisual(index.visual,in: directory)
        if let visual {
            guard index.note.visualMediaID == visual.mediaID, visual.sourceRemoved != files.contains(where: { $0.id == visual.mediaID }) else { throw NoteStoreError.invalidContent }
        }
        return .init(note: index.note, media: files, visual: visual)
    }
    static func readVisual(_ index: IndexVisual?, in directory: URL) async throws -> Visual? {
        guard let index else { return nil }
        guard !index.name.isEmpty, index.name == URL(fileURLWithPath: index.name).lastPathComponent,
              index.source.count <= 256, !index.frames.isEmpty, index.frames.count <= 1024,
              Set(index.frames.map(\.id)).count == index.frames.count else { throw NoteStoreError.invalidContent }
        var frames: [Frame] = [], bytes = 0
        for frame in index.frames {
            try Task.checkCancellation()
            guard frame.seconds.isFinite, frame.seconds >= 0, frame.seconds <= 28_800, (1...2 * 1024 * 1024).contains(frame.bytes) else { throw NoteStoreError.invalidContent }
            bytes += frame.bytes; guard bytes <= 96 * 1024 * 1024 else { throw NoteStoreError.tooLarge }
            let file = directory.appendingPathComponent("frames").appendingPathComponent(frame.id.uuidString + ".jpg")
            try NoteCaptureRecovery.regularDirectory(file.deletingLastPathComponent())
            guard try NoteMediaFileStamp.read(file).bytes == frame.bytes, try await NoteStore.digest(file) == frame.sha256 else { throw NoteStoreError.invalidContent }
            frames.append(.init(id: frame.id,seconds: frame.seconds,bytes: frame.bytes,sha256: frame.sha256,file: file))
        }
        return .init(mediaID: index.mediaID,name: index.name,source: index.source,sourceRemoved: index.sourceRemoved,frames: frames)
    }
    public func write(to destination: URL) async throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw NoteStoreError.conflict }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".note-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        let index = Index(format: "agroom-note-v1", note: note, media: media.map { .init(id: $0.id,name: $0.name,bytes: $0.bytes,sha256: $0.sha256) },visual: visualIndex)
        try JSONEncoder().encode(index).write(to: staging.appendingPathComponent("note.json"), options: .atomic)
        for file in media {
            try Task.checkCancellation()
            try await NoteFileTransfer.copy(file.file, to: staging.appendingPathComponent(file.id.uuidString + ".bin"), expectedDigest: file.sha256)
        }
        if let visual {
            let folder = staging.appendingPathComponent("frames")
            try FileManager.default.createDirectory(at: folder,withIntermediateDirectories: false,attributes: [.posixPermissions:0o700])
            for frame in visual.frames {
                try await NoteFileTransfer.copy(frame.file,to: folder.appendingPathComponent(frame.id.uuidString + ".jpg"),expectedDigest: frame.sha256)
            }
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: staging, to: destination)
    }
}

public enum NoteFileTransfer {
    public static func copy(_ source: URL, to destination: URL, expectedDigest: String? = nil) async throws {
        try await NoteStore.copyMediaFile(source,to: destination,expectedDigest: expectedDigest)
    }
}

extension NoteLegacyImporter {
    public static func inventory(directory: URL) throws -> [URL] {
        try NoteCaptureRecovery.regularDirectory(directory)
        var entries: [URL] = [], inspected = 0
        func scan(_ root: URL, depth: Int) throws {
            guard depth <= 8 else { return }
            for child in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey,.isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
                try Task.checkCancellation(); inspected += 1
                guard inspected <= 200_000 else { throw NoteStoreError.tooLarge }
                let values = try child.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                if child.lastPathComponent.range(of: #"^\d{12}(\d{2})?(-[1-9]\d*)?$"#, options: .regularExpression) != nil { entries.append(child) }
                else if !["WhisperModel", "DiarizationModel", "Voiceprints", "Dictionary"].contains(child.lastPathComponent) { try scan(child, depth: depth + 1) }
            }
        }
        try scan(directory, depth: 0)
        return entries.sorted { $0.path < $1.path }
    }
    public static func previewFiles(directory: URL, plaintext: Bool = false) async throws -> NoteFilePackage {
        let (package, name) = try await Task.detached { try contents(directory: directory, allowLegacyKeychain: !plaintext, plaintext: plaintext, includeMedia: false) }.value
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).sorted { $0.path < $1.path }
        guard children.count <= 10_000 else { throw NoteStoreError.tooLarge }
        var media: [NoteFilePackage.Media] = [], fingerprints: [String] = []
        for child in children {
            try Task.checkCancellation()
            let values = try child.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize != 0 else { continue }
            let stamp = try NoteMediaFileStamp.read(child)
            fingerprints.append("\(child.lastPathComponent):\(stamp.bytes):\(stamp.modifiedSeconds):\(stamp.modifiedNanos)")
            if isMedia(child) {
                media.append(.init(id: NoteMedia.importID(child.lastPathComponent), name: child.lastPathComponent, bytes: stamp.bytes, sha256: try await NoteStore.digest(child), file: child))
            }
        }
        let videos = media.filter { ["mp4","mov","m4v"].contains($0.file.pathExtension.lowercased()) }
        let video = videos.first { $0.file.deletingPathExtension().lastPathComponent.hasSuffix("_video") } ?? (videos.count == 1 ? videos.first : nil)
        let visual = try await legacyFrames(in: directory, video: video)
        if let visual { fingerprints += visual.frames.map { $0.file.lastPathComponent + ":" + $0.sha256 } }
        let history = directory.appendingPathComponent("summary-history")
        if FileManager.default.fileExists(atPath: history.path) {
            try NoteCaptureRecovery.regularDirectory(history)
            for file in try FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where file.pathExtension == "json" {
                fingerprints.append(file.lastPathComponent + ":" + (try await NoteStore.digest(file)))
            }
        }
        let identity = NoteMediaTranscriber.sourceHash(Data((directory.standardizedFileURL.path + fingerprints.joined(separator: "\n")).utf8))
        var note = package.note
        bindRecording(to: &note, name: name, media: media.map { ($0.id, $0.name) })
        note.visualMediaID = visual?.mediaID ?? video?.id
        return .init(note: note, media: media, sourceIdentity: identity, visual: visual)
    }

    private static func legacyFrames(in directory: URL, video: NoteFilePackage.Media?) async throws -> NoteFilePackage.Visual? {
        let folder = directory.appendingPathComponent("frames")
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        try NoteCaptureRecovery.regularDirectory(folder)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "jpg" && $0.lastPathComponent.hasPrefix("kf_") }
        guard !files.isEmpty else { return nil }
        guard files.count <= 1024 else { throw NoteStoreError.tooLarge }
        var frames: [NoteFilePackage.Frame] = [], total = 0
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try Task.checkCancellation()
            guard let match = file.lastPathComponent.wholeMatch(of: #/kf_[0-9]{4}_([0-9]+\.[0-9]{3})s\.jpg/#),
                  let seconds = Double(match.1), (0...28_800).contains(seconds) else { throw NoteStoreError.invalidContent }
            let bytes = try NoteMediaFileStamp.read(file).bytes
            guard (1...2 * 1024 * 1024).contains(bytes) else { throw NoteStoreError.invalidContent }
            total += bytes
            guard total <= 96 * 1024 * 1024 else { throw NoteStoreError.tooLarge }
            frames.append(.init(id: NoteMedia.importID(file.lastPathComponent), seconds: seconds, bytes: bytes, sha256: try await NoteStore.digest(file), file: file))
        }
        return .init(mediaID: video?.id ?? NoteMedia.importID("frames/"), name: video?.name ?? "video.mp4",
                     source: "memozia-frames", sourceRemoved: video == nil, frames: frames)
    }
}

extension NoteStore {
    /// Stage bytes before publishing the standalone meeting. Retrying a partially
    /// imported batch reuses the verified source within this space.
    public func importRecording(from file: URL) async throws -> WorkNote {
        let name = file.lastPathComponent
        guard NoteMedia.isRecording(name) else { throw NoteStoreError.invalidContent }
        let stamp = try NoteMediaFileStamp.read(file)
        guard stamp.bytes > 0, stamp.bytes <= Self.maximumFileBytes else { throw NoteStoreError.tooLarge }
        let digest = try await Self.digest(file)
        let title = file.deletingPathExtension().lastPathComponent
        let media = NoteFilePackage.Media(id: NoteMedia.importID(name), name: name, bytes: stamp.bytes, sha256: digest, file: file)
        let identity = "recording:" + NoteMediaTranscriber.sourceHash(Data((digest + "/" + name).utf8))
        return try await importFiles(.init(note: WorkNote(title: title, entryType: NoteMedia.isVideo(media.name) ? .video : .audio),
                                           media: [media], sourceIdentity: identity))
    }

    public func filePackage(id: UUID, in directory: URL) async throws -> NoteFilePackage {
        guard let note = try await get(id: id) else { throw NoteStoreError.missing }
        var files: [NoteFilePackage.Media] = []
        for item in try await media(noteID: id) {
            let url = directory.appendingPathComponent(item.id.uuidString + ".bin")
            try await writeMedia(noteID: id, id: item.id, to: url)
            files.append(.init(id: item.id, name: item.name, bytes: item.byteCount, sha256: try await Self.digest(url), file: url))
        }
        var visual: NoteFilePackage.Visual?
        if let mediaID = note.visualMediaID {
            let metadata: (String,Bool,String)? = try await queue.read { db in
                guard let row = try Row.fetchOne(db,sql: "SELECT name,sourceRemoved FROM note_media WHERE id = ? AND noteID = ? AND isReady = 1",arguments: [mediaID.uuidString,id.uuidString]),
                      let source = try String.fetchOne(db,sql: "SELECT source FROM note_visual_frames WHERE mediaID = ? LIMIT 1",arguments: [mediaID.uuidString]) else { return nil }
                return (row["name"],row["sourceRemoved"],source)
            }
            if let metadata {
                var frames: [NoteFilePackage.Frame] = []
                for frame in try await visualFrames(mediaID: mediaID,source: metadata.2) {
                    try Task.checkCancellation()
                    let frameID = UUID(), file = directory.appendingPathComponent(frameID.uuidString + ".jpg")
                    try frame.jpeg.write(to: file,options: .withoutOverwriting)
                    frames.append(.init(id: frameID,seconds: frame.seconds,bytes: frame.jpeg.count,sha256: NoteMediaTranscriber.sourceHash(frame.jpeg),file: file))
                }
                visual = .init(mediaID: mediaID,name: metadata.0,source: metadata.2,sourceRemoved: metadata.1,frames: frames)
            }
        }
        guard try await get(id: id) == note else { throw NoteStoreError.conflict }
        return .init(note: note, media: files, visual: visual)
    }
    public func importedNote(source: String) async throws -> WorkNote? {
        let id = try await queue.read { db in try String.fetchOne(db, sql: "SELECT noteID FROM note_import_origins WHERE source = ?", arguments: [source]) }
        guard let id = id.flatMap(UUID.init(uuidString:)) else { return nil }
        return try await get(id: id)
    }
    public func importFiles(_ package: NoteFilePackage) async throws -> WorkNote {
        try package.note.languages?.validate()
        guard package.media.count <= 10_000, Set(package.media.map(\.id)).count == package.media.count else { throw NoteStoreError.invalidContent }
        let snapshot = NoteFilePackage.Index(format: "agroom-note-v1",note: package.note,media: package.media.map { .init(id: $0.id,name: $0.name,bytes: $0.bytes,sha256: $0.sha256) },visual: package.visualIndex)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let source = try package.sourceIdentity ?? "package:" + NoteMediaTranscriber.sourceHash(encoder.encode(snapshot))
        let (saved, published): (WorkNote, Bool) = try await queue.maintenanceWrite { db in
            if let identity = package.sourceIdentity,
               let data = try Data.fetchOne(db, sql: "SELECT n.contents FROM notes n JOIN note_import_origins o ON o.noteID = n.id WHERE o.source = ?", arguments: [identity]) {
                return (try cipher.decode(WorkNote.self, from: data, table: "notes"), true)
            }
            if let data = try Data.fetchOne(db, sql: "SELECT n.contents FROM notes n JOIN note_import_staging s ON s.noteID = n.id WHERE s.source = ?", arguments: [source]) {
                return (try cipher.decode(WorkNote.self, from: data, table: "notes"), false)
            }
            var note = package.note
            note.id = UUID(); note.revision = 1; note.versionToken = UUID(); note.visualMediaID = nil
            for index in note.todos.indices { note.todos[index].reminderID = nil }
            guard !note.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, note.todos.count <= 1000, note.summaries.count <= 100,
                  try JSONEncoder().encode(note).count <= Self.maximumContentBytes else { throw NoteStoreError.invalidContent }
            try db.execute(sql: "INSERT INTO notes (id,revision,title,searchText,archived,pinned,updatedAt,contents) VALUES (?,?,?,?,?,?,?,?)", arguments: [note.id.uuidString,note.revision,cipher.enabled ? "" : note.title,cipher.enabled ? "" : note.searchText,note.archived,note.pinned,note.updatedAt,try cipher.encode(note,table: "notes")])
            try db.execute(sql: "INSERT INTO note_import_staging (source,noteID) VALUES (?,?)", arguments: [source,note.id.uuidString])
            return (note, false)
        }
        if published { return saved }
        var mediaMap: [UUID:UUID] = [:]
        let destinationIDs = Set(package.media.map { NoteMedia.importID(saved.id.uuidString + "/" + $0.id.uuidString) })
        var used = Set<UUID>()
        for file in package.media {
            try Task.checkCancellation()
            guard try NoteMediaFileStamp.read(file.file).bytes == file.bytes else { throw NoteStoreError.conflict }
            let candidates = try await queue.read { db in try String.fetchAll(db, sql: "SELECT id FROM note_media WHERE noteID = ? AND name = ? AND sha256 = ? AND isReady = 1 ORDER BY rowid", arguments: [saved.id.uuidString,file.name,file.sha256]) }
            let intended = NoteMedia.importID(saved.id.uuidString + "/" + file.id.uuidString)
            let oldIDs = candidates.compactMap(UUID.init(uuidString:))
            let id = oldIDs.contains(intended) ? intended : oldIDs.first { !destinationIDs.contains($0) && !used.contains($0) } ?? intended
            try await addMediaFile(id: id, noteID: saved.id, name: file.name, file: file.file, expectedDigest: file.sha256)
            used.insert(id)
            mediaMap[file.id] = id
        }
        var restored = saved
        restored.resolveEntryType(mediaNames: package.media.map(\.name), retainedVideo: package.visual != nil)
        var visualFrames: [NoteVisualFrame] = []
        let visualID: UUID?
        if let visual = package.visual {
            guard package.note.visualMediaID == visual.mediaID, visual.sourceRemoved != (mediaMap[visual.mediaID] != nil), !visual.frames.isEmpty, visual.frames.count <= 1024 else { throw NoteStoreError.invalidContent }
            visualID = mediaMap[visual.mediaID] ?? UUID()
            var bytes = 0
            for frame in visual.frames {
                let data = try NoteCaptureRecovery.read(frame.file,maximum: 2 * 1024 * 1024)
                bytes += data.count
                guard bytes <= 96 * 1024 * 1024, data.count == frame.bytes, frame.seconds.isFinite, (0...28_800).contains(frame.seconds), NoteMediaTranscriber.sourceHash(data) == frame.sha256 else { throw NoteStoreError.invalidContent }
                visualFrames.append(.init(seconds: frame.seconds,jpeg: data))
            }
            restored.visualMediaID = visualID
            mediaMap[visual.mediaID] = visualID
        } else {
            visualID = nil
            restored.visualMediaID = package.note.visualMediaID.flatMap { mediaMap[$0] }
        }
        restored.remapAudioSources(mediaMap)
        let result = restored, frames = visualFrames
        return try await queue.maintenanceWrite { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [saved.id.uuidString]) else { throw NoteStoreError.missing }
            let current = try cipher.decode(WorkNote.self, from: data, table: "notes")
            let stagingID = try String.fetchOne(db, sql: "SELECT noteID FROM note_import_staging WHERE source = ?", arguments: [source])
            guard stagingID == saved.id.uuidString else { return current }
            guard current == saved else { throw NoteStoreError.conflict }
            if let visual = package.visual, let visualID {
                if visual.sourceRemoved {
                    guard !visual.name.isEmpty, visual.name == URL(fileURLWithPath: visual.name).lastPathComponent else { throw NoteStoreError.invalidContent }
                    try db.execute(sql: "INSERT INTO note_media (id,noteID,name,contents,byteCount,isReady,sourceRemoved) VALUES (?,?,?,X'',0,1,1)",arguments: [visualID.uuidString,saved.id.uuidString,visual.name])
                }
                try db.execute(sql: "DELETE FROM note_visual_frames WHERE mediaID = ?",arguments: [visualID.uuidString])
                for (index,frame) in frames.enumerated() {
                    try db.execute(sql: "INSERT INTO note_visual_frames (id,mediaID,source,sequence,seconds,contents) VALUES (?,?,?,?,?,?)",arguments: [visualID.uuidString + ":\(index)",visualID.uuidString,visual.source,index,frame.seconds,frame.jpeg])
                }
            }
            if result != saved {
                try db.execute(sql: "UPDATE notes SET contents = ? WHERE id = ?",arguments: [try cipher.encode(result,table: "notes"),saved.id.uuidString])
            }
            if let identity = package.sourceIdentity { try db.execute(sql: "INSERT INTO note_import_origins (source,noteID) VALUES (?,?)", arguments: [identity,saved.id.uuidString]) }
            try db.execute(sql: "DELETE FROM note_import_staging WHERE source = ? AND noteID = ?", arguments: [source,saved.id.uuidString])
            return result
        }
    }
}
