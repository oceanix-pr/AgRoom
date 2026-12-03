import Foundation
import GRDB
import Testing
@testable import AgRoomCore
@testable import AgRoomUI

private final class MeetingFixtureBundle {}

struct MemoziaMeetingTests {
    @Test func migratesEncryptedEntryTypeOnceAndGatesEachAction() throws {
        let db = try database()
        let cipher = NoteContentCipher(key: Data(repeating: 37, count: 32), scope: "work")
        var transcription = WorkNote(title: "Legacy")
        transcription.segments = [.init(timestamp: 2, text: "保留的转写")]
        let old = transcription
        let video = WorkNote(title: "Removed video")
        try db.write { db in
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v1_note_entry_type'")
            for entry in [old, video] {
                try db.execute(sql: "INSERT INTO notes VALUES (?,?,?,?,?,?,?,?)", arguments:
                    [entry.id.uuidString, 0, "", "", false, false, Date(), try cipher.encode(entry, table: "notes")])
            }
            try db.execute(sql: "INSERT INTO note_media (id,noteID,name,contents,sourceRemoved) VALUES (?,?,?,X'',1)",
                           arguments: [UUID().uuidString, video.id.uuidString, "cleaned.mov"])
        }
        try DatabaseBootstrap.prepareSpace(db, noteCipher: cipher)
        func read(_ id: UUID) throws -> (WorkNote, Data) {
            try db.read { db in
                let bytes = try #require(try Data.fetchOne(db, sql: "SELECT contents FROM notes WHERE id = ?", arguments: [id.uuidString]))
                return (try cipher.decode(WorkNote.self, from: bytes, table: "notes"), bytes)
            }
        }
        let (audio, firstBytes) = try read(old.id)
        #expect(audio.entryType == .audio && !audio.needsEntryType)
        #expect(try read(video.id).0.entryType == .video)
        try DatabaseBootstrap.prepareSpace(db, noteCipher: cipher)
        #expect(try read(old.id).1 == firstBytes)
        let state = NoteEntryState(note: audio, media: [])
        #expect(state.hasTranscript && state.canSummarize && state.canProcess && !state.canTranscribe && !state.canSplitTodos)
        var note = WorkNote(title: "Blank", entryType: .note)
        let wav = NoteMedia(id: UUID(), name: "sample.wav", byteCount: 8)
        note.text = " \n"; note.summaries = [.init(text: "\t")]
        #expect(!NoteEntryState(note: note, media: [wav]).canProcess)
        note.summaries = [.init(text: "Summary")]
        let busy = NoteEntryState(note: note, media: [wav], isProcessing: true)
        #expect(busy.canSplitTodos && !busy.canProcess && !busy.canSummarize && !busy.canTranscribe)
    }

    private let password = "agroom-fixture-only"

