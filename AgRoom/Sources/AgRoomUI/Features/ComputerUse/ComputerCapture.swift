import AgRoomCore
import CoreGraphics
import Foundation
import ScreenCaptureKit

protocol ComputerCaptureAdapter: Sendable {
    func frame(_ observation: ComputerObservation, plan: ComputerPlan) async throws -> InteractionCapture
}

/// Even for a display crop the filter includes only the authorized window.
struct ComputerCapture: ComputerCaptureAdapter {
    func frame(_ observation: ComputerObservation, plan: ComputerPlan) async throws -> InteractionCapture {
        guard observation.captureComplete else { throw InteractionError.unsafeCapture }
        try ComputerPermissions.current().require(.screenshot)
        try Task.checkCancellation()
        let target = observation.target
        // A callback may arrive after cancellation. Only an immutable framework snapshot
        // crosses this bridge and is discarded without touching any live session.
        struct Content: @unchecked Sendable { let snapshot: SCShareableContent }
        let delivered: Content = try await InteractionDeadline.bridge { finish in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: plan.display_id != nil) { content, _ in
                guard let content else { finish(.failure(InteractionError.unavailable)); return }
                finish(.success(Content(snapshot: content)))
            }
        }
        try Task.checkCancellation()
        let content = delivered.snapshot
        guard target.topology == (try ComputerAccessibility.topology().digest) else {
            throw ComputerDiagnostic(.displayTopologyChanged, stage: .capture)
        }
        // SCWindow.isOnScreen is not a minimization flag. Independent captures are
        // bracketed by pinned AXMinimized and geometry checks in ComputerAccessibility.
        guard let window = content.windows.first(where: { $0.windowID == target.window }),
              plan.display_id == nil || window.isOnScreen,
              window.owningApplication?.processID == target.pid, window.owningApplication?.bundleIdentifier == target.bundle else {
            throw ComputerDiagnostic(.captureTargetUnavailable, stage: .capture)
        }
        let filter: SCContentFilter
        let area: CGRect
        if let id = plan.display_id {
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw ComputerDiagnostic(.displayTopologyChanged, stage: .capture)
            }
            filter = SCContentFilter(display: display, including: [window])
            area = CGDisplayBounds(id)
        } else {
            filter = SCContentFilter(desktopIndependentWindow: window)
            area = target.bounds
        }
        let clip = plan.crop?.rect ?? target.bounds.intersection(area)
        guard area.isUsable, clip.isUsable, target.bounds.contains(clip), area.contains(clip) else {
            throw InteractionError.invalidCoordinates
        }
        let scale = Double(filter.pointPixelScale)
        guard scale.isFinite, scale > 0 else { throw InteractionError.unsafeCapture }
        let ratio = min(scale, Double(InteractionLimits.longEdge) / max(area.width, area.height))
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreShadowsDisplay = true
        config.width = max(1, Int((area.width * ratio).rounded(.down)))
        config.height = max(1, Int((area.height * ratio).rounded(.down)))
        try Task.checkCancellation()
        let image: CGImage = try await InteractionDeadline.bridge { finish in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                guard let image else { finish(.failure(InteractionError.unsafeCapture)); return }
                finish(.success(image))
            }
        }
        try Task.checkCancellation()
        guard observation.captureComplete else { throw InteractionError.unsafeCapture }
        try ComputerPermissions.current().require(.screenshot)
        return try autoreleasepool {
            let mapping = try InteractionFrame(bounds: area, width: image.width, height: image.height)
            let pixels = try mapping.pixels(for: clip)
            guard let cropped = image.cropping(to: pixels) else { throw InteractionError.unsafeCapture }
            let origin = try mapping.point(x: pixels.minX, y: pixels.minY)
            let aligned = CGRect(origin: origin, size: CGSize(width: pixels.width / mapping.scaleX, height: pixels.height / mapping.scaleY))
            return InteractionCapture(image: cropped, bounds: aligned, masks: observation.masks, sourceScale: scale,
                annotations: plan.annotate == true ? observation.tree.nodes.filter { aligned.contains($0.bounds) } : [], ocr: plan.ocr == true)
        }
    }
}
