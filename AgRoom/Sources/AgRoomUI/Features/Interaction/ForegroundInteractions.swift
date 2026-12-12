import AgRoomCore
import Foundation

/// Owned by ChatRunContext. No session service survives in the hub or a process singleton.
final class ForegroundInteractions: Sendable {
    @TaskLocal static var current: ForegroundInteractions?
    let run: InteractionRun
    let images: InteractionImages
    let imageSupport: InteractionImageSupport
    var modelSupportsImages: Bool { imageSupport.supportsImages }
    let preview = ComputerPreview()
    let desktopCursor = ComputerDesktopCursor()
    let targetWatch = ComputerTargetWatch()
    let browser = BrowserInteractionSnapshotCache()
    let desktop: ComputerSession
    let desktopEnabled: Bool
    private let pressure: Pressure

    let isCurrent: @MainActor @Sendable () -> Bool

    init(owner: InteractionOwner, desktopEnabled: Bool, modelSupportsImages: Bool = true, desktop: ComputerSession = ComputerSession(),
         isCurrent: (@MainActor @Sendable () -> Bool)? = nil) {
        self.isCurrent = isCurrent ?? { BrowserService.isForeground(owner.space) }
        let run = InteractionRun(owner: owner)
        let support = InteractionImageSupport(modelSupportsImages)
        self.imageSupport = support
        let images = InteractionImages(run: run, preview: preview, imageSupport: support)
        self.images = images
        self.run = run
        self.desktop = desktop
        self.desktopEnabled = desktopEnabled
        let pressure = Pressure(images)
        self.pressure = pressure
        run.register(UUID()) { [browser, desktop, preview, desktopCursor, targetWatch] in
            Task { @MainActor in preview.clear(); desktopCursor.hideImmediately(); targetWatch.stop() }
            desktop.invalidate()
            pressure.cancel()
            browser.invalidate()
            Task { await images.clear() }
        }
    }

    @MainActor func acceptObservation(_ fresh: ComputerObservation) throws {
        try run.check(allowPaused: true)
        guard isCurrent() else { throw InteractionError.expired }
        if fresh.target_in_front { pauseControl() }
        else if run.isPaused { resumeControl() }
        desktop.replace(fresh)
        targetWatch.observe(fresh.target.pid, context: self)
        preview.observe(id: fresh.observation_id, target: fresh.target.bundle, bounds: fresh.target.bounds,
                        controls: fresh.tree.nodes.map(\.bounds), run: run)
    }

    @MainActor func pauseControl() {
        run.pauseControl()
        BrowserService.refreshControls(for: run)
        desktop.replace(nil)
        browser.clearSnapshots()
        preview.setPhase("paused")
    }
    @MainActor func resumeControl() {
        guard run.active, isCurrent() else { return }
        desktop.replace(nil)
        browser.clearSnapshots()
        run.resumeControl()
        BrowserService.refreshControls(for: run)
        preview.setPhase("ready")
    }
    func revoke() { run.revoke() }
    deinit { run.revoke() }

    private final class Pressure: @unchecked Sendable {
        private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        init(_ images: InteractionImages) {
            source.setEventHandler { [weak images] in Task { await images?.clear() } }
            source.resume()
        }
        func cancel() { source.cancel() }
    }
}
