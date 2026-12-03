import Foundation
import GRDB

extension NoteStore {
    /// Publish the captured text and optional image together. Cancelled sheets never reach the store.
    public func createQuickNote(text: String, image: Data?, imageName: String, imageTitle: String) async throws -> WorkNote {
        let firstLine = text.split(whereSeparator: \.isNewline)
            .lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        guard firstLine != nil || image?.isEmpty == false else { throw NoteStoreError.invalidContent }
        let title = firstLine.map { $0.count > 30 ? String($0.prefix(30)) + "…" : $0 } ?? imageTitle
        var note = WorkNote(title: title, entryType: .note)
        note.text = text
        guard let image else { return try await save(note) }
        let media = NotePackage.Media(id: UUID(), name: imageName, data: image, sha256: NoteMediaTranscriber.sourceHash(image))
        return try await importPackage(.init(format: "agroom-note-v1", note: note, media: [media]))
    }

    public func package(id: UUID) async throws -> NotePackage {
        guard let note = try await get(id: id) else { throw NoteStoreError.missing }
        let attachments = try await media(noteID: id)
        guard attachments.reduce(0,{ $0 + $1.byteCount }) <= NotePackage.maximumBytes else { throw NoteStoreError.tooLarge }
        var items: [NotePackage.Media] = []
        for item in attachments {
            let data = try await mediaData(noteID: id,id: item.id)
            items.append(.init(id: item.id,name: item.name,data: data,sha256: NoteMediaTranscriber.sourceHash(data)))
        }
        let package = NotePackage(format: "agroom-note-v1",note: note,media: items); try package.validate(); return package
    }
    /// New identities, one transaction, no inherited system reminder authority.
    public func importPackage(_ package: NotePackage) async throws -> WorkNote {
        try package.validate()
        var note = package.note
        note.resolveEntryType(mediaNames: package.media.map(\.name))
        note.id = UUID(); note.versionToken = UUID(); note.revision = 1; note.updatedAt = Date()
        for i in note.todos.indices { note.todos[i].reminderID = nil }
        let identities = Dictionary(uniqueKeysWithValues: package.media.map { ($0.id, UUID()) })
        note.remapAudioSources(identities)
        note.visualMediaID = note.visualMediaID.flatMap { identities[$0] }
        let frozen = note, data = try cipher.encode(note, table: "notes")
        try await queue.maintenanceWrite { db in
            try db.execute(sql: "INSERT INTO notes (id, revision, title, searchText, archived, pinned, updatedAt, contents) VALUES (?, ?, ?, ?, ?, ?, ?, ?)", arguments: [frozen.id.uuidString, frozen.revision, cipher.enabled ? "" : frozen.title, cipher.enabled ? "" : frozen.searchText, frozen.archived, frozen.pinned, frozen.updatedAt, data])
            for media in package.media {
                try Task.checkCancellation()
                guard let id = identities[media.id] else { throw NoteStoreError.invalidContent }
                try db.execute(sql: "INSERT INTO note_media (id, noteID, name, contents) VALUES (?, ?, ?, ?)", arguments: [id.uuidString, frozen.id.uuidString, media.name, media.data])
            }
        }
        return frozen
    }
    public func removeMedia(noteID: UUID, id: UUID) async throws {
        try await queue.maintenanceWrite { db in
            let files = try Self.media(noteID: noteID, in: db)
            if let file = files.first(where: { $0.id == id }), NoteMedia.isRecording(file.name),
               let bytes = try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [noteID.uuidString]) {
                let baseline = try cipher.decode(WorkNote.self, from: bytes, table: "notes")
                var note = baseline
                note.preserveAudioSources(in: files)
                if note != baseline {
                    note.revision += 1; note.versionToken = UUID(); note.updatedAt = Date()
                    try db.execute(sql: "UPDATE notes SET revision = ?, updatedAt = ?, contents = ? WHERE id = ?",
                                   arguments: [note.revision, note.updatedAt, try cipher.encode(note, table: "notes"), noteID.uuidString])
                }
            }
            try db.execute(sql: "DELETE FROM note_media WHERE id = ? AND noteID = ?", arguments: [id.uuidString, noteID.uuidString])
            guard db.changesCount == 1 else { throw NoteStoreError.missing }
        }
    }
}
