import SwiftUI
import AgRoomCore

struct NoteTranscriptJump: Identifiable {
    let id = UUID()
    let noteID: UUID
    let segmentID: UUID
    let query: String
}

struct NoteTranscriptOptions {
    var query = ""
    var editing = false
    var selectedMatch = 0

    func matches(_ segments: [NoteSegment]) -> [UUID] {
        guard !query.isEmpty else { return [] }
        return segments.filter { $0.text.localizedCaseInsensitiveContains(query) }.map(\.id)
    }
}

struct NoteTranscriptToolbar: View {
    @Bindable var model: NotesModel
    @Binding var options: NoteTranscriptOptions

    var body: some View {
        let matches = options.matches(model.draft?.segments ?? [])
        HStack(spacing: 6) {
            TextField(L.string("notes.transcript.find"), text: $options.query)
                .textFieldStyle(.roundedBorder).frame(minWidth: 65)
            if !options.query.isEmpty {
                Button { options.selectedMatch -= 1 } label: { Image(systemName: "chevron.up") }
                    .disabled(matches.isEmpty).help(L.string("notes.transcript.previous"))
                Button { options.selectedMatch += 1 } label: { Image(systemName: "chevron.down") }
                    .disabled(matches.isEmpty).help(L.string("notes.transcript.next"))
            }
            Button {
                options.editing.toggle()
                if !options.editing { Task { _ = await model.save() } }
            } label: { Image(systemName: options.editing ? "checkmark" : "pencil") }
                .accessibilityLabel(L.string("notes.transcript.edit"))
            if !options.editing {
                let label = L.string(model.selectedState?.hasTranscript == true ? "notes.retranscribe" : "notes.transcribe")
                let files = model.media.filter(\.isPlayable)
                if files.count > 1 {
                    Menu(label) { ForEach(files) { item in Button(item.name) { model.transcribe(item) } } }
                        .fixedSize().disabled(model.selectedState?.canTranscribe != true)
                } else {
                    Button(label) { if let file = files.first { model.transcribe(file) } }
                        .disabled(model.selectedState?.canTranscribe != true)
                }
                Button(L.string("notes.copy")) {
                    guard let note = model.draft else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(note.transcript.isEmpty ? note.segments.map(\.text).joined(separator: "\n") : note.transcript, forType: .string)
                }.disabled(model.selectedState?.hasTranscript != true)
            }
        }.controlSize(.small).disabled(model.busy || model.recording || model.selectedState?.isProcessing == true)
    }
}

struct NoteTranscriptView: View {
    @Bindable var model: NotesModel
    var jump: NoteTranscriptJump?
    var scrollTo: ((UUID) -> Void)?
    @Binding var options: NoteTranscriptOptions
    @State private var replacement = ""
    private var query: String { options.query }
    private var editing: Bool { options.editing }
    private var segments: [NoteSegment] { model.draft?.segments ?? [] }
    private var matches: [UUID] { options.matches(segments) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if editing && !segments.isEmpty {
                HStack {
                    TextField(L.string("notes.transcript.replacement"), text: $replacement)
                    Button(L.string("notes.transcript.replace")) { replace(all: false) }.disabled(matches.isEmpty)
                    Button(L.string("notes.transcript.replaceAll")) { replace(all: true) }.disabled(matches.isEmpty)
                }
            }
            if segments.isEmpty && editing {
                TextEditor(text: Binding(get: { model.draft?.transcript ?? "" }, set: { model.draft?.transcript = $0 })).readingBodyFont().frame(minHeight: 220)
            } else if segments.isEmpty {
                if let text = model.draft?.transcript, !text.isEmpty { Text(highlighted(text)).readingBodyFont().textSelection(.enabled) }
                else { Text(L.string("notes.transcript.empty")).readingBodyFont().foregroundStyle(.secondary) }
            } else {
                ScrollViewReader { proxy in
                    let scroll = scrollTo ?? { proxy.scrollTo($0, anchor: .center) }
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                            segmentRow(segment, index: index).id(segment.id)
                        }
                    }
                    .onChange(of: options.selectedMatch) {
                        guard !matches.isEmpty else { return }
                        let index = ((options.selectedMatch % matches.count) + matches.count) % matches.count
                        scroll(matches[index])
                    }
                    .onChange(of: query) { options.selectedMatch = 0; if let id = matches.first { scroll(id) } }
                    .task(id: jump?.id) {
                        guard let jump, jump.noteID == model.draft?.id else { return }
                        options.query = jump.query
                        scroll(jump.segmentID)
                    }
                }
            }
        }
    }
    private func segmentRow(_ segment: NoteSegment, index: Int) -> some View {
        let end = segment.endTimestamp ?? (index + 1 < segments.count ? segments[index + 1].timestamp : segment.timestamp + 3)
        let source = NoteMedia.playbackSource(model.draft?.transcriptMediaID, in: model.media)
        let playing = model.playbackMediaID != nil && model.playbackMediaID == source?.id && model.playbackTime >= segment.timestamp && model.playbackTime < end
        return HStack(alignment: .top, spacing: 12) {
            Button { model.playSegment(segment.timestamp, until: segment.endTimestamp, mediaID: model.draft?.transcriptMediaID) } label: {
                Text(Duration.seconds(segment.timestamp).formatted(.time(pattern: .minuteSecond))).monospacedDigit()
            }.buttonStyle(.borderless).help(L.string("notes.transcript.seek"))
                .disabled(source == nil)
            VStack(alignment: .leading, spacing: 6) {
                if editing {
                    TextField(L.string("notes.speaker"), text: Binding(get: { model.draft?.segments.first { $0.id == segment.id }?.speaker ?? "" }, set: { value in
                        guard let old = model.draft?.segments.first(where: { $0.id == segment.id })?.speaker else { return }
                        if let indices = model.draft?.segments.indices { for i in indices where model.draft?.segments[i].speaker == old { model.draft?.segments[i].speaker = value } }
                    })).font(.caption).frame(maxWidth: 180)
                    TextField(L.string("notes.transcript"), text: Binding(get: { model.draft?.segments.first { $0.id == segment.id }?.text ?? "" }, set: { value in
                        if let i = model.draft?.segments.firstIndex(where: { $0.id == segment.id }) { model.draft?.segments[i].text = value; synchronize() }
                    }), axis: .vertical).readingBodyFont()
                } else {
                    if !segment.speaker.isEmpty { Text(segment.speaker).font(.caption).foregroundStyle(.secondary) }
                    Text(highlighted(segment.text)).readingBodyFont().textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(10).background(playing ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }
    private func synchronize() { model.draft?.transcript = model.draft?.segments.map(\.text).joined(separator: "\n") ?? "" }
    private func replace(all: Bool) {
        guard !query.isEmpty, !matches.isEmpty else { return }
        let targets = all ? matches : [matches[((options.selectedMatch % matches.count) + matches.count) % matches.count]]
        guard let indices = model.draft?.segments.indices else { return }
        for index in indices where targets.contains(model.draft!.segments[index].id) {
            model.draft?.segments[index].text = model.draft!.segments[index].text.replacingOccurrences(of: query, with: replacement, options: .caseInsensitive)
        }
        synchronize()
    }
    private func highlighted(_ text: String) -> AttributedString {
        var value = AttributedString(text)
        guard !query.isEmpty else { return value }
        var start = value.startIndex
        while start < value.endIndex, let range = value[start...].range(of: query, options: .caseInsensitive) {
            value[range].backgroundColor = .yellow.opacity(0.4); start = range.upperBound
        }
        return value
    }
}
