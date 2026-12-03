import Foundation
import UniformTypeIdentifiers
import CryptoKit
import GRDB

public struct NoteTodo: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var title: String
    public var completed = false
    public var dueDate: Date?
    public var reminderID: String?
    public var notes: String?
    public var owner: String?
    public var priority: Int?
    public var url: String?
    public var alarmOffsetMinutes: Int?
    public var evidenceQuote: String?
    public var sourceTimestamp: Double?
    public var sourceMediaID: UUID?
    public var datePhrase: String?
    public init(title: String) { self.title = title }
}

public struct NoteSegment: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var timestamp: TimeInterval
    public var endTimestamp: TimeInterval?
    public var speaker: String
    public var text: String
    public init(timestamp: TimeInterval, endTimestamp: TimeInterval? = nil, speaker: String = "", text: String) {
        self.timestamp = timestamp; self.endTimestamp = endTimestamp; self.speaker = speaker; self.text = text
    }
}

public struct NoteSummary: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public var text: String
    public init(text: String) { self.text = text }
}

public enum NoteEntryType: String, Codable, Sendable { case note, audio, video }

/// Private note content belongs exclusively to the database passed to NoteStore.
public struct WorkNote: Codable, Sendable, Equatable, Identifiable {
    public var id = UUID()
    public var revision = 0
    public var versionToken: UUID? = UUID()
    public var title: String
    public var text = ""
    public var transcript = ""
    public var transcriptMediaID: UUID?
    public var languages: NoteEntryLanguages?
    public var visualNotes: String?
    public var visualMediaID: UUID?
    public var segments: [NoteSegment] = []
    public var summaries: [NoteSummary] = []
    public var todos: [NoteTodo] = []
    public var tags = ""
    public var archived = false
    public var pinned = false
    public var createdAt = Date()
    public var sourceDate: Date?
    public var sourceTimeZone: String?
    public var updatedAt = Date()
    private var storedType: NoteEntryType?
    public var entryType: NoteEntryType { storedType ?? .note }
    var needsEntryType: Bool { storedType == nil }
    enum CodingKeys: String, CodingKey {
        case id, revision, versionToken, title, text, transcript, transcriptMediaID, languages, visualNotes, visualMediaID
        case segments, summaries, todos, tags, archived, pinned, createdAt, sourceDate, sourceTimeZone, updatedAt
        case storedType = "entryType"
    }
    public init(title: String, entryType: NoteEntryType? = nil) { self.title = title; storedType = entryType }

