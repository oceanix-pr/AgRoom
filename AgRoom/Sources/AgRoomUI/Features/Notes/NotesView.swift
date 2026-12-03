import SwiftUI
import AVKit
import ImageIO
import UniformTypeIdentifiers
import AgRoomCore
import MeetingDetailKit

struct NotesView: View {
    private struct ListQuery: Equatable { let search: String; let archived: Bool }
    @Bindable var model: NotesModel
    @Environment(\.globalSearchText) private var search
    @State private var settingsPage: NotesSettingsView.Page?
    @State private var showingTools = false
    @State private var showingDataSettings = false
    @State private var removingMedia: NoteMedia?
    @State private var transcriptOptions = NoteTranscriptOptions()
    @State private var showingAttachments = false
    @State private var previewVideo: NoteMedia?
    private let initialSection: String?
    @State private var meetingSection: MeetingSection = .transcript
    @State private var transcriptJump: NoteTranscriptJump?
    @State private var showingMetadata = false
    @State private var showingLanguages = false
    @State private var previewingFrame: NoteVisualFrame?
    @State private var deletingNote: WorkNote?
    @State private var reminder: NoteTodo?
    @State private var editingTodo: NoteTodo?
    @State private var collapsedMonths = Set<Date>()
    @State private var batchMode = false
    @State private var listWidth = SplitColumnWidth.snapshot(key: "agroom.notes.listWidth", defaultValue: 320, range: 240...480)


    init(model: NotesModel, initialTab: String? = nil) {
        self.model = model
        self.initialSection = initialTab
        self._meetingSection = State(initialValue: Self.meetingTab(initialTab))
    }