    @Test func textAttachmentEnablesSummaryAndOnlyItsResultUnlocksTasks() async throws {
        let store = NoteStore(databaseQueue: try database())
        let note = try await store.save(WorkNote(title: "附件文字", entryType: .note))
        try await store.addMedia(noteID: note.id, name: "empty.txt", data: Data(" \n ".utf8))
        try await store.addMedia(noteID: note.id, name: "sample.wav", data: Data([1]))
        let empty = NoteEntryState(note: note, media: try await store.media(noteID: note.id))
        #expect(!empty.canProcess && !empty.canTranscribe)
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("agenda.md")
        try Data("原始附件的文字".utf8).write(to: file)
        try await store.addMediaFile(noteID: note.id, name: "agenda.md", file: file)
        let page = try await store.page()
        let files = try #require(page.media[note.id])
        let state = NoteEntryState(note: note, media: files)
        #expect(state.canSummarize && !state.canTranscribe && !state.canSplitTodos)
        #expect(NoteWorkflowPlan.make(note: note, media: nil, inventory: files).steps == [.summary, .todos])
        await #expect(throws: NoteStoreError.invalidContent) {
            try await store.enqueueWorkflow(note: note, mediaID: nil, settings: .init(), summaryPrompt: "Summary", steps: [.todos])
        }
        let runner = NoteWorkflowRunner(store: store) { source, prompt in
            if prompt.contains("JSON array") {
                #expect(source.contains("已确认目标") && source.contains("原始附件的文字"))
                return #"["周五跟进"]"#
            }
            #expect(source == "原始附件的文字")
            return "已确认目标"
        }
        let summarize = try await store.enqueueWorkflow(note: note, mediaID: nil, settings: .init(), summaryPrompt: "Summary", steps: [.summary])
        try await runner.run(id: summarize.id) { _ in }
        let summary = try #require(try await store.get(id: note.id))
        #expect(summary.entryType == .note && NoteEntryState(note: summary, media: files).canSplitTodos && summary.todos.isEmpty)
        let split = try await store.enqueueWorkflow(note: summary, mediaID: nil, settings: .init(), summaryPrompt: "Summary", steps: [.todos])
        try await runner.run(id: split.id) { _ in }
        #expect(try await store.get(id: note.id)?.todos.map(\.title) == ["周五跟进"])
    }

    private func fixture() throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: MeetingFixtureBundle.self)
        #endif
        // Generated by Memozia's PortableBackup.export from synthetic audio, text and one JPEG.
        return try #require(bundle.url(forResource: "MemoziaMeeting", withExtension: "memoziabackup", subdirectory: "Fixtures"))
    }

    private func database() throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        return queue
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    @Test func restoresMemoziaProducerFixtureAndResumesAcrossStagingDirectories() async throws {
        let archive = try fixture()
        let records = NoteStore(databaseQueue: try database())
        let first = try await NoteProtectedArchive.stageArchive(from: archive, password: password)
        defer { try? FileManager.default.removeItem(at: first.directory) }
        let entry = try #require(first.entries.first)
        let package = try await first.preview(entry)
        let second = try await NoteProtectedArchive.stageArchive(from: archive, password: password)
        defer { try? FileManager.default.removeItem(at: second.directory) }
        let retry = try await second.preview(#require(second.entries.first))
        #expect(package.sourceIdentity == retry.sourceIdentity)
        #expect(first.directory != second.directory)
        await #expect(throws: NoteStoreError.invalidContent) { try await second.preview(entry) }
        let audio = try #require(package.media.first { $0.name == "B.wav" })
        let bytes = try Data(contentsOf: audio.file)
        try Data([0]).write(to: audio.file)
        await #expect(throws: NoteStoreError.conflict) { try await records.importFiles(package) }
        #expect(try await records.list().isEmpty)
        try bytes.write(to: audio.file)
        let saved = try await records.importFiles(retry)
        #expect(saved.entryType == .video)
        #expect(try await records.importFiles(package).id == saved.id)
        #expect(saved.title == "Fixture meeting")
        #expect(saved.languages == NoteEntryLanguages(spoken: "en", script: "traditional", output: "fr"))
        #expect(saved.matchingSegment("BUDGET")?.endTimestamp == 0.055)
        #expect(saved.todos.first?.sourceTimestamp == 0.025)
        #expect(saved.todos.first?.reminderID == nil)
        let files = try await records.media(noteID: saved.id)
        #expect(NoteMedia.playbackSource(saved.transcriptMediaID, in: files)?.name == "B.wav")
        #expect(saved.todos.first?.sourceMediaID == saved.transcriptMediaID)
        #expect(saved.transcriptMediaID != audio.id)
        let videoID = try #require(saved.visualMediaID)
        #expect(!files.contains { $0.id == videoID })
        let frames = try await records.visualFrames(mediaID: videoID)
        #expect(frames.map(\.seconds) == [0.025])
        #expect(frames.first?.jpeg.starts(with: [0xFF, 0xD8]) == true)
        let other = NoteStore(databaseQueue: try database())
        let copied = try await other.importFiles(retry)
        #expect(copied.id != saved.id && copied.transcriptMediaID != saved.transcriptMediaID)
        let nativeRoot = try directory()
        defer { try? FileManager.default.removeItem(at: nativeRoot) }
        let native = try await records.filePackage(id: saved.id, in: nativeRoot)
        let nativeCopy = try await other.importFiles(native)
        #expect(nativeCopy.transcriptMediaID != saved.transcriptMediaID)
        #expect(try await other.media(noteID: nativeCopy.id).first { $0.id == nativeCopy.todos.first?.sourceMediaID }?.name == "B.wav")
        #expect(try await other.visualFrames(mediaID: #require(nativeCopy.visualMediaID)).count == 1)
    }

    @Test func rejectsWrongPasswordAndDamagedProducerChunk() async throws {
        let archive = try fixture(), password = self.password
        await #expect(throws: (any Error).self) { try await NoteProtectedArchive.stageArchive(from: archive, password: "incorrect-password") }
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = root.appendingPathComponent("renamed.memontabackup")
        try FileManager.default.copyItem(at: archive, to: copy)
        let chunk = try #require(FileManager.default.contentsOfDirectory(at: copy, includingPropertiesForKeys: nil).first { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil })
        var data = try Data(contentsOf: chunk)
        data[0] ^= 1
        try data.write(to: chunk)
        await #expect(throws: (any Error).self) { try await NoteProtectedArchive.stageArchive(from: copy, password: password) }
    }

    @Test func queueFreezesPerEntryLanguagesAndRollsBackAStaleBatch() async throws {
        let records = NoteStore(databaseQueue: try database())
        var first = WorkNote(title: "A"); first.text = "First source"
        var second = WorkNote(title: "B"); second.text = "Second source"
        let a = try await records.save(first), b = try await records.save(second)
        let choices = [a.id: NoteEntryLanguages(spoken: "", output: "de"),
                       b.id: NoteEntryLanguages(spoken: "zh-Yue", script: "traditional", output: "fr")]
        var defaults = NoteTranscriptionSettings(locale: "en-US")
        defaults.engine = "whisper"
        let settings = defaults
        func plans(_ b: WorkNote) -> [NoteWorkflowPlan] {
            [a, b].map { .init(note: $0, mediaID: nil, steps: [.summary], skipped: []) }
        }
        var edit = b; edit.text = "Edited after preview"
        let current = try await records.save(edit)
        await #expect(throws: NoteStoreError.conflict) {
            try await records.enqueueWorkflowPlans(plans(b), languages: choices, settings: settings, summaryPrompt: "", todoPrompt: "", generationProviderID: nil, backgroundAllowed: true)
        }
        #expect(try await records.workflows().isEmpty)
        #expect(try await records.get(id: a.id)?.languages == nil)
        let jobs = try await records.enqueueWorkflowPlans(plans(current), languages: choices, settings: settings, summaryPrompt: "", todoPrompt: "", generationProviderID: nil, backgroundAllowed: true)
        #expect(jobs.map(\.settings.locale) == ["auto", "yue-HK"])
        #expect(jobs.map(\.settings.outputLanguage) == ["de", "fr"])
        #expect(jobs[1].settings.normalization == "traditional")
        var changed = try #require(try await records.get(id: a.id))
        changed.languages = .init(output: "ja")
        _ = try await records.save(changed)
        #expect(try await records.workflows().first { $0.noteID == a.id }?.settings.outputLanguage == "de")
        #expect(throws: NoteStoreError.invalidContent) { try NoteEntryLanguages(output: "ignore instructions").validate() }
    }

    @Test func meetingPlanUsesExtractedAudioAndItsRetainedVideoForDifferentSteps() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"title":"Video meeting","storedFileName":"recording.wav"}"#.utf8).write(to: root.appendingPathComponent("meta.json"))
        try Data([1]).write(to: root.appendingPathComponent("recording.wav"))
        try Data([2]).write(to: root.appendingPathComponent("recording_video.mov"))
        let records = NoteStore(databaseQueue: try database())
        let note = try await records.importFiles(try await NoteLegacyImporter.previewFiles(directory: root, plaintext: true))
        let files = try await records.media(noteID: note.id)
        let audio = try #require(files.first { $0.id == note.transcriptMediaID })
        let video = try #require(files.first { $0.id == note.visualMediaID })
        var plan = NoteWorkflowPlan.make(note: note, media: audio, visual: video)
        #expect(plan.steps.prefix(2) == [.transcription, .visual])
        plan.steps = [.transcription, .visual]
        let jobs = try await records.enqueueWorkflowPlans([plan], languages: [:], settings: .init(), summaryPrompt: "", todoPrompt: "", generationProviderID: nil, backgroundAllowed: true)
        let job = try #require(jobs.first)
        let recognizer = NoteMediaTranscriber(duration: { _ in 1 }, recognize: { url, _, _, _ in
            let bytes = try Data(contentsOf: url)
            #expect(bytes == Data([1]))
            return .init(text: "Speech", segments: [.init(timestamp: 0, text: "Speech")])
        })
        let runner = NoteWorkflowRunner(store: records, transcriber: recognizer, visual: { url, id in
            let bytes = try Data(contentsOf: url)
            #expect(bytes == Data([2]) && id == video.id)
            return "Slide"
        }, generate: { _, _ in throw NoteStoreError.invalidContent })
        try await runner.run(id: job.id) { _ in }
        let result = try #require(try await records.get(id: note.id))
        #expect(result.transcriptMediaID == audio.id && result.transcript == "Speech")
        #expect(result.visualMediaID == video.id && result.visualNotes == "Slide")
    }

    @Test func overlappingImportsKeepDistinctAttachmentsWithIdenticalNamesAndBytes() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("same.wav")
        try Data(repeating: 17, count: 1024 * 1024).write(to: file)
        let hash = try await NoteStore.digest(file)
        let a = UUID(), b = UUID()
        let items = [a, b].map { NoteFilePackage.Media(id: $0, name: "same.wav", bytes: 1024 * 1024, sha256: hash, file: file) }
        var original = WorkNote(title: "Duplicate attachment names")
        original.transcriptMediaID = b
        var task = NoteTodo(title: "Task"); task.sourceTimestamp = 1; task.sourceMediaID = a
        original.todos = [task]
        let package = NoteFilePackage(note: original, media: items, sourceIdentity: "simultaneous-import-fixture")
        let records = NoteStore(databaseQueue: try database())
        let ids = try await withThrowingTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for _ in 0..<3 {
                group.addTask {
                    do { return try await records.importFiles(package).id }
                    catch NoteStoreError.conflict { return nil }
                }
            }
            var ids: [UUID] = []
            for try await id in group { if let id { ids.append(id) } }
            return ids
        }
        let result = try await records.importFiles(package)
        #expect(Set(ids) == [result.id])
        #expect(try await records.list().count == 1)
        let media = try await records.media(noteID: result.id)
        #expect(media.count == 2)
        #expect(result.transcriptMediaID != result.todos.first?.sourceMediaID)
        #expect(Set(media.map(\.id)) == [try #require(result.transcriptMediaID), try #require(result.todos.first?.sourceMediaID)])
    }

    @Test func replacingTranscriptPreservesTaskSourcesAcrossCopiesAndRemoval() async throws {
        let records = NoteStore(databaseQueue: try database())
        let a = UUID(), b = UUID()
        var original = WorkNote(title: "Two recordings")
        original.summaries = [.init(text: "Review")]
        original.transcript = "review"; original.transcriptMediaID = a
        original.segments = [.init(timestamp: 1, text: "review")]
        var todo = NoteTodo(title: "Edited task")
        todo.sourceTimestamp = 1; todo.evidenceQuote = "review"; todo.completed = true
        original.todos = [todo]; original.languages = .init(output: "fr")
        let note = try await records.save(original)
        try await records.addMedia(id: a, noteID: note.id, name: "A.wav", data: Data([1]))
        try await records.addMedia(id: b, noteID: note.id, name: "B.wav", data: Data([2]))
        let job = try await records.enqueueWorkflow(note: note, mediaID: b, settings: .init(), summaryPrompt: "", steps: [.transcription, .todos])
        let recognizer = NoteMediaTranscriber(duration: { _ in 2 }, recognize: { url, _, _, _ in
            let input = try Data(contentsOf: url)
            #expect(input == Data([2]))
            return .init(text: "review", segments: [.init(timestamp: 1, text: "review")])
        })
        let runner = NoteWorkflowRunner(store: records, transcriber: recognizer) { _, prompt in
            #expect(prompt.contains("BCP 47 language fr"))
            return #"[{"title":"New task","evidenceQuote":"review","sourceTimestamp":1}]"#
        }
        try await runner.run(id: job.id) { _ in }
        let result = try #require(try await records.get(id: note.id))
        #expect(result.transcriptMediaID == b && result.todos.map(\.sourceMediaID) == [a, b])
        #expect(result.todos.first?.completed == true)
        let files = try await records.media(noteID: result.id)
        #expect(NoteMedia.playbackSource(nil, in: files) == nil)
        let other = NoteStore(databaseQueue: try database())
        let copy = try await other.importPackage(try await records.package(id: result.id))
        let copiedFiles = try await other.media(noteID: copy.id)
        #expect(copy.todos.map { NoteMedia.playbackSource($0.sourceMediaID, in: copiedFiles)?.name } == ["A.wav", "B.wav"])
        try await records.removeMedia(noteID: result.id, id: b)
        let remaining = try await records.media(noteID: result.id)
        #expect(NoteMedia.playbackSource(result.transcriptMediaID, in: remaining) == nil)
        #expect(NoteMedia.playbackSource(result.todos[0].sourceMediaID, in: remaining)?.id == a)
    }

    @Test @MainActor func droppingRecordingsCreatesMeetingsAndExplicitAttachmentsStayOnTheSelection() async throws {
        let queue = try database()
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        let archive = try await NoteProtectedArchive.stageArchive(from: fixture(), password: password)
        defer { try? FileManager.default.removeItem(at: archive.directory); model.stopPlayback() }
        let entry = try #require(archive.entries.first)
        let a = entry.appendingPathComponent("A.wav"), b = entry.appendingPathComponent("B.wav")
        func waitUntilIdle() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!model.busy && model.error == nil)
        }
        await model.create(.init(text: "Fixture note"))
        model.draft?.text = "Keep my draft"
        let draftID = try #require(model.draft?.id)
        model.importDropped([a, b])
        try await waitUntilIdle()
        #expect(try await store.get(id: draftID)?.text == "Keep my draft")
        #expect(try await store.media(noteID: draftID).isEmpty)
        #expect(try await store.list().count == 3)
        #expect(model.draft?.title == "B" && model.media.map(\.name) == ["B.wav"])
        let meeting = try #require(model.draft)
        model.importDropped([a, b])
        try await waitUntilIdle()
        #expect(try await store.list().count == 3 && model.draft?.id == meeting.id)
        model.importDropped([a], attachRecordings: true)
        try await waitUntilIdle()
        #expect(model.media.map(\.name) == ["A.wav", "B.wav"] && model.draft?.id == meeting.id)
        let bID = try #require(model.media.last?.id)
        model.playSegment(0.025, mediaID: bID)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.player == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.playbackMediaID == bID)
        model.stopPlayback()
        model.playSegment(0.025)
        #expect(model.player == nil)
    }
}
