import SwiftUI
import AVKit
import AgRoomCore

struct NoteMediaPlayer: View {
    let player: AVPlayer
    @Bindable var model: NotesModel
    @State private var playing = false

    var body: some View {
        let duration = model.playbackDuration
        VStack(spacing: 6) {
            HStack {
                Button {
                    if playing { player.pause() }
                    else { player.currentItem?.forwardPlaybackEndTime = .invalid; player.play() }
                } label: { Image(systemName: playing ? "pause.fill" : "play.fill") }
                    .buttonStyle(.borderless).accessibilityLabel(L.string(playing ? "notes.playback.pause" : "notes.play"))
                Slider(value: Binding(get: { min(duration, max(0, model.playbackTime)) }, set: { model.seek($0) }),
                       in: 0...max(0.001, duration)).disabled(duration <= 0).accessibilityLabel(L.string("notes.transcript.seek"))
                Text(Duration.seconds(model.playbackTime).formatted(.time(pattern: .minuteSecond)))
                Text("/")
                Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
            }.font(.caption).monospacedDigit()
            if model.waveformFailed {
                Text(L.string("notes.waveform.failed")).font(.caption).foregroundStyle(.secondary)
            } else if model.waveform.isEmpty {
                ProgressView().controlSize(.small).frame(height: 32)
            } else {
                GeometryReader { geometry in
                    Canvas { context, size in
                        let width = size.width / Double(model.waveform.count)
                        for (index, peak) in model.waveform.enumerated() {
                            let height = max(1, Double(peak) * size.height)
                            let rect = CGRect(x: Double(index) * width, y: (size.height - height) / 2, width: max(1, width - 1), height: height)
                            let elapsed = Double(index) * duration / Double(model.waveform.count) <= model.playbackTime
                            context.fill(Path(rect), with: .color(elapsed ? .accentColor : .secondary.opacity(0.65)))
                        }
                    }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged { value in
                        model.seek(min(1, max(0, value.location.x / max(1, geometry.size.width))) * duration)
                    })
                }.frame(height: 32).accessibilityLabel(L.string("notes.waveform"))
            }
        }.onReceive(player.publisher(for: \.timeControlStatus)) { playing = $0 != .paused }
    }
}
