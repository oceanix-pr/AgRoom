import AppKit
import AgRoomCore

/// One independent host for each bundled library. Requests for the same library
/// are serialized across documents, with no shared formula, diagram or result cache.
@MainActor
final class MarkdownRasterizerPool {
    static let shared = MarkdownRasterizerPool()
    private let math = Slot(), mermaid = Slot()
    private let pressure: DispatchSourceMemoryPressure
    private var background: NSObjectProtocol?

    init() {
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.trimIdle() } }
        pressure.resume()
        background = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.trimIdle() } }
    }
    isolated deinit {
        pressure.cancel()
        if let background { NotificationCenter.default.removeObserver(background) }
        trimIdle()
    }
    func trimIdle() { math.trimIdle(); mermaid.trimIdle() }

    func render(_ key: MarkdownResourceKey, dark: Bool) async throws -> MarkdownRenderedResource {
        let slot: Slot
        switch key { case .math: slot = math; case .mermaid: slot = mermaid; case .image: throw MarkdownResourceError.invalid }
        let lease = try await slot.acquire()
        defer { slot.release(lease) }
        try Task.checkCancellation()
        return try await slot.renderer.render(key, dark: dark)
    }

    @MainActor private final class Slot {
        let renderer = MarkdownWebRenderer(reusingHost: true)
        private let gate = AsyncFairGate()
        private var expiry: Task<Void, Never>?
        private var closeWhenIdle = false

        func acquire() async throws -> AsyncFairGate.GateLease {
            expiry?.cancel()
            do { return try await gate.acquire() }
            catch {
                if gate.isIdle { trimIdle() }
                throw error
            }
        }

        func release(_ lease: AsyncFairGate.GateLease) {
            lease.release()
            guard gate.isIdle else { return }
            if closeWhenIdle { trimIdle(); return }
            expiry?.cancel()
            expiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, gate.isIdle else { return }
                renderer.close()
            }
        }

        func trimIdle() {
            expiry?.cancel()
            expiry = nil
            closeWhenIdle = !gate.isIdle
            if !closeWhenIdle { renderer.close() }
        }
    }
}