    var body: some View {
        GeometryReader { geo in
            let widths = SplitWidths.resolve(available: Double(geo.size.width), dividers: 1, columns: [
                .init(width: listWidth, range: 240...480),
                .init(width: 0, range: 360...(.infinity), flexible: true)
            ])
            HStack(spacing: 0) {
                noteList.frame(width: widths[0])
                SplitDivider(columnWidth: $listWidth, range: 240...480, persistKey: "agroom.notes.listWidth", direction: 1)
                Group {
                    if model.draft != nil { editor }
                    else {
                        ContentUnavailableView {
                            Label { Text(L.string("nav.notes")).font(MeetTypography.pageTitle) }
                                icon: { Image(systemName: "note.text") }
                        } description: {
                            Text(L.string("notes.empty")).readingBodyFont()
                        } actions: {
                            VStack(spacing: 10) {
                                ViewThatFits(in: .horizontal) {
                                    HStack { recordingActions }.fixedSize()
                                    VStack { recordingActions }
                                }
                                ViewThatFits(in: .horizontal) {
                                    HStack { importActions }.fixedSize()
                                    VStack { importActions }
                                }
                            }.disabled(model.busy || model.recording)
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .font(MeetTypography.control)
        .dropDestination(for: URL.self) { urls, _ in model.importDropped(urls); return !urls.isEmpty }
        .focusedSceneValue(\.notesMenuActions, NotesMenuActions(
            enabled: !model.busy && !model.recording,
            create: { model.captureDraft = QuickNoteCapture() },
            save: { Task { await model.saveCurrentEdits() } },
            importFile: { model.importFile() }, export: { model.export() }))
        .task { await model.loadTranscriptionSettings() }
        .onChange(of: search, initial: true) { _, value in model.search = value }
        .onChange(of: model.draft?.id) {
            showingLanguages = false
            transcriptOptions = NoteTranscriptOptions()
            previewingFrame = nil
            if let jump = transcriptJump, jump.noteID == model.draft?.id { meetingSection = .transcript }
            else { meetingSection = Self.meetingTab(initialSection); transcriptJump = nil }
        }
        .task(id: ListQuery(search: model.search, archived: model.archived)) { await model.reload() }
        .onDisappear { model.leave() }
        .sheet(item: $model.captureDraft) { draft in QuickNoteCaptureSheet(model: model, capture: draft) }
        .sheet(item: $model.pendingCleanup) { plan in NoteSourceCleanupPreview(model: model,plan: plan) }
        .sheet(item: $model.pendingMerge) { plan in NoteRecordingMergePreview(model: model,plan: plan) }
        .sheet(item: $model.pendingWorkflow) { plan in NotesWorkflowPreview(model: model, plan: plan) }
        .onChange(of: model.pendingWorkflow?.id) { if model.pendingWorkflow != nil { showingTools = false } }
        .sheet(isPresented: $showingAttachments) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L.string("notes.media")).font(MeetTypography.sectionTitle)
                    Spacer()
                    Button(L.string("notes.import")) { model.importFile() }
                    Button(L.string("notes.close")) { showingAttachments = false }
                }
                attachments
            }.padding(16).frame(minWidth: 480, minHeight: 300)
            .sheet(item: $previewVideo) { video in
                VStack {
                    if let player = model.player, model.playbackMediaID == video.id { VideoPlayer(player: player) }
                    else if let error = model.error { Text(error) } else { ProgressView() }
                    Button(L.string("notes.close")) { previewVideo = nil }.keyboardShortcut(.cancelAction)
                }.padding().frame(minWidth: 480, minHeight: 320)
            }
        }
        .sheet(isPresented: $showingMetadata) {
            VStack(alignment: .leading, spacing: 12) {
                TextField(L.string("notes.title"), text: binding(\.title))
                TextField(L.string("notes.tags"), text: binding(\.tags))
                if isMeeting { writtenContent }
                Button(L.string("notes.save")) { Task { if await model.save() { showingMetadata = false } } }
            }.padding(20).frame(width: 360)
        }
        .sheet(isPresented: $model.speechPanel) { NoteSpeechPanel(model: model) }
        .sheet(isPresented: Binding(get: { previewingFrame != nil }, set: { if !$0 { previewingFrame = nil } })) {
            if let frame = previewingFrame, let image = NSImage(data: frame.jpeg) {
                VStack {
                    Image(nsImage: image).resizable().scaledToFit()
                    HStack {
                        Text(Duration.seconds(frame.seconds).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                        Spacer()
                        Button(L.string("notes.close")) { previewingFrame = nil }.keyboardShortcut(.cancelAction)
                    }
                }.padding().frame(minWidth: 360, idealWidth: 640, minHeight: 220, idealHeight: 420)
            }
        }
        .sheet(item: $editingTodo) { todo in NoteTodoEditor(todo: todo) { updated in
            if let index = model.draft?.todos.firstIndex(where: { $0.id == todo.id }) {
                if let updated { model.draft?.todos[index] = updated } else { model.draft?.todos.remove(at: index) }
            }
        } }
        .sheet(isPresented: Binding(get: { settingsPage != nil }, set: { if !$0 { settingsPage = nil } })) {
            VStack(spacing: 0) {
                HStack {
                    Text(L.string("notes.settings.title")).font(MeetTypography.sectionTitle)
                    Spacer()
                    Button(L.string("notes.close")) { settingsPage = nil }
                }.padding(16)
                NotesSettingsView(model: model, page: settingsPage ?? .transcription)
            }.frame(width: 680, height: 720)
        }
        .sheet(isPresented: $showingDataSettings) { SettingsView(spaceScope: model.spaceScope, notesModel: model, initialTab: .data).frame(width: 960, height: 720) }
        .sheet(isPresented: $showingTools) { NotesToolsView(model: model, page: .operations) }
        .sheet(item: $model.imageSelection) { item in NoteImageEditor(selection: item, save: model.saveEditedImage, pin: model.pinImage) }
        .sheet(item: Binding(get: { showingTools ? nil : model.pendingImport }, set: { model.pendingImport = $0; if $0 == nil { model.protectedPackages = [] } })) { package in NoteImportPreview(model: model, package: package) }
        .confirmationDialog(L.string("notes.media.delete.confirm"), isPresented: Binding(get: { removingMedia != nil }, set: { if !$0 { removingMedia = nil } }), titleVisibility: .visible) {
            Button(L.string("notes.delete"), role: .destructive) { if let removingMedia { model.removeMedia(removingMedia) }; removingMedia = nil }
        }
        .alert(L.string("notes.error.title"), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button(L.string("notes.ok")) { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog(L.string("notes.delete.confirm"), isPresented: Binding(get: { deletingNote != nil }, set: { if !$0 { deletingNote = nil } }), titleVisibility: .visible) {
            if let note = deletingNote {
                Button(L.string("notes.delete"), role: .destructive) {
                    deletingNote = nil
                    Task { await model.remove(note) }
                }
            }
        } message: { Text(deletingNote?.title ?? "") }
        .confirmationDialog(L.string("notes.reminder.confirm"), isPresented: Binding(get: { reminder != nil }, set: { if !$0 { reminder = nil } }), titleVisibility: .visible) {
            if let reminder {
                Button(reminder.title) { model.sendReminder(reminder.id); self.reminder = nil }
            }
        }
    }

    private var monthGroups: [(month: Date, notes: [WorkNote])] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: model.notes) { calendar.dateInterval(of: .month, for: $0.createdAt)?.start ?? $0.createdAt }
        return groups.keys.sorted(by: >).map { month in
            (month, groups[month, default: []].sorted {
                if $0.pinned != $1.pinned { return $0.pinned }
                return $0.createdAt > $1.createdAt
            })
        }
    }

    @ViewBuilder private var recordingActions: some View {
        Button(L.string("notes.meeting.online"), systemImage: "video") { Task { await model.startMeeting(.mixed) } }
        Button(L.string("notes.meeting.inPerson"), systemImage: "mic") { Task { await model.startMeeting(.microphone) } }
    }

    @ViewBuilder private var importActions: some View {
        Button(L.string("notes.meeting.import.short"), systemImage: "square.and.arrow.down") { model.importMeetings() }
            .help(L.string("notes.meeting.import"))
        Button(L.string("notes.meeting.write"), systemImage: "square.and.pencil") { model.captureDraft = QuickNoteCapture() }
    }

    private var noteList: some View {
        let sameTitles = Dictionary(grouping: model.notes, by: \.title).values.filter { $0.count > 1 }
        let numbers = Dictionary(uniqueKeysWithValues: sameTitles.flatMap { group in
            group.sorted { $0.id.uuidString < $1.id.uuidString }.enumerated().map { ($0.element.id, $0.offset + 1) }
        })
        return VStack(spacing: 0) {
            HStack {
                Text(L.string("nav.notes")).font(MeetTypography.sectionTitle)
                Spacer()
                Button { model.captureDraft = QuickNoteCapture() } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel(L.string("notes.new")).help(L.string("notes.new"))
                Menu {
                    Button(L.string("notes.meeting.import")) { model.importMeetings() }
                    Button(L.string("notes.portability")) { showingTools = true }
                } label: { Image(systemName: "square.and.arrow.down") }.menuStyle(.borderlessButton).fixedSize().help(L.string("notes.meeting.import"))
                Menu {
                    Button(L.string("notes.import")) { model.importFile() }.disabled(model.draft == nil)
                    Button(L.string("notes.screenshot.selection")) { model.captureSelection() }.disabled(model.draft == nil)
                    Toggle(L.string("notes.archived"), isOn: $model.archived)
                    Toggle(L.string("notes.batch.select"), isOn: $batchMode)
                    Button(L.string("notes.paste.new")) { model.pasteNote() }
                    if !model.batchSelection.isEmpty {
                        Button(L.string("notes.sources.cleanup")) { model.planCleanup(ids: model.notes.filter { model.batchSelection.contains($0.id) }.map(\.id)) }
                        Button(L.string("notes.recordings.merge")) { model.planMerge() }.disabled(model.batchSelection.count < 2)
                    }
                    Button(L.string("notes.operations")) { showingTools = true }
                    Button(L.string("notes.settings.data")) { showingDataSettings = true }
                    Button(L.string("notes.settings.title")) { settingsPage = .transcription }
                    Button(L.string("notes.local.models")) { settingsPage = .models }
                    Button(L.string("notes.refresh")) { Task { await model.reload() } }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }.buttonStyle(.borderless).padding(14)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L.string("notes.search"), text: $model.search).textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).help(L.string("notes.search.clear"))
                }
            }.font(MeetTypography.listTitle).padding(9).background(.background, in: RoundedRectangle(cornerRadius: 9)).padding(.horizontal, 12).padding(.bottom, 10)
            if model.archived { Label(L.string("notes.archived"), systemImage: "archivebox").font(MeetTypography.secondary).foregroundStyle(.secondary).padding(.bottom, 8) }
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(monthGroups, id: \.month) { group in
                        Button {
                            if collapsedMonths.contains(group.month) { collapsedMonths.remove(group.month) }
                            else { collapsedMonths.insert(group.month) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: collapsedMonths.contains(group.month) && model.search.isEmpty ? "chevron.right" : "chevron.down").font(MeetTypography.caption)
                                Text(group.month, format: .dateTime.year().month(.wide)).font(MeetTypography.sectionTitle)
                                Spacer()
                                Text(group.notes.count, format: .number).font(MeetTypography.secondary).foregroundStyle(.secondary)
                            }.padding(.horizontal, 10).padding(.vertical, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if !collapsedMonths.contains(group.month) || !model.search.isEmpty {
                            ForEach(group.notes) { note in noteRow(note, number: numbers[note.id]) }
                        }
                    }
                    if model.hasMore { Button(L.string("notes.more")) { Task { await model.reload(more: true) } }.padding() }
                    if model.notes.isEmpty, !model.search.isEmpty { Text(L.string("notes.search.empty")).font(MeetTypography.listTitle).foregroundStyle(.secondary).padding(24) }
                }.padding(.horizontal, 10)
            }
        }.background(Color(nsColor: .controlBackgroundColor))
            .disabled(model.busy || model.recording)
            .task(id: model.notes.map(\.id)) { await model.loadListDurations() }

    }

    private func noteRow(_ note: WorkNote, number: Int?) -> some View {
        let selected = model.draft?.id == note.id
        let state = model.state(for: note)
        let status = Self.statusKey(state)
        let files = model.attachments(for: note)
        let recording = model.primaryMedia(files.filter(\.isPlayable), preferred: note.transcriptMediaID)
            ?? model.primaryMedia(files.filter { NoteMedia.isRecording($0.name) }, preferred: note.transcriptMediaID)
        let row = NoteRowPresentation(note: note, files: files, recording: recording, number: number)
        return HStack(spacing: 6) {
            if batchMode {
                Toggle(L.string("notes.batch.select"), isOn: Binding(get: { model.batchSelection.contains(note.id) }, set: {
                    if $0 { model.batchSelection.insert(note.id) } else { model.batchSelection.remove(note.id) }
                })).labelsHidden().toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 0) {
                Button { Task { await model.select(note) } } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: row.icon)
                                .foregroundStyle(selected ? Color.white : Color.accentColor)
                            Text(note.title).font(MeetTypography.listTitle(weight: .semibold)).lineLimit(1)
                            if let disambiguator = row.disambiguator { Text(disambiguator).font(MeetTypography.caption).monospacedDigit() }
                            if note.pinned { Image(systemName: "pin.fill").font(MeetTypography.caption) }
                            if let duration = row.duration { Spacer(minLength: 0); Text(duration).font(MeetTypography.secondary).monospacedDigit() }
                        }
                        if !row.preview.isEmpty { Text(row.preview).font(MeetTypography.secondary).lineLimit(2).multilineTextAlignment(.leading).opacity(0.85) }
                        HStack {
                            Text(L.string(status)).font(MeetTypography.secondary.weight(.medium)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(selected ? Color.white.opacity(0.18) : Color.accentColor.opacity(0.09), in: Capsule())
                            Spacer(minLength: 2)
                            Text(note.createdAt, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).opacity(0.7)
                        }
                    }.padding(10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel([L.string(row.typeKey), note.title, row.disambiguator, row.duration, row.preview,
                                         L.string(status)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，"))
                if let match = note.matchingSegment(model.search) {
                    Button {
                        Task {
                            await model.select(note)
                            guard model.draft?.id == note.id, model.spaceScope.selectedSpace == model.space,
                                  let segment = model.draft?.matchingSegment(model.search) else { return }
                            meetingSection = .transcript
                            transcriptJump = NoteTranscriptJump(noteID: note.id, segmentID: segment.id, query: model.search)
                            model.playSegment(segment.timestamp, mediaID: model.draft?.transcriptMediaID)
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "waveform")
                            Text(Duration.seconds(match.timestamp).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
                            Text(match.text).lineLimit(2)
                        }.font(MeetTypography.secondary).padding(.horizontal, 10).padding(.bottom, 8)
                    }.buttonStyle(.plain).help(L.string("notes.transcript.seek"))
                }
            }
        }.foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .contextMenu {
                Button(L.string("notes.open")) { Task { await model.select(note) } }
                Button(L.string("notes.pipeline")) {
                    Task {
                        await model.select(note)
                        if model.draft?.id == note.id { model.enqueueWorkflow(mediaID: nil) }
                    }
                }.disabled(!state.canProcess)
                Button(L.string(note.pinned ? "notes.unpin" : "notes.pin")) { Task { await model.togglePin(note) } }
                Button(L.string(note.archived ? "notes.unarchive" : "notes.archive")) { Task { await model.toggleArchive(note) } }
                Divider()
                Button(L.string("notes.export")) { model.export(note) }
                Button(L.string("notes.sources.cleanup")) { model.planCleanup(ids: [note.id]) }
                Divider()
                Button(L.string("notes.delete"), role: .destructive) { deletingNote = note }
            }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let note = model.draft {
                    let kind = NoteRowPresentation.kind(note.entryType, image: model.attachments(for: note).contains(where: \.isImage))
                    Image(systemName: kind.icon).foregroundStyle(Color.accentColor).accessibilityLabel(L.string(kind.typeKey))
                }
                Text(model.draft?.title ?? "").font(MeetTypography.pageTitle).textSelection(.enabled)
                Spacer()
                Menu {
                    if isMeeting { Button(L.string("notes.text")) { showingMetadata = true } }
                    Button(L.string("notes.title")) { showingMetadata = true }
                    Button(L.string("notes.tags")) { showingMetadata = true }
                    Toggle(L.string("notes.pin"), isOn: binding(\.pinned))
                    Toggle(L.string("notes.archived"), isOn: binding(\.archived))
                    Button(L.string("notes.media")) { showingAttachments = true }
                    Button(L.string("notes.entry.languages")) { showingLanguages = true }
                    Button(L.string("notes.record")) { model.toggleRecording() }
                    Picker(L.string("notes.capture.source"), selection: $model.captureMode) {
                        ForEach(NoteCaptureMode.allCases, id: \.self) { Text(L.string("notes.capture." + $0.rawValue)).tag($0) }
                    }
                    Button(L.string("notes.save")) { Task { _ = await model.saveCurrentEdits() } }
                    Button(L.string("notes.export")) { model.export() }
                    Button(L.string("notes.knowledge")) { model.publishKnowledge() }
                    Button(L.string("notes.sources.cleanup")) { if let id = model.draft?.id { model.planCleanup(ids: [id]) } }
                    Button(L.string("notes.print")) { model.printNote() }
                    Button(L.string("notes.screenshot")) { model.screenshot() }
                    Button(L.string("notes.transcription.settings")) { settingsPage = .transcription }
                    Button(L.string("notes.settings.prompts")) { settingsPage = .prompts }
                    Button(L.string("notes.subtitles")) { model.exportSubtitles() }.disabled(model.draft?.segments.isEmpty != false)
                    Button(L.string("notes.speech.export")) { model.speechPanel = true }
                    Button(L.string("notes.title.polish")) { model.polishTitle() }
                    Button(L.string("notes.speak")) { model.speak() }
                    Divider()
                    Button(L.string("notes.delete"), role: .destructive) { deletingNote = model.draft }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize().accessibilityLabel(L.string("notes.actions")).help(L.string("notes.actions"))
                    .popover(isPresented: $showingLanguages) {
                        let choices = binding(\.languages)
                        NoteEntryLanguagePicker(languages: Binding(get: { choices.wrappedValue ?? NoteEntryLanguages() },
                            set: { choices.wrappedValue = $0 }), systemSpeech: model.transcriptionEngine == "system")
                            .padding().frame(minWidth: 300)
                    }
            }.disabled(model.busy || model.recording).padding(16)
            Divider()
            if model.recording {
                HStack {
                    Button(L.string("notes.stop")) { model.toggleRecording() }
                    Label(L.string("notes.recording"), systemImage: "record.circle").foregroundStyle(.red)
                    if model.captureMode != .system {
                        Button(L.string(model.microphoneMuted ? "notes.mic.unmute" : "notes.mic.mute")) { model.toggleMicrophoneMute() }
                    }
                }.padding(8)
            }
            if model.busy {
                HStack { ProgressView().controlSize(.small); Text(model.transcriptionProgress ?? L.string("notes.processing")); Button(L.string("notes.cancel")) { model.cancel() } }.padding(10)
            }
            if isMeeting {
                meetingDetail.id(model.draft?.id)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            sourceContent.id("notes.text")
                            Divider()
                            summaries.id("notes.summary")
                            Divider()
                            todos.id("notes.todos")
                        }.frame(maxWidth: 760).padding(24).frame(maxWidth: .infinity)
                    }
                    .onAppear {
                        if let initialSection, ["notes.summary", "notes.todos"].contains(initialSection) {
                            proxy.scrollTo(initialSection, anchor: .top)
                        }
                    }
                }.id(model.draft?.id)
            }
        }.background(.background)
    }

    private var processingDisabled: Bool { model.busy || model.recording || model.selectedState?.isProcessing == true }
    private var isMeeting: Bool { model.draft.map { $0.entryType != .note } ?? false }

    private static func statusKey(_ state: NoteEntryState) -> String {
        if state.isProcessing { return "notes.processing" }
        if state.hasTodos { return "notes.status.todos" }
        if state.hasSummary { return "notes.status.summary" }
        if state.hasTranscript { return "notes.status.transcribed" }
        return state.entryType == .note ? "notes.status.raw" : "notes.status.untranscribed"
    }

    private static func key(_ section: MeetingSection) -> String {
        switch section {
        case .transcript: "notes.transcript"
        case .summary: "notes.summary.heading"
        case .visual: "notes.tab.visual"
        }
    }

    private static func meetingTab(_ key: String?) -> MeetingSection {
        if key == "notes.summary" || key == "notes.todos" { return .summary }
        return MeetingSection.allCases.first { Self.key($0) == key } ?? .transcript
    }

    private var meetingDetail: some View {
        let recordings = model.media.filter(\.isPlayable)
        let source = NoteMedia.playbackSource(model.draft?.transcriptMediaID, in: recordings)
        return MeetingDetail(selection: $meetingSection, professional: model.professionalMode, hasVideoAttachment: model.hasVideoAttachment,
                             navigationLabel: L.string("notes.section"), title: { L.string(Self.key($0)) }) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if recordings.count > 1 {
                        Menu(L.string("notes.play")) { ForEach(recordings) { item in Button(item.name) { model.play(item) } } }
                    }
                    if let state = model.selectedState { Text(L.string(Self.statusKey(state))).font(MeetTypography.secondary) }
                    Spacer()
                    oneClickButton
                }
                if let player = model.player { NoteMediaPlayer(player: player, model: model) }
                else if !recordings.isEmpty {
                    if let error = model.error { Text(error).foregroundStyle(.secondary) }
                    else { ProgressView().controlSize(.small) }
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
        } content: { section, proxy in
            switch section {
            case .transcript:
                if source == nil, model.draft?.segments.isEmpty == false {
                    if recordings.isEmpty { Text(L.string("notes.source.unavailable")).foregroundStyle(.secondary) }
                    else {
                        Menu(L.string("notes.source.choose")) {
                            ForEach(recordings) { item in
                                Button(item.name) {
                                    model.draft?.transcriptMediaID = item.id
                                    model.draft?.preserveAudioSources(in: recordings)
                                    Task { if await model.save() { await model.loadFrames() } }
                                }
                            }
                        }.fixedSize().disabled(model.busy || model.recording)
                    }
                }
                NoteTranscriptView(model: model, jump: transcriptJump, scrollTo: { proxy.scrollTo($0, anchor: .center) }, options: $transcriptOptions)
                    .disabled(model.busy || model.recording)
            case .summary:
                summaries
                Divider()
                todos
            case .visual:
                if let video = recordings.first(where: { NoteMedia.isVideo($0.name) }) {
                    if model.playbackMediaID == video.id, let player = model.player { VideoPlayer(player: player).frame(height: 200) }
                    else { Button(L.string("notes.play"), systemImage: "play.rectangle") { model.play(video) } }
                    Button(L.string("notes.visual"), systemImage: "film") { model.analyzeVisuals(video) }.disabled(processingDisabled)
                }
                visualNotes
            }
        } footer: { section in
            if section == .transcript {
                Divider()
                NoteTranscriptToolbar(model: model, options: $transcriptOptions).padding(.horizontal, 16).padding(.vertical, 8)
            }
        }.onChange(of: model.media.map(\.id), initial: true) { model.preparePlayback() }
    }

    private var oneClickButton: some View {
        Button(L.string("notes.pipeline"), systemImage: "wand.and.stars") { model.enqueueWorkflow(mediaID: nil) }
            .disabled(model.selectedState?.canProcess != true || processingDisabled)
    }

    private var sourceContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L.string("notes.source"), systemImage: "doc.text").font(MeetTypography.sectionTitle).foregroundStyle(.secondary)
            writtenContent
            if model.selectedState?.hasTranscript == true {
                Text(L.string("notes.transcript")).font(MeetTypography.sectionTitle)
                NoteTranscriptView(model: model, jump: transcriptJump, options: $transcriptOptions)
                NoteTranscriptToolbar(model: model, options: $transcriptOptions)
            }
            ForEach(model.media.filter(\.isImage)) { item in
                if let id = model.draft?.id {
                    NoteInlineImage(model: model, noteID: id, media: item)
                }
            }
            ForEach(model.media.filter { !$0.isImage }) { item in
                if item.isPlayable { Button(item.name, systemImage: "play.circle") { model.play(item) } }
                else { Label(item.name, systemImage: "paperclip") }
            }
            if let player = model.player { NoteMediaPlayer(player: player, model: model) }
            if model.draft?.visualNotes?.isEmpty == false || !model.frames.isEmpty { visualNotes }
        }.disabled(model.busy || model.recording)
    }

    @ViewBuilder private var writtenContent: some View {
        if let note = model.draft {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L.string("notes.text")).font(MeetTypography.sectionTitle)
                    Spacer()
                    if model.bodyEdit?.noteID == note.id {
                        Button(L.string("notes.cancel")) { model.bodyEdit = nil }
                        Button(L.string("notes.save")) { Task { await model.saveCurrentEdits() } }
                            .disabled(model.bodyEdit?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false)
                    } else {
                        Button(L.string("notes.copy")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(note.text, forType: .string)
                        }.disabled(note.text.isEmpty)
                        Button(L.string("common.edit")) { model.beginBodyEdit() }
                    }
                }.controlSize(.small)
                if model.bodyEdit?.noteID == note.id {
                    TextEditor(text: Binding(get: { model.bodyEdit?.text ?? "" }, set: {
                        if model.bodyEdit?.noteID == note.id { model.bodyEdit?.text = $0 }
                    })).readingBodyFont().frame(height: 200).accessibilityLabel(L.string("notes.text"))
                } else if !note.text.isEmpty {
                    MarkdownView(text: note.text, documentID: note.id.uuidString, preservesSoftLineBreaks: true)
                }
            }
        }
    }


    private var visualNotes: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L.string("notes.visual"), systemImage: "film").font(MeetTypography.sectionTitle)
            if !model.frames.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(model.frames.enumerated()), id: \.offset) { _, frame in
                            let file = model.draft?.visualMediaID.flatMap { id in model.media.first { $0.id == id && NoteMedia.isRecording($0.name) } }
                            Button {
                                if let file { model.playSegment(frame.seconds, mediaID: file.id) }
                                else { previewingFrame = frame }
                            } label: {
                                VStack {
                                    if let image = NSImage(data: frame.jpeg) { Image(nsImage: image).resizable().scaledToFit().frame(width: 130,height: 78) }
                                    Text(Duration.seconds(frame.seconds).formatted(.time(pattern: .minuteSecond))).font(.caption)
                                }
                            }.buttonStyle(.plain).help(L.string(file == nil ? "notes.open" : "notes.transcript.seek"))
                        }
                    }
                }
            }
            if let text = model.draft?.visualNotes, !text.isEmpty { MarkdownView(text: text) }
            else { Text(L.string("notes.visual.empty")).foregroundStyle(.secondary) }
        }
    }

    private var summaries: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(L.string("notes.summary.heading"), systemImage: "sparkles").font(MeetTypography.sectionTitle)
                Spacer()
                Button(L.string("notes.summarize")) { model.summarize() }.disabled(model.selectedState?.canSummarize != true || processingDisabled)
            }.controlSize(.small)
            if !model.partialSummary.isEmpty {
                MarkdownView(text: model.partialSummary)
            }
            if let summary = model.draft?.currentSummary {
                MarkdownView(text: summary.text, documentID: summary.id.uuidString)
                Text(summary.date, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.tertiary)
                DisclosureGroup(L.string("notes.summary.history")) {
                    ForEach((model.draft?.summaries ?? []).reversed()) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.date, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.secondary)
                            TextEditor(text: Binding(get: { model.draft?.summaries.first { $0.id == item.id }?.text ?? item.text }, set: { value in
                                if let index = model.draft?.summaries.firstIndex(where: { $0.id == item.id }) { model.draft?.summaries[index].text = value }
                            })).readingBodyFont().frame(height: 160)
                        }.padding(.vertical, 8)
                    }
                }
            } else {
                let message = model.selectedState?.canSummarize == true ? "notes.summary.empty" :
                    (isMeeting ? "notes.summary.needsTranscript" : "notes.summary.needsText")
                Text(L.string(message)).readingBodyFont().foregroundStyle(.secondary)
            }


        }.disabled(model.busy || model.recording)
    }

    private var todos: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(L.string("notes.todos"), systemImage: "checklist").font(MeetTypography.sectionTitle)
                if let items = model.draft?.todos, !items.isEmpty {
                    Text(L.string("notes.sent") + " \(items.filter { $0.reminderID != nil }.count)/\(items.count)")
                        .font(MeetTypography.secondary).foregroundStyle(.green).help(L.string("notes.sent"))
                }
                Spacer()
                if model.selectedState?.canSplitTodos == true {
                    Button(L.string("notes.extract"), systemImage: "checklist") { model.summarize(todos: true) }
                        .controlSize(.small).disabled(processingDisabled)
                }
                if !isMeeting { oneClickButton.controlSize(.small) }
                Button { model.draft?.todos.append(NoteTodo(title: L.string("notes.newTodo"))) } label: { Image(systemName: "plus.circle") }.help(L.string("notes.addTodo")).buttonStyle(.plain)
            }
            if model.draft?.todos.isEmpty != false {
                Text(L.string(model.selectedState?.canSplitTodos == true ? "notes.todos.empty" : "notes.todos.needsSummary"))
                    .readingBodyFont().foregroundStyle(.secondary)
            }
            ForEach(model.draft?.todos ?? []) { todo in
                HStack(alignment: .top, spacing: 12) {
                    Toggle(L.string("notes.todo.completed"), isOn: todoBinding(todo, \.completed, fallback: false)).labelsHidden().toggleStyle(.checkbox).padding(.top, 3)
                    VStack(alignment: .leading, spacing: 6) {
                        TextField(L.string("notes.newTodo"), text: todoBinding(todo, \.title, fallback: "")).textFieldStyle(.plain).readingBodyFont().fontWeight(.semibold).strikethrough(todo.completed)
                        if let notes = todo.notes, !notes.isEmpty { Text(notes).readingBodyFont().foregroundStyle(.secondary) }
                        if let quote = todo.evidenceQuote { Text(quote).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                        if let seconds = todo.sourceTimestamp {
                            Button(L.string("notes.todo.source")) { model.playSegment(seconds, mediaID: todo.sourceMediaID) }
                                .font(.caption).disabled(NoteMedia.playbackSource(todo.sourceMediaID, in: model.media) == nil)
                        }
                        if let due = todo.dueDate { Text(due, format: .dateTime.month().day().hour().minute()).font(MeetTypography.secondary).foregroundStyle(.orange) }
                        else if let phrase = todo.datePhrase { Text(phrase).font(MeetTypography.secondary).foregroundStyle(.orange) }
                        HStack {
                            if let owner = todo.owner, !owner.isEmpty { Label(owner, systemImage: "person").font(MeetTypography.secondary).foregroundStyle(.secondary) }
                            Spacer()
                            Button(L.string(todo.reminderID == nil ? "notes.reminder" : "notes.sent")) { reminder = model.draft?.todos.first { $0.id == todo.id } }.disabled(todo.reminderID != nil).controlSize(.small)
                        }
                    }
                    Button { editingTodo = model.draft?.todos.first { $0.id == todo.id } } label: { Image(systemName: "slider.horizontal.3") }.buttonStyle(.plain).help(L.string("notes.todo.details"))
                }.padding(16).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            }
        }.disabled(model.busy || model.recording)
    }

    private func todoBinding<Value>(_ todo: NoteTodo, _ path: WritableKeyPath<NoteTodo, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { model.draft?.todos.first { $0.id == todo.id }?[keyPath: path] ?? fallback }, set: { value in
            if let index = model.draft?.todos.firstIndex(where: { $0.id == todo.id }) { model.draft?.todos[index][keyPath: path] = value }
        })
    }

    private var attachments: some View {
        List(model.media) { item in
            HStack {
                VStack(alignment: .leading) {
                    Text(item.name).font(MeetTypography.listTitle).lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.byteCount), countStyle: .file)).font(MeetTypography.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    if OCRService.supportedExtensions.contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
                        Button(L.string("notes.ocr")) { model.ocr(item) }
                        Button(L.string("notes.ocr.pin")) { model.pinOCR(item) }
                        Button(L.string("notes.image.edit")) { model.editImage(item) }
                        Button(L.string("notes.visual")) { model.analyzeVisuals(item) }
                    } else if NoteMedia.isRecording(item.name) {
                        Button(L.string("notes.transcribe")) { model.transcribe(item) }.disabled(model.selectedState?.canTranscribe != true || processingDisabled)
                        Button(L.string("notes.speakers")) { model.analyzeSpeakers(item) }
                            .disabled(model.draft?.segments.isEmpty != false || NoteMedia.playbackSource(model.draft?.transcriptMediaID, in: model.media)?.id != item.id)
                        Button(L.string("notes.pipeline")) { model.enqueueWorkflow(mediaID: item.id) }.disabled(model.selectedState?.canProcess != true || processingDisabled)
                    }
                    if ["mp4", "mov", "m4v"].contains(URL(fileURLWithPath: item.name).pathExtension.lowercased()) {
                        Button(L.string("notes.visual")) { model.analyzeVisuals(item) }
                    }
                } label: { Image(systemName: "ellipsis.circle") }.fixedSize().help(L.string("notes.actions"))
                if item.isPlayable {
                    Button {
                        model.play(item)
                        if NoteMedia.isVideo(item.name) { previewVideo = item }
                    } label: { Image(systemName: "play.circle") }.help(L.string("notes.play"))
                }
                Button { model.exportMedia(item) } label: { Image(systemName: "square.and.arrow.up") }.help(L.string("notes.export"))
                Button(role: .destructive) { removingMedia = item } label: { Image(systemName: "trash") }
            }
        }
    }

    private func binding<T>(_ path: WritableKeyPath<WorkNote, T>) -> Binding<T> {
        let noteID = model.draft?.id
        let fallback = (model.draft ?? WorkNote(title: ""))[keyPath: path]
        // SwiftUI may evaluate the outgoing editor after deletion clears the draft.
        // Its bindings must also ignore late writes after another note is selected.
        return Binding(get: {
            guard model.draft?.id == noteID else { return fallback }
            return model.draft?[keyPath: path] ?? fallback
        }, set: {
            guard model.draft?.id == noteID else { return }
            model.draft?[keyPath: path] = $0
        })
    }
}