    /// Called only when publishing or migrating a record. Include removed sources in the legacy inventory.
    mutating func resolveEntryType(mediaNames: [String], retainedVideo: Bool = false) {
        guard storedType == nil else { return }
        if retainedVideo || mediaNames.contains(where: NoteMedia.isVideo) { storedType = .video }
        else if mediaNames.contains(where: NoteMedia.isRecording) || transcriptMediaID != nil || !segments.isEmpty || transcript.hasNoteText {
            storedType = .audio
        } else { storedType = .note }
    }
    public var hasTranscript: Bool { transcript.hasNoteText || segments.contains { $0.text.hasNoteText } }
    public var currentSummary: NoteSummary? { summaries.last { $0.text.hasNoteText } }
    /// A package copy receives new attachment identities. Keep a missing source
    /// explicit so an old timestamp never falls back to an unrelated attachment.
    mutating func remapAudioSources(_ identities: [UUID: UUID]) {
        if let id = transcriptMediaID { transcriptMediaID = identities[id] ?? id }
        for i in todos.indices {
            if let id = todos[i].sourceMediaID { todos[i].sourceMediaID = identities[id] ?? id }
        }
    }
    /// Freeze legacy links before replacing a transcript or changing its available recordings.
    /// An unresolved identity keeps an ambiguous timestamp unavailable after subsequent removals.
    public mutating func preserveAudioSources(in media: [NoteMedia]) {
        let fallback = NoteMedia.playbackSource(nil, in: media)?.id ?? UUID()
        if transcriptMediaID == nil, !segments.isEmpty || !transcript.isEmpty { transcriptMediaID = fallback }
        for i in todos.indices where todos[i].sourceMediaID == nil {
            guard let seconds = todos[i].sourceTimestamp else { continue }
            let quote = todos[i].evidenceQuote
            if let quote, segments.contains(where: { abs($0.timestamp - seconds) < 0.00051 && $0.text.contains(quote) }) {
                todos[i].sourceMediaID = transcriptMediaID ?? fallback
            } else { todos[i].sourceMediaID = fallback }
        }
    }
    public var searchText: String { ([title, text, transcript, visualNotes ?? "", tags] + summaries.map(\.text) + todos.flatMap { [$0.title, $0.owner ?? "", $0.notes ?? "", $0.evidenceQuote ?? ""] }).joined(separator: "\n") }
    public var sourceText: String { [text, transcript, visualNotes ?? ""].filter { !$0.isEmpty }.joined(separator: "\n\n") }
    public func matchingSegment(_ query: String) -> NoteSegment? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return nil }
        return segments.first { $0.text.localizedCaseInsensitiveContains(term) }
    }
    public var markdown: String {
        var parts = ["# " + title, text, transcript, visualNotes ?? ""]
        parts += summaries.suffix(1).map(\.text)
        parts += todos.map { todo in
            (["- [\(todo.completed ? "x" : " ")] \(todo.title)"] + [todo.owner, todo.notes, todo.url, todo.evidenceQuote].compactMap { $0 }.map { "  " + $0 }).joined(separator: "\n")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

public struct NoteMedia: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let name: String
    public let byteCount: Int
    public var duration: Double? = nil
    public var textPreview: String? = nil
    public var sourceRemoved = false

    /// Stable within a source entry across independent previews and interrupted imports.
    /// Each destination note allocates its own media IDs when publishing the package.
    static func importID(_ key: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        return bytes.withUnsafeBufferPointer { NSUUID(uuidBytes: $0.baseAddress!) as UUID }
    }

    public static let recordingExtensions = ["m4a", "mp3", "wav", "aif", "aiff", "aac", "caf", "flac", "ogg", "mp4", "mov", "m4v"]

    public static func isRecording(_ name: String) -> Bool {
        recordingExtensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    public static func isVideo(_ name: String) -> Bool {
        ["mov", "mp4", "m4v"].contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    public var isPlayable: Bool { !sourceRemoved && byteCount > 0 && Self.isRecording(name) }
    public var isImage: Bool { UTType(filenameExtension: URL(fileURLWithPath: name).pathExtension)?.conforms(to: .image) == true }

    public static func playbackSource(_ id: UUID?, in media: [NoteMedia]) -> NoteMedia? {
        if let id { return media.first { $0.id == id && $0.isPlayable } }
        let recordings = media.filter(\.isPlayable)
        return recordings.count == 1 ? recordings[0] : nil
    }
}

extension String {
    var hasNoteText: Bool { contains { !$0.isWhitespace } }
}

/// The note, attachment inventory and live work are all from the same space.
public struct NoteEntryState: Sendable {
    public let entryType: NoteEntryType
    public let hasTranscript: Bool
    public let hasSummary: Bool
    public let hasTodos: Bool
    public let isProcessing: Bool
    public let canTranscribe: Bool
    public let canSummarize: Bool
    public var canSplitTodos: Bool { hasSummary }
    public var canProcess: Bool { !isProcessing && (canTranscribe || canSummarize || canSplitTodos) }

    public init(note: WorkNote, media: [NoteMedia], isProcessing: Bool = false) {
        entryType = note.entryType
        hasTranscript = note.hasTranscript
        hasSummary = note.currentSummary != nil
        hasTodos = !note.todos.isEmpty
        self.isProcessing = isProcessing
        canTranscribe = entryType != .note && media.contains(where: \.isPlayable)
        // Imported text attachments and OCR are stored in text; image analysis is retained in visualNotes.
        canSummarize = hasTranscript || (entryType == .note &&
            (note.text.hasNoteText || note.visualNotes?.hasNoteText == true || media.contains { $0.textPreview != nil }))
    }
}

public enum NoteStoreError: Error, Sendable, Equatable { case conflict, invalidContent, tooLarge, missing }

/// JSON text plus media bytes are committed transactionally and included in space backups.
/// No paths from a note or imported archive are ever used as filesystem authority.
public final class NoteStore: Sendable {
    public static let maximumMediaBytes = 128 * 1024 * 1024
    public static let maximumContentBytes = 4 * 1024 * 1024
    public static let maximumFileBytes = 64 * 1024 * 1024 * 1024
    let queue: any DatabaseWriter
    public var isInMemory: Bool { queue.path == ":memory:" }
    let cipher: NoteContentCipher
    public init(databaseQueue: any DatabaseWriter, cipher: NoteContentCipher = .plaintext) { queue = databaseQueue; self.cipher = cipher }

    static func createSchema(_ db: Database) throws {
        try db.create(table: "notes", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("revision", .integer).notNull()
            t.column("title", .text).notNull()
            t.column("searchText", .text).notNull()
            t.column("archived", .boolean).notNull()
            t.column("pinned", .boolean).notNull()
            t.column("updatedAt", .datetime).notNull()
            t.column("contents", .blob).notNull()
        }
        try db.create(table: "note_media", ifNotExists: true) { t in
            t.column("id", .text).primaryKey()
            t.column("noteID", .text).notNull().references("notes", onDelete: .cascade)
            t.column("name", .text).notNull()
            t.column("contents", .blob).notNull()
        }
        try db.create(index: "notes_order", on: "notes", columns: ["archived", "pinned", "updatedAt"], ifNotExists: true)
    }

    static func backfillEntryTypes(_ db: Database, cipher: NoteContentCipher) throws {
        var cursor = ""
        while true {
            let ids = try String.fetchAll(db, sql: """
                SELECT id FROM notes WHERE id > ? AND NOT EXISTS
                (SELECT 1 FROM note_import_staging WHERE noteID = notes.id) ORDER BY id LIMIT 64
                """, arguments: [cursor])
            guard let last = ids.last else { return }
            for id in ids {
                guard let bytes = try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [id]) else { continue }
                let plain = try cipher.open(bytes, table: "notes")
                var note = try JSONDecoder().decode(WorkNote.self, from: plain)
                guard note.needsEntryType else { continue }
                let names = try String.fetchAll(db, sql: "SELECT name FROM note_media WHERE noteID = ? AND isReady = 1", arguments: [id])
                note.resolveEntryType(mediaNames: names)
                let encoded = try JSONEncoder().encode(note)
                // Leave legacy plaintext to the mount's existing secure-delete / WAL cleanup migration.
                let migrated = bytes == plain ? encoded : try cipher.seal(encoded, table: "notes")
                try db.execute(sql: "UPDATE notes SET contents = ? WHERE id = ?", arguments: [migrated, id])
            }
            cursor = last
        }
    }

    public func storageSummary() async throws -> (notes: Int, media: Int, bytes: Int64) {
        try await queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM notes") ?? 0,
             try Int.fetchOne(db, sql: "SELECT count(*) FROM note_media") ?? 0,
             try Int64.fetchOne(db, sql: "SELECT (SELECT coalesce(sum(length(contents)),0) FROM notes) + (SELECT coalesce(sum(coalesce(byteCount,length(contents))),0) FROM note_media WHERE isReady = 1)") ?? 0)
        }
    }

    public func get(id: UUID) async throws -> WorkNote? {
        try await queue.read { db in
            try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [id.uuidString]).map { try cipher.decode(WorkNote.self, from: $0, table: "notes") }
        }
    }

    public struct PageCursor: Sendable, Equatable {
        let pinned: Bool
        // Keep the exact SQLite sort value, including its persisted timestamp precision.
        let updatedAt: String
        let id: String
    }

    public struct Page: Sendable {
        public let notes: [WorkNote]
        public let media: [UUID: [NoteMedia]]
        public let processing: Set<UUID>
        public let next: PageCursor?
    }

    public func page(search: String = "", archived: Bool = false, after: PageCursor? = nil) async throws -> Page {
        try await readPage(search: search, archived: archived, after: after, offset: 0)
    }

    public func list(search: String = "", archived: Bool = false, offset: Int = 0) async throws -> [WorkNote] {
        try await readPage(search: search, archived: archived, after: nil, offset: max(0, offset)).notes
    }

    private func readPage(search: String, archived: Bool, after: PageCursor?, offset: Int) async throws -> Page {
        try await queue.read { db in
            var sql = "SELECT id, pinned, updatedAt, contents FROM notes WHERE archived = ? AND NOT EXISTS (SELECT 1 FROM note_import_staging WHERE noteID = notes.id)"
            var args: StatementArguments = [archived]
            if let after {
                sql += " AND (pinned < ? OR (pinned = ? AND (updatedAt < ? OR (updatedAt = ? AND id > ?))))"
                args += [after.pinned, after.pinned, after.updatedAt, after.updatedAt, after.id]
            }
            let decryptToMatch = cipher.enabled && !search.isEmpty
            if !cipher.enabled && !search.isEmpty {
                sql += " AND instr(lower(searchText), lower(?)) > 0"
                args += [search]
            }
            sql += " ORDER BY pinned DESC, updatedAt DESC, id"
            var skip = decryptToMatch ? offset : 0
            if !decryptToMatch {
                sql += " LIMIT 101 OFFSET ?"
                args += [offset]
            }
            var notes: [WorkNote] = [], last: PageCursor?
            func page(next: PageCursor?) throws -> Page {
                let ids = notes.map(\.id.uuidString)
                guard !ids.isEmpty else { return Page(notes: [], media: [:], processing: [], next: next) }
                let slots = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let rows = try Row.fetchAll(db, sql: """
                    SELECT noteID, id, name, duration, sourceRemoved, coalesce(byteCount,length(contents)) AS size FROM note_media
                    WHERE noteID IN (\(slots)) AND isReady = 1 ORDER BY name, id
                    """, arguments: StatementArguments(ids))
                var inventory: [UUID: [NoteMedia]] = [:]
                for row in rows {
                    guard let owner = UUID(uuidString: row["noteID"]) else { throw NoteStoreError.invalidContent }
                    inventory[owner, default: []].append(try Self.media(row: row, in: db))
                }
                let active = try String.fetchAll(db, sql: "SELECT DISTINCT noteID FROM note_workflows WHERE leaseUntil > ? AND noteID IN (\(slots))",
                                                 arguments: [Date()] + StatementArguments(ids))
                return Page(notes: notes, media: inventory, processing: Set(active.compactMap(UUID.init(uuidString:))), next: next)
            }
            let rows = try Row.fetchCursor(db, sql: sql, arguments: args)
            while let row = try rows.next() {
                try Task.checkCancellation()
                let note = try cipher.decode(WorkNote.self, from: row["contents"], table: "notes")
                if !decryptToMatch || note.searchText.localizedCaseInsensitiveContains(search) {
                    if notes.count == 100 { return try page(next: last) }
                    if skip > 0 { skip -= 1 } else { notes.append(note) }
                }
                // Resume past nonmatches already inspected while looking for the next matching row.
                last = PageCursor(pinned: row["pinned"], updatedAt: row["updatedAt"], id: row["id"])
            }
            return try page(next: nil)
        }
    }

    @discardableResult
    public func save(_ note: WorkNote) async throws -> WorkNote {
        try note.languages?.validate()
        var next = note
        next.resolveEntryType(mediaNames: [])
        next.revision += 1; next.updatedAt = Date(); next.versionToken = UUID()
        guard !next.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              next.summaries.count <= 100, next.todos.count <= 1000 else { throw NoteStoreError.invalidContent }
        let plain = try JSONEncoder().encode(next)
        guard plain.count <= Self.maximumContentBytes else { throw NoteStoreError.tooLarge }
        let data = try cipher.seal(plain, table: "notes")
        let frozen = next
        try await queue.maintenanceWrite { db in
            if let row = try Row.fetchOne(db, sql: "SELECT revision, contents FROM notes WHERE id = ?", arguments: [note.id.uuidString]) {
                let current = try cipher.decode(WorkNote.self, from: row["contents"], table: "notes")
                guard current.revision == note.revision, current.versionToken == note.versionToken,
                      current.entryType == frozen.entryType else { throw NoteStoreError.conflict }
            } else if note.revision != 0 { throw NoteStoreError.conflict }
            try db.execute(sql: "INSERT INTO notes (id, revision, title, searchText, archived, pinned, updatedAt, contents) VALUES (?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision, title=excluded.title, searchText=excluded.searchText, archived=excluded.archived, pinned=excluded.pinned, updatedAt=excluded.updatedAt, contents=excluded.contents", arguments: [frozen.id.uuidString, frozen.revision, cipher.enabled ? "" : frozen.title, cipher.enabled ? "" : frozen.searchText, frozen.archived, frozen.pinned, frozen.updatedAt, data])
        }
        return frozen
    }

    public func delete(_ note: WorkNote) async throws {
        try await queue.maintenanceWrite { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [note.id.uuidString]),
                  try cipher.decode(WorkNote.self, from: data, table: "notes").versionToken == note.versionToken else { throw NoteStoreError.conflict }
            try db.execute(sql: "DELETE FROM notes WHERE id = ? AND revision = ?", arguments: [note.id.uuidString, note.revision])
            guard db.changesCount == 1 else { throw NoteStoreError.conflict }
        }
    }

    public func media(noteID: UUID) async throws -> [NoteMedia] {
        try await queue.read { db in try Self.media(noteID: noteID, in: db) }
    }

    static func media(noteID: UUID, in db: Database) throws -> [NoteMedia] {
        try Row.fetchAll(db, sql: "SELECT id, name, duration, sourceRemoved, coalesce(byteCount, length(contents)) AS size FROM note_media WHERE noteID = ? AND isReady = 1 AND sourceRemoved = 0 ORDER BY name, id", arguments: [noteID.uuidString]).map { try media(row: $0, in: db) }
    }

    private static func media(row: Row, in db: Database) throws -> NoteMedia {
        guard let id = UUID(uuidString: row["id"]) else { throw NoteStoreError.invalidContent }
        var item = NoteMedia(id: id, name: row["name"], byteCount: row["size"], duration: row["duration"])
        item.sourceRemoved = row["sourceRemoved"]
        if !item.sourceRemoved, let text = try attachmentText(item, in: db) { item.textPreview = String(text.prefix(140)) }
        return item
    }

    private static func attachmentText(_ item: NoteMedia, in db: Database) throws -> String? {
        let ext = URL(fileURLWithPath: item.name).pathExtension.lowercased()
        guard ["txt", "md", "markdown"].contains(ext), (1...maximumContentBytes).contains(item.byteCount) else { return nil }
        var data = try Data.fetchOne(db, sql: "SELECT contents FROM note_media WHERE id = ?", arguments: [item.id.uuidString]) ?? Data()
        if data.isEmpty {
            let chunks = try Data.fetchCursor(db, sql: "SELECT contents FROM note_media_chunks WHERE mediaID = ? ORDER BY sequence", arguments: [item.id.uuidString])
            while let chunk = try chunks.next() {
                guard data.count + chunk.count <= item.byteCount else { throw NoteStoreError.invalidContent }
                data.append(chunk)
            }
        }
        guard data.count == item.byteCount else { throw NoteStoreError.invalidContent }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    func processingSource(_ note: WorkNote, media: [NoteMedia]) async throws -> String {
        let original = NoteAIProcessing.source(note)
        guard note.entryType == .note else { return original }
        return try await queue.read { db in
            var parts = [original]
            var bytes = original.utf8.count
            for item in media where item.textPreview != nil {
                if let text = try Self.attachmentText(item, in: db), !original.contains(text), !parts.contains(text) {
                    bytes += text.utf8.count + 2
                    guard bytes <= Self.maximumContentBytes else { throw NoteStoreError.tooLarge }
                    parts.append(text)
                }
            }
            return parts.filter(\.hasNoteText).joined(separator: "\n\n")
        }
    }

    public func addMedia(id: UUID = UUID(), noteID: UUID, name: String, data: Data) async throws {
        guard !data.isEmpty, data.count <= Self.maximumMediaBytes else { throw NoteStoreError.tooLarge }
        let safeName = URL(fileURLWithPath: name).lastPathComponent
        guard !safeName.isEmpty else { throw NoteStoreError.invalidContent }
        try await queue.maintenanceWrite { db in
            if let row = try Row.fetchOne(db, sql: "SELECT noteID, name, contents FROM note_media WHERE id = ?", arguments: [id.uuidString]) {
                guard row["noteID"] as String == noteID.uuidString, row["name"] as String == safeName, row["contents"] as Data == data else { throw NoteStoreError.conflict }
                return
            }
            try db.execute(sql: "INSERT INTO note_media (id, noteID, name, contents, sha256) VALUES (?, ?, ?, ?, ?)", arguments: [id.uuidString, noteID.uuidString, safeName, data, Self.sourceDigest(data)])
        }
    }

    private static func sourceDigest(_ data: Data) -> String { NoteMediaTranscriber.sourceHash(data) }

    public func mediaData(noteID: UUID, id: UUID) async throws -> Data {
        try await queue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT contents,coalesce(byteCount,length(contents)) AS size FROM note_media WHERE noteID = ? AND id = ? AND isReady = 1 AND sourceRemoved = 0", arguments: [noteID.uuidString,id.uuidString]) else { throw NoteStoreError.missing }
            let size: Int = row["size"]
            guard size > 0, size <= Self.maximumMediaBytes else { throw NoteStoreError.tooLarge }
            let inline: Data = row["contents"]
            if !inline.isEmpty { return inline }
            var result = Data(), expected = 0
            let cursor = try Row.fetchCursor(db, sql: "SELECT sequence,contents FROM note_media_chunks WHERE mediaID = ? ORDER BY sequence", arguments: [id.uuidString])
            while let chunk = try cursor.next() {
                try Task.checkCancellation()
                let data: Data = chunk["contents"], sequence: Int = chunk["sequence"]
                guard sequence == expected, !data.isEmpty, result.count + data.count <= size else { throw NoteStoreError.invalidContent }
                result.append(data); expected += 1
            }
            guard result.count == size else { throw NoteStoreError.invalidContent }
            return result
        }
    }
}
