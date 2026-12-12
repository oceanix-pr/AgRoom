import AgRoomCore
import ApplicationServices
import Foundation

struct ComputerPermissions: Equatable, Sendable {
    let accessibility: Bool
    let recording: Bool
    let monitoring: Bool

    static func current() -> Self {
        .init(accessibility: AXIsProcessTrusted(), recording: CGPreflightScreenCaptureAccess(),
              monitoring: CGPreflightListenEventAccess())
    }
    func require(_ tool: ComputerPlan.Tool) throws {
        if tool == .launch || tool == .listApps { return }
        guard accessibility else { throw InteractionError.missingAccessibility }
        if tool == .screenshot, !recording { throw InteractionError.missingScreenRecording }
        if tool == .act, !monitoring { throw InteractionError.missingInputMonitoring }
    }
}
