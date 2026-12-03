import Foundation

/// One recognition backend per operation. The caller chooses cloud access explicitly.
public struct SpeechTranscriptionCoordinator: Sendable {
    private let recognizeFile: @Sendable (URL, String) async throws -> NoteTranscriptionChunk

    public func recognize(_ url: URL, locale: String) async throws -> NoteTranscriptionChunk {
        try Task.checkCancellation()
        return try await recognizeFile(url, locale)
    }

    public static let system = Self { url, locale in
        if NoteSystemSpeech.available, await NoteSystemSpeech.installed(locale: locale) {
            return try await NoteSystemSpeech.transcribe(url, locale: locale)
        }
        let result = try await TranscriptionService().legacyRecognition(at: url, locale: Locale(identifier: locale))
        return .init(text: result.text, segments: result.segments.map {
            NoteSegment(timestamp: $0.timestamp, endTimestamp: $0.endTimestamp, text: $0.text)
        })
    }

    public static func whisper(folder: URL) -> Self {
        let engine = NoteWhisperEngine(folder: folder)
        return Self { try await engine.transcribe(url: $0, locale: $1) }
    }

    public static func cloud(provider: CloudProvider, model: String) -> Self {
        Self { url, locale in
            let data = try NoteCaptureRecovery.read(url, maximum: 25 * 1024 * 1024)
            let result = try await provider.transcribeAudio(data, modelName: model, language: locale)
            return .init(text: result.text, segments: result.segments.map {
                NoteSegment(timestamp: $0.timestamp, endTimestamp: $0.endTimestamp, text: $0.text)
            })
        }
    }
}
