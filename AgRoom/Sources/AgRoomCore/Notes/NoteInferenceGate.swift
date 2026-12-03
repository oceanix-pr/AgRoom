import Foundation

/// Only resource ownership is shared. No model, audio, identity or space data is cached here.
actor NoteInferenceGate {
    static let shared = NoteInferenceGate()
    private final class WeakEngine {
        weak var value: NoteWhisperEngine?
        init(_ engine: NoteWhisperEngine) { value = engine }
    }
    private var engines: [ObjectIdentifier: WeakEngine] = [:]
    private var pressure: DispatchSourceMemoryPressure?

    func register(_ engine: NoteWhisperEngine) {
        engines = engines.filter { $0.value.value != nil }
        engines[ObjectIdentifier(engine)] = WeakEngine(engine)
        if pressure == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in Task { await self?.releaseUnusedModels() } }
            pressure = source
            source.resume()
        }
    }

    private func releaseUnusedModels() async {
        for engine in engines.values.compactMap(\.value) { await engine.releaseForMemoryPressure() }
    }

    private let gate = AsyncFairGate()
    func acquire() async throws -> AsyncFairGate.GateLease { try await gate.acquire() }
}