private struct QuickNoteCaptureSheet: View {
    @Bindable var model: NotesModel
    @State var capture: QuickNoteCapture
    @State private var choosingImage = false
    @State private var imageError: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.string("notes.meeting.write")).font(MeetTypography.pageTitle)
            TextEditor(text: $capture.text).readingBodyFont().frame(minHeight: 160)
                .accessibilityLabel(L.string("notes.text")).focused($focused)
            HStack {
                Button(L.string("notes.capture.pasteImage"), systemImage: "photo.on.rectangle") { pasteImage() }
                Button(L.string("notes.capture.insertImage"), systemImage: "photo.badge.plus") { choosingImage = true }
            }
            if let data = capture.image, let image = NSImage(data: data) {
                HStack {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 120, maxHeight: 90)
                    Text(capture.imageName).lineLimit(1)
                    Button(L.string("notes.delete"), systemImage: "xmark.circle") { capture.image = nil }
                        .labelStyle(.iconOnly)
                }
            }
            if let imageError { Text(imageError).foregroundStyle(.secondary) }
            if let error = model.error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L.string("notes.cancel")) { model.captureDraft = nil }.keyboardShortcut(.cancelAction)
                Button(L.string("common.create")) { Task { await model.create(capture) } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!capture.canCreate)
            }
        }.padding(20).frame(width: 480).disabled(model.busy).interactiveDismissDisabled(model.busy)
            .onAppear { focused = true }
            .onPasteCommand(of: [.image]) { _ in pasteImage() }
            .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { result in
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                          size <= NoteStore.maximumMediaBytes,
                          capture.setImage(try Data(contentsOf: url, options: .mappedIfSafe), name: url.lastPathComponent) else {
                        throw NoteStoreError.invalidContent
                    }
                    imageError = nil
                } catch let error as CocoaError where error.code == .userCancelled {
                    imageError = nil
                } catch { imageError = L.string("notes.capture.imageUnavailable") }
            }
    }

    private func pasteImage() {
        imageError = capture.pasteImage(from: .general) ? nil : L.string("notes.capture.imageUnavailable")
    }
}

