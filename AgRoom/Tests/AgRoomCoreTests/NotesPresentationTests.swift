import AppKit
import AVFoundation
import MeetingDetailKit
import SwiftUI
import Foundation
import Testing
import GRDB
import Synchronization
@testable import AgRoomCore
@testable import AgRoomUI

private final class EntryFixtureBundle {}

@Suite(.appKitHost)
@MainActor
struct NotesPresentationTests {
    /// Coordinates are in points in the same 1480 × 900 host as the comparison images.
    private func click(_ window: NSWindow, x: CGFloat, fromTop: CGFloat) throws {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded(); window.displayIfNeeded()
        let location = view.convert(NSPoint(x: x, y: view.isFlipped ? fromTop : view.bounds.height - fromTop), to: nil)
        try window.sendTestClick(at: location)
    }

    @Test func captureAndExplicitBodyEditing() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        model.captureDraft = QuickNoteCapture(text: " \n ")
        #expect(!(await model.create(try #require(model.captureDraft))))
        #expect(try await store.list().isEmpty)
        let text = "\n  \n" + String(repeating: "春", count: 32) + "\n第二行"
        #expect(await model.create(.init(text: text)))
        let original = try #require(model.draft)
        #expect(original.title == String(repeating: "春", count: 30) + "…")
        #expect(original.text == text && model.bodyEdit == nil)
        model.beginBodyEdit()
        model.bodyEdit?.text = "取消的草稿"
        _ = await model.save() // navigation / lifecycle autosave must never see this edit
        model.bodyEdit = nil
        #expect(try await store.get(id: original.id) == original)
        model.beginBodyEdit()
        model.bodyEdit?.text = "保存的正文"
        #expect(await model.saveCurrentEdits())
        let saved = try #require(try await store.get(id: original.id))
        #expect(saved.text == "保存的正文" && saved.title == original.title && model.bodyEdit == nil)
        var imageOnly = QuickNoteCapture()
        let tiff = try #require(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation)
        #expect(imageOnly.setImage(tiff, name: "image.tiff") && imageOnly.canCreate)
        #expect(await model.create(imageOnly))
        let image = try #require(model.draft)
        #expect(image.id != original.id && image.text.isEmpty && model.media.map(\.name) == ["image.tiff"])
    }

    @Test func textSummaryPreviewUsesThisSpaceWithoutOpeningASpeechProvider() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let model = NotesModel(hub: hub, space: .work)
        #expect(await model.create(.init(text: "整理会议议程")))
        model.cloudTranscription = true
        model.summarize()
        let deadline = ContinuousClock.now + .seconds(4)
        while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let plan = try #require(model.pendingWorkflow)
        #expect(plan.steps == [.summary] && model.error == nil)
        let store = try #require(model.store)
        let job = try await store.enqueueWorkflow(note: plan.note, mediaID: nil, settings: .init(), summaryPrompt: "", steps: [.summary])
        let other = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(other)
        let unrelated = NoteStore(databaseQueue: other)
        await #expect(throws: NoteStoreError.missing) {
            try await NoteWorkflowExecution.execute(hub: hub, space: .work, job: job, store: unrelated)
        }
    }

    @Test func newButtonCapturesBeforePublishingAndOpensReader() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1480, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSHostingView(rootView: NotesView(model: model))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        let host = try #require(window.contentView)
        func buttons(in view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) } }
        let actions = buttons(in: host).filter { button in
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: host)
            let top = host.isFlipped ? center.y : host.bounds.height - center.y
            return (0..<50).contains(top) && center.x < 320 && !(button is NSPopUpButton)
        }
        // The category and grouping controls precede New Note in the same row.
        let label = L.string("notes.new")
        let named = actions.first {
            $0.accessibilityLabel() == label || $0.accessibilityTitle() == label || $0.toolTip == label
        }
        // SwiftUI can expose the label on a virtual node only. In that host
        // use the third toolbar button and verify the actual sheet below.
        let new = try #require(named ?? actions.dropFirst(2).first)
        let center = new.convert(NSPoint(x: new.bounds.midX, y: new.bounds.midY), to: nil)
        try window.sendTestClick(at: center)
        let deadline = ContinuousClock.now + .seconds(4)
        while window.attachedSheet == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let sheet = try #require(window.attachedSheet)
        try #require(model.captureDraft != nil)
        try await Task.sleep(for: .milliseconds(200))
        let content = try #require(sheet.contentView)
        let target = ProcessInfo.processInfo.environment["AGROOM_ENTRY_SNAPSHOT_DIR"]
        if let target { try capture(content, name: "capture-empty", directory: target) }
        let confirm = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = sheet.performKeyEquivalent(with: confirm)
        #expect(window.attachedSheet === sheet && model.draft == nil)
        #expect(try await store.list().isEmpty)
        func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            for child in view.subviews { if let found = editor(in: child) { return found } }
            return nil
        }
        let input = try #require(sheet.contentView.flatMap { editor(in: $0) })
        input.insertText("采集第一行\n第二行文字", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(150))
        if let target { try capture(content, name: "capture-ready", directory: target) }
        try click(sheet, x: content.bounds.width - 48, fromTop: content.bounds.height - 30)
        let finish = ContinuousClock.now + .seconds(4)
        while model.draft == nil, ContinuousClock.now < finish { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.draft?.title == "采集第一行" && model.bodyEdit == nil)
        #expect(try await store.list().map(\.text) == ["采集第一行\n第二行文字"])
    }

    /// The same six-second source and window are used for both sides of the UI comparison.
    private func recordingFixture(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("晨光计划.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(buffer.frameLength) {
            let time = Double(i) / format.sampleRate
            samples[i] = Float(sin(2 * .pi * 220 * time) * (0.25 + 0.2 * cos(5 * time)))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    @Test func selectingRecordingPreparesPausedTimelineAndTimestampPlaysSameSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        defer { model.stopPlayback() }
        let store = try #require(model.store)
        var note = try await store.importRecording(from: recordingFixture(in: root))
        note.segments = [.init(timestamp: 2, endTimestamp: 4, text: "回听这一段")]
        note = try await store.save(note)
        await model.select(note)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1480, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSHostingView(rootView: NotesView(model: model))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        let deadline = ContinuousClock.now + .seconds(8)
        while model.waveform.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let player = try #require(model.player)
        player.isMuted = true
        #expect(model.waveform.contains { $0 > 0 } && abs(model.playbackDuration - 6) < 0.01)
        #expect(player.rate == 0 && model.playbackTime == 0)
        window.contentView?.layoutSubtreeIfNeeded()
        try click(window, x: 547, fromTop: 240)
        let seekDeadline = ContinuousClock.now + .seconds(5)
        while (player.currentTime().seconds < 2 || player.rate == 0) && ContinuousClock.now < seekDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.player === player && (2..<4).contains(player.currentTime().seconds) && player.rate > 0)
        #expect(player.currentItem?.forwardPlaybackEndTime.seconds == 4)
        #expect(MeetingSection.availableTabs(professional: false, hasVideoAttachment: true) == [.transcript, .summary, .todos])
        #expect(MeetingSection.availableTabs(professional: true, hasVideoAttachment: false) == [.transcript, .summary, .todos])
        #expect(MeetingSection.availableTabs(professional: true, hasVideoAttachment: true) == [.transcript, .visual, .summary, .todos])
    }

    @Test func markdownTitlesAndRowPreviewsAvoidDuplication() async throws {
        #expect(WorkNote.plainTitleLine("**角色** 你是面向全球开发者受众的专家") == "角色 你是面向全球开发者受众的专家")
        #expect(WorkNote.plainTitleLine("## 周会纪要 [文档](https://example.com)") == "周会纪要 文档")
        #expect(WorkNote.plainTitleLine("- [ ] 检查 `foo_bar_baz` 状态") == "检查 foo_bar_baz 状态")

        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)

        let shortSingle = try await store.createQuickNote(text: "你好！我是阿吉。请问有什么可以帮你的吗？", image: nil, imageName: "", imageTitle: "")
        #expect(shortSingle.title == "你好！我是阿吉。请问有什么可以帮你的吗？")
        let shortRow = NoteRowPresentation(note: shortSingle, files: [], recording: nil, number: nil)
        #expect(shortRow.preview.isEmpty)

        let markdownMulti = try await store.createQuickNote(
            text: "**角色** 你是面向全球开发者受众的资深产品设计师，负责制定长期体验规范\n下面是可直接复用的提示词",
            image: nil,
            imageName: "",
            imageTitle: ""
        )
        #expect(!markdownMulti.title.contains("**"))
        #expect(markdownMulti.title.hasSuffix("…"))
        let multiRow = NoteRowPresentation(note: markdownMulti, files: [], recording: nil, number: nil)
        #expect(multiRow.preview == "下面是可直接复用的提示词")

        let longSingle = try await store.createQuickNote(
            text: "这是一段超过三十个字符的单行纯文字笔记内容，用来验证列表预览会继续展示后半段而不会把前半段标题再重复一遍",
            image: nil,
            imageName: "",
            imageTitle: ""
        )
        let longRow = NoteRowPresentation(note: longSingle, files: [], recording: nil, number: nil)
        #expect(longRow.preview.hasPrefix("…"))
        #expect(!longRow.preview.contains("这是一段超过三十个字符"))
    }

    @Test func todoDraftSavePersistsWithoutSavingExplicitBodyDraft() async throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        #expect(await model.create(.init(text: "纯文字笔记内容")))
        let original = try #require(model.draft)
        model.beginBodyEdit()
        model.bodyEdit?.text = "未保存正文草稿"
        model.draft?.todos.append(NoteTodo(title: "核对交付清单"))
        #expect(model.hasUnsavedDraft)
        model.scheduleDraftSave(immediate: true)
        let deadline = ContinuousClock.now + .seconds(3)
        while model.hasUnsavedDraft && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!model.hasUnsavedDraft)
        let saved = try #require(try await store.get(id: original.id))
        #expect(saved.todos.map(\.title) == ["核对交付清单"])
        #expect(saved.text == "纯文字笔记内容")
        #expect(model.bodyEdit?.text == "未保存正文草稿")
    }

    @Test func listKindsPreviewsDurationsAndRetainedVisuals() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        defer { model.stopPlayback() }
        let store = try #require(model.store)
        let text = try await store.createQuickNote(text: "未命名笔记\n周五核对欢迎页", image: nil, imageName: "", imageTitle: "")
        let tiff = try #require(NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?.tiffRepresentation)
        let photo = try await store.createQuickNote(text: "", image: tiff, imageName: "白板.tiff", imageTitle: "未命名笔记")
        let audio = try await store.save(WorkNote(title: "晨光计划 · 产品周会", entryType: .audio))
        try await store.addMedia(noteID: audio.id, name: "晨光计划.wav", data: Data(contentsOf: recordingFixture(in: root)))
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: EntryFixtureBundle.self)
        #endif
        let fixture = try #require(bundle.url(forResource: "EntryVideo", withExtension: "mp4", subdirectory: "Fixtures"))
        let video = try await store.importRecording(from: fixture)
        await model.reload()
        await model.loadListDurations()
        func row(_ item: WorkNote, number: Int? = nil) -> NoteRowPresentation {
            let files = model.attachments(for: item)
            return .init(note: item, files: files, recording: model.primaryMedia(files), number: number)
        }
        #expect(row(text, number: 1).disambiguator != row(photo, number: 2).disambiguator)
        #expect(row(text).icon == "note.text" && row(text).preview == "周五核对欢迎页")
        #expect(row(photo).icon == "photo" && row(photo).preview == "白板.tiff")
        #expect(row(audio).icon == "waveform" && row(audio).duration == Duration.seconds(6).formatted(.time(pattern: .minuteSecond)))
        #expect(row(video).icon == "film" && row(video).duration == Duration.seconds(2).formatted(.time(pattern: .minuteSecond)))
        #expect(Set([row(text).typeKey, row(photo).typeKey, row(audio).typeKey, row(video).typeKey]).count == 4)
        #expect(try await store.media(noteID: audio.id).first?.duration == 6)
        await model.select(video)
        #expect(model.hasVideoAttachment && !model.professionalMode)
        await model.select(audio)
        #expect(!model.hasVideoAttachment)
        model.draft?.visualNotes = "历史保留的关键画面"
        #expect(model.hasVideoAttachment)
        if let path = ProcessInfo.processInfo.environment["AGROOM_ENTRY_SNAPSHOT_DIR"] {
            let previous = LanguageManager.shared.currentLanguage
            defer { LanguageManager.shared.currentLanguage = previous }
            LanguageManager.shared.currentLanguage = .simplifiedChinese
            await model.select(text)
            try await snapshot(model: model, tab: "notes.text", name: "list", directory: path)
        }
    }

    @Test func entryDetailComparison() async throws {
        guard let path = ProcessInfo.processInfo.environment["AGROOM_ENTRY_SNAPSHOT_DIR"] else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue), captureDirectoryRoot: root), space: .work)
        let store = try #require(model.store)
        let stamp = Date(timeIntervalSince1970: 1_794_623_400)
        var written = WorkNote(title: "晨光计划 · 预览安排")
        written.createdAt = stamp
        written.text = written.title + "\n周五前完成首次使用流程，下周一收集反馈。"
        let note = try await store.save(written)
        var meeting = try await store.importRecording(from: recordingFixture(in: root))
        meeting.createdAt = stamp.addingTimeInterval(300)
        meeting.title = "晨光计划 · 产品周会"
        meeting.segments = [.init(timestamp: 0, endTimestamp: 2, speaker: "周宁 · 产品", text: "今天讨论晨光计划的预览范围。"),
                            .init(timestamp: 2, endTimestamp: 6, speaker: "林悦 · 设计", text: "首版欢迎页已经完成，下周一收集反馈。")]
        meeting.transcript = meeting.segments.map(\.text).joined(separator: "\n")
        meeting.summaries = [.init(text: "首版欢迎页已完成。团队将在下周一收集预览反馈。")]
        meeting.summaries[0].date = stamp
        meeting.todos = [.init(title: "下周一收集预览反馈")]
        let recording = try await store.save(meeting)
        let previous = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = previous }
        LanguageManager.shared.currentLanguage = .simplifiedChinese
        for (name, item, tab) in [("note", note, "notes.text"), ("recording", recording, "notes.transcript"),
                                 ("summary", recording, "notes.summary")] {
            await model.select(item)
            try await snapshot(model: model, tab: tab, name: name, directory: path)
        }
    }

    private func snapshot(model: NotesModel, tab: String, name: String, directory: String) async throws {
        let view = NotesView(model: model, initialTab: tab).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1480, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(700))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try capture(host, name: name, directory: directory)
    }

    private func capture(_ view: NSView, name: String, directory: String) throws {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // A native sheet draws its material in the window behind the content view.
        if let graphics = NSGraphicsContext(bitmapImageRep: bitmap) {
            let context = graphics.cgContext
            context.setBlendMode(.destinationOver)
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        }
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    private func pauseReads(on queue: DatabaseQueue) async -> DispatchSemaphore {
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { entered in
            DispatchQueue.global().async {
                try? queue.read { _ in
                    entered.resume()
                    _ = release.wait(timeout: .now() + 5)
                }
            }
        }
        return release
    }

    @Test func concurrentPagesKeepEveryNoteAndIgnoreEarlierSearchGeneration() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        var all = Set<UUID>()
        for n in 0..<230 {
            var note = WorkNote(title: "item-\(n)")
            note.pinned = n.isMultiple(of: 37)
            all.insert(try await store.save(note).id)
        }
        model.search = "item"
        await model.reload()
        try #require(model.notes.count == 100 && model.hasMore)
        let release = await pauseReads(on: queue)
        let first = Task { await model.reload(more: true) }
        let second = Task { await model.reload(more: true) }
        await Task.yield()
        release.signal()
        await first.value; await second.value
        #expect(model.notes.count == 200 && model.hasMore)
        await model.reload(more: true)
        #expect(model.notes.count == 230 && Set(model.notes.map(\.id)) == all && !model.hasMore)

        let hold = await pauseReads(on: queue)
        let stale = Task { await model.reload() }
        await Task.yield()
        model.search = "other"; model.search = "item"
        hold.signal()
        await stale.value
        #expect(model.notes.isEmpty)
        await model.reload()
        let toPin = try #require(model.notes.first { !$0.pinned })
        await model.togglePin(toPin)
        while model.hasMore { await model.reload(more: true) }
        #expect(model.notes.first?.id == toPin.id)
        #expect(model.notes.count == 230 && Set(model.notes.map(\.id)) == all)
    }

    @Test func cleanNavigationAndConcurrentSavesPreserveRevisionAndEdits() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let store = try #require(model.store)
        let a = try await store.save(WorkNote(title: "A")), b = try await store.save(WorkNote(title: "B"))
        await model.select(a); await model.select(b)
        #expect(try await store.get(id: a.id) == a)
        model.draft?.text = "one"
        let release = await pauseReads(on: queue)
        let first = Task { await model.save() }, second = Task { await model.save() }
        await Task.yield()
        release.signal()
        #expect(await first.value); #expect(await second.value)
        #expect(try await store.get(id: b.id)?.revision == b.revision + 1)
        model.draft?.text = "two"
        let hold = await pauseReads(on: queue)
        let save = Task { await model.save() }
        try await Task.sleep(for: .milliseconds(15))
        model.draft?.text = "latest"
        hold.signal()
        #expect(await save.value)
        let saved = try #require(try await store.get(id: b.id))
        #expect(saved.text == "latest" && model.draft == saved)
        var external = saved; external.text = "another window"
        _ = try await store.save(external)
        model.draft?.text = "unsaved local edit"
        await model.select(a)
        #expect(model.draft?.id == b.id && model.draft?.text == "unsaved local edit" && model.error != nil)
        model.draft = nil
    }

    @Test func cancelledNoteJobEndsAfterToolbarHistoryWasEvicted() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        var model: NotesModel? = NotesModel(hub: hub, space: .work)
        weak var observed = model
        let jobs = try #require(model?.jobs)
        let blockers = (0..<2).map { _ in jobs.submit(name: "block", kind: "hold", space: .work) { _ in try await Task.sleep(for: .seconds(10)) } }
        defer { for id in blockers { jobs.cancel(id: id) } }
        model?.run(stage: "eviction") { Issue.record("Cancelled queued work ran") }
        let job = try #require(jobs.snapshot(space: .work).first { $0.kind == "notes-eviction" })
        try #require(job.state == .queued)
        model?.cancel()
        let evicted = DispatchSemaphore(value: 0)
        let producer = Task.detached {
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while !jobs.snapshot(space: .work).contains(where: { $0.id == job.id && $0.state.isFinished }) {
                guard .now < deadline else { return }
                try await Task.sleep(for: .milliseconds(2))
            }
            for id in blockers { jobs.cancel(id: id) }
            for _ in 0..<25 { jobs.submit(name: "other", kind: "other", space: .work) { _ in } }
            while jobs.snapshot(space: .work).contains(where: { $0.id == job.id || !$0.state.isFinished }) {
                guard .now < deadline else { return }
                try await Task.sleep(for: .milliseconds(2))
            }
            evicted.signal()
        }
        // Hold the UI consumer until the target receipt has disappeared from the toolbar.
        func awaitEviction() -> Bool { evicted.wait(timeout: .now() + 7) == .success }
        try #require(awaitEviction())
        try await producer.value
        #expect(await model?.prepareForTermination(timeout: .seconds(2)) == true)
        #expect(model?.busy == false)
        model = nil
        #expect(observed == nil)
    }

    @Test func updateWaitsForNoteRecordingAndProcessing() throws {
        let queue = try DatabaseQueue()
        try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        #expect(!NotesLifecycle.hasWorkPreventingUpdate)
        model.recording = true
        #expect(NotesLifecycle.hasWorkPreventingUpdate)
        model.busy = true
        model.recording = false
        #expect(NotesLifecycle.hasWorkPreventingUpdate)
        model.busy = false
        #expect(!NotesLifecycle.hasWorkPreventingUpdate)
    }

    @Test func quittingStalledOperationHasDeadlineAndReleasesModelAfterCompletion() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        var model: NotesModel? = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let scope = try #require(model?.spaceScope)
        weak var weakModel = model
        var resume: CheckedContinuation<Void, Never>?
        model?.run { await withCheckedContinuation { resume = $0 } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while resume == nil && .now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        let signal = try #require(resume)
        #expect(await model?.prepareForTermination(timeout: .milliseconds(40)) == false)
        #expect(model?.busy == true)
        model = nil
        #expect(NotesLifecycle.retained(space: .work, spaceScope: scope) === weakModel)
        signal.resume()
        while weakModel != nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(weakModel == nil && NotesLifecycle.retained(space: .work, spaceScope: scope) == nil)
    }

    @Test func deniedOperationAndCancellationReleaseBusyStateWithoutChangingDraft() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let original = WorkNote(title: "Keep this draft")
        model.draft = original
        // Inject failure at the operation boundary without requesting real system access.
        model.run(stage: "capture-start", captureNoteID: original.id) {
            throw TranscriptionService.TranscriptionError.microphoneNotAuthorized
        }
        while model.busy { await Task.yield() }
        #expect(model.error == L.string("error.actionable.microphone_permission"))
        #expect(!model.recording && model.draft == original && model.recoverableCaptures.isEmpty)
        model.error = nil
        model.run { throw CancellationError() }
        while model.busy { await Task.yield() }
        #expect(model.error == nil && !model.recording && model.draft == original)
    }

    @Test func permissionFailuresShowSpecificCausesAndOnlyRelevantRecoveryHints() throws {
        let previous = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = previous }
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let model = NotesModel(hub: Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue)), space: .work)
        let noteID = UUID(), partID = UUID()
        let retained = NoteCaptureManifest(id: UUID(), noteID: noteID, startedAt: Date(), parts: [
            .init(id: partID, name: partID.uuidString + ".caf", offset: 0, source: "microphone")
        ])
        for language in [AppLanguage.english, .simplifiedChinese, .traditionalChinese] {
            LanguageManager.shared.currentLanguage = language
            model.recoverableCaptures = []
            model.report(TranscriptionService.TranscriptionError.microphoneNotAuthorized, stage: "capture-start", captureNoteID: noteID)
            #expect(model.error == L.string("error.actionable.microphone_permission"))
            model.report(TranscriptionService.TranscriptionError.notAuthorized)
            #expect(model.error == L.string("error.actionable.speech_permission"))
            model.report(OCRService.OCRError.screenCaptureNotPermitted)
            #expect(model.error == L.string("error.actionable.ocr_permission"))
            model.recoverableCaptures = [retained]
            model.report(TranscriptionService.TranscriptionError.microphoneNotAuthorized, captureNoteID: UUID())
            #expect(model.error == L.string("error.actionable.microphone_permission"))
            model.report(TranscriptionService.TranscriptionError.microphoneNotAuthorized, captureNoteID: noteID)
            #expect(model.error == L.string("error.actionable.microphone_permission") + "\n\n" + L.string("notes.capture.retained"))
            model.report(LLMError.providerUnavailable)
            #expect(model.error == L.string("error.actionable.provider_missing"))
            model.report(CocoaError(.fileWriteOutOfSpace))
            #expect(model.error == L.string("error.actionable.storage_full"))
            model.report(NoteStoreError.conflict)
            #expect(model.error == L.string("notes.conflict"))
            model.report(NSError(domain: "Private", code: 7, userInfo: [NSLocalizedDescriptionKey: "SECRET /private/path"]))
            #expect(model.error == L.string("notes.error"))
            #expect(model.recoverableCaptures.count == 1 && model.recoverableCaptures[0].parts.count == 1)
        }
    }

    @Test func deferredScreenshotBindsToMountedSpaceAndIsDeliveredOnce() {
        let navigation = AppNavigation()
        let requests = Mutex<[AppNavigation.CommandRequest]>([])
        let token = NotificationCenter.default.addObserver(forName: AppNavigation.CommandRequest.notification, object: nil, queue: nil) { notification in
            if let request = notification.object as? AppNavigation.CommandRequest { requests.withLock { $0.append(request) } }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        navigation.performInCurrentSpace(.noteScreenshot)
        #expect(requests.withLock { $0.isEmpty })
        navigation.deliverCommandIfNeeded(space: .work)
        #expect(requests.withLock { $0.count == 1 && $0.first?.space == .work && $0.first?.command == .noteScreenshot })
        navigation.deliverCommandIfNeeded(space: .personal)
        #expect(requests.withLock { $0.count == 1 })
    }

    @Test func notesAndCaptureMaterialUseSeparatePhysicalSpaceStores() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let personalQueue = try DatabaseQueue(path: root.appendingPathComponent("personal.sqlite").path)
        let workQueue = try DatabaseQueue(path: root.appendingPathComponent("work.sqlite").path)
        try DatabaseBootstrap.prepareSpace(personalQueue); try DatabaseBootstrap.prepareSpace(workQueue)
        let personalHub = Hub(spaceStore: SpaceStore(space: .personal, databaseQueue: personalQueue), captureDirectoryRoot: root.appendingPathComponent("captures"))
        let workHub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: workQueue), captureDirectoryRoot: root.appendingPathComponent("captures"))
        let personal = try #require(personalHub.makeNoteStore(for: .personal)), work = try #require(workHub.makeNoteStore(for: .work))
        #expect(personalHub.makeNoteStore(for: .work) == nil && workHub.makeNoteStore(for: .personal) == nil)
        var personalNote = WorkNote(title: "Personal only"); personalNote.text = "Personal content"
        var workNote = personalNote; workNote.title = "Work only"; workNote.text = "Work content"
        personalNote = try await personal.save(personalNote); workNote = try await work.save(workNote)
        let mediaID = UUID()
        try await personal.addMedia(id: mediaID, noteID: personalNote.id, name: "source.txt", data: Data("personal".utf8))
        try await work.addMedia(id: mediaID, noteID: workNote.id, name: "source.txt", data: Data("work".utf8))
        #expect(try await personal.get(id: personalNote.id)?.text == "Personal content")
        #expect(try await work.get(id: workNote.id)?.text == "Work content")
        #expect(try await personal.mediaData(noteID: personalNote.id, id: mediaID) == Data("personal".utf8))
        #expect(try await work.mediaData(noteID: workNote.id, id: mediaID) == Data("work".utf8))
        #expect(try await personal.list(search: "Work content").isEmpty)
        #expect(try await work.list(search: "Personal content").isEmpty)
        let sessionID = UUID()
        let personalRoot = try #require(personalHub.noteCaptureRoot(for: .personal)), workRoot = try #require(workHub.noteCaptureRoot(for: .work))
        #expect(personalRoot != workRoot)
        for (directory, note) in [(personalRoot, personalNote), (workRoot, workNote)] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(sessionID.uuidString), withIntermediateDirectories: true)
            try NoteCaptureRecovery(root: directory).save(.init(id: sessionID, noteID: note.id, startedAt: Date(), parts: []))
        }
        try NoteCaptureRecovery(root: personalRoot).discard(try #require(NoteCaptureRecovery(root: personalRoot).sessions().first))
        #expect(try NoteCaptureRecovery(root: personalRoot).sessions().isEmpty)
        #expect(try NoteCaptureRecovery(root: workRoot).sessions().count == 1)
    }

    @Test func mountedEditorSurvivesDeletingItsDraft() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let model = NotesModel(hub: hub, space: .work)
        let store = try #require(model.store)
        let host = NSHostingView(rootView: NotesView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.close() }
        for _ in 0..<3 {
            let note = try await store.save(WorkNote(title: "Delete mounted editor"))
            model.draft = note
            await model.reload()
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            await model.remove(note)
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            #expect(model.draft == nil && model.error == nil)
            #expect(try await store.get(id: note.id) == nil)
        }
    }

    @Test func selectingARowRemovedBySavingTheSearchFilterKeepsCurrentVersion() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let model = NotesModel(hub: hub, space: .work)
        let store = try #require(model.store)
        let row = try await store.save(WorkNote(title: "Search match"))
        model.search = "Search match"; model.draft = row
        await model.reload()
        model.draft?.title = "Renamed"
        // Saving removes this row from the current search results before selection completes.
        await model.select(row)
        #expect(model.notes.isEmpty)
        #expect(model.draft?.title == "Renamed")
        #expect(model.draft?.revision == row.revision + 1)
        await model.remove(try #require(model.draft))
        #expect(model.error == nil)
        #expect(try await store.get(id: row.id) == nil)
    }

    @Test func rowActionsPreserveDraftAndDeleteOnlyTheirTarget() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let model = NotesModel(hub: hub, space: .work)
        let store = try #require(model.store)
        let first = try await store.save(WorkNote(title: "Editing"))
        let other = try await store.save(WorkNote(title: "Right clicked"))
        model.draft = first; model.draft?.text = "Unsaved text"
        await model.reload()
        await model.togglePin(other)
        #expect(try await store.get(id: other.id)?.pinned == true)
        #expect(model.draft?.text == "Unsaved text")
        let pinned = try #require(try await store.get(id: other.id))
        await model.toggleArchive(pinned)
        #expect(try await store.get(id: other.id)?.archived == true)
        let archived = try #require(try await store.get(id: other.id))
        model.batchSelection.insert(other.id)
        await model.remove(archived)
        #expect(model.error == nil)
        #expect(try await store.get(id: other.id) == nil)
        #expect(model.draft?.id == first.id && model.draft?.text == "Unsaved text")
        #expect(!model.batchSelection.contains(other.id))
        await model.togglePin(first)
        #expect(model.draft?.pinned == true)
        #expect(try await store.get(id: first.id)?.text == "Unsaved text")
        // A confirmation opened from an older row still uses the current editor version.
        await model.remove(first)
        #expect(model.error == nil && model.draft == nil)
        #expect(try await store.get(id: first.id) == nil)
    }

    @Test func deletingAStaleRowPreservesTheNewerNote() async throws {
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue))
        let model = NotesModel(hub: hub, space: .work)
        let store = try #require(model.store)
        let old = try await store.save(WorkNote(title: "Original"))
        var newer = old; newer.text = "Changed elsewhere"
        newer = try await store.save(newer)
        await model.remove(old)
        #expect(model.error != nil)
        #expect(try await store.get(id: old.id) == newer)
    }

    @Test func narrowNotesPagesAndToolsUseIsolatedData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = try DatabaseQueue(); try DatabaseBootstrap.prepareSpace(queue)
        let hub = Hub(spaceStore: SpaceStore(space: .work, databaseQueue: queue), captureDirectoryRoot: root)
        let store = try #require(hub.makeNoteStore(for: .work))
        var note = WorkNote(title: "Synthetic meeting / 合成会议")
        note.text = "Decisions, actions and open questions."
        note.transcript = "Synthetic transcript"
        note.segments = [.init(timestamp: 0, endTimestamp: 1, speaker: "A", text: note.transcript)]
        note.summaries = [NoteSummary(text: "## Decisions\n\n- Review next week")]
        var todo = NoteTodo(title: "Review synthetic draft"); todo.dueDate = Date(timeIntervalSince1970: 1_800_000_000)
        note.todos = [todo]
        let saved = try await store.save(note)
        let oldLanguage = LanguageManager.shared.currentLanguage
        defer { LanguageManager.shared.currentLanguage = oldLanguage }
        let snapshotDirectory = ProcessInfo.processInfo.environment["AGROOM_NOTES_SNAPSHOT_DIR"]
        for language in [AppLanguage.simplifiedChinese, .traditionalChinese, .english] {
            LanguageManager.shared.currentLanguage = language
            for tab in ["empty", "notes.text", "notes.transcript", "notes.summary", "notes.todos", "tools", "models", "archive", "workflow", "speech", "import"] + NotesSettingsView.Page.allCases.map({ "settings-" + $0.rawValue }) {
                let model = NotesModel(hub: hub, space: .work)
                model.draft = saved; model.notes = [saved]
                let view: AnyView
                switch tab {
                case "empty":
                    model.draft = nil
                    view = AnyView(NotesView(model: model))
                case let value where value.hasPrefix("settings-"):
                    view = AnyView(NotesSettingsView(model: model, page: NotesSettingsView.Page(rawValue: String(value.dropFirst(9))) ?? .transcription))
                case "tools": view = AnyView(NotesToolsView(model: model))
                case "models": view = AnyView(NotesLocalModelsView(model: model))
                case "archive": view = AnyView(NotesArchivePasswordView(model: model, importing: false))
                case "workflow":
                    let plan = NoteWorkflowPlan(note: saved,mediaID: nil,steps: [.transcription,.visual,.summary,.todos,.title],skipped: [])
                    view = AnyView(NotesWorkflowPreview(model: model,plan: plan))
                case "speech": view = AnyView(NoteSpeechPanel(model: model))
                case "import": view = AnyView(NoteFileImportPreview(model: model,package: .init(note: saved,media: [])))
                default: view = AnyView(NotesView(model: model, initialTab: tab))
                }
                let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false; window.contentView = host
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded(); window.displayIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(bitmap.pixelsWide > 0)
                if let snapshotDirectory {
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: snapshotDirectory).appendingPathComponent("notes-\(language.rawValue)-\(tab).png"))
                }
                window.close()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