struct NoteRowPresentation {
    let typeKey: String
    let icon: String
    let preview: String
    let duration: String?
    let disambiguator: String?

    static func kind(_ type: NoteEntryType, image: Bool) -> (typeKey: String, icon: String) {
        switch type {
        case .note: image ? ("notes.kind.image", "photo") : ("notes.kind.text", "note.text")
        case .audio: ("notes.kind.audio", "waveform")
        case .video: ("notes.kind.video", "film")
        }
    }

    init(note: WorkNote, files: [NoteMedia], recording: NoteMedia?, number: Int?) {
        let image = files.first(where: \.isImage)
        (typeKey, icon) = Self.kind(note.entryType, image: image != nil)
        switch note.entryType {
        case .note:
            var body: [String] = []
            note.text.enumerateLines { line, stop in
                let line = line.trimmingCharacters(in: .whitespaces)
                if !line.isEmpty { body.append(line) }
                stop = body.count == 3
            }
            let lines = body.count > 1 && body.first == note.title ? body.dropFirst() : body[...]
            preview = lines.isEmpty ? files.compactMap(\.textPreview).first ?? image?.name ?? files.first?.name ?? "" :
                String(lines.prefix(2).joined(separator: "\n").prefix(160))
            duration = nil
        case .audio, .video:
            let transcript = note.segments.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.text ?? note.transcript
            preview = transcript.isEmpty ? recording?.name ?? "" : String(transcript.prefix(160))
            duration = recording?.duration.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) }
        }
        disambiguator = number.map { "#\($0)" }
    }
}

/// Loads only the selected note's image and decodes a thumbnail for the reading area.
private struct NoteInlineImage: View {
    let model: NotesModel
    let noteID: UUID
    let media: NoteMedia
    @State private var preview: NSImage?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(media.name, systemImage: "photo").font(MeetTypography.secondary).foregroundStyle(.secondary).lineLimit(1)
            if let preview {
                Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 360).frame(maxWidth: .infinity)
            } else if failed {
                Text(L.string("notes.image.preview.error")).font(MeetTypography.secondary).foregroundStyle(.secondary)
            } else { ProgressView().frame(maxWidth: .infinity).padding() }
        }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .task(id: media.id) {
                do {
                    let data = try await model.imageData(noteID: noteID, mediaID: media.id)
                    try Task.checkCancellation()
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceThumbnailMaxPixelSize: 1600,
                            kCGImageSourceCreateThumbnailWithTransform: true
                          ] as CFDictionary) else { failed = true; return }
                    preview = NSImage(cgImage: cgImage, size: .zero)
                } catch { if !Task.isCancelled { failed = true } }
            }
    }
}
