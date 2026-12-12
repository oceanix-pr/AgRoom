import Foundation

/// Desktop failures contain only host-authored codes and counts, never window text or paths.
public struct ComputerDiagnostic: Error, LocalizedError, Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        case foregroundContextChanged, authorizationChanged, interactionEnded
        case pointerMoved, inputDetected, monitorLost, stopRequested
        case applicationNotInstalled, applicationNotRunning, ambiguousApplication, applicationIdentityChanged
        case applicationLaunchFailed, applicationLaunchUnconfirmed, activationFailed
        case windowUnavailable, windowMinimized, windowBoundsUnavailable, windowNotVisible
        case windowGeometryMismatch, ambiguousWindow, pinnedWindowChanged, windowListUnavailable
        case accessibilityReadFailed, displayTopologyChanged, observationChanged, focusChanged
        case windowOccluded, elementChanged, captureTargetUnavailable
        case backgroundUnsupported, targetInUse
    }

    public enum Stage: String, Codable, Sendable {
        case authorization, applicationLookup, applicationLaunch, windowLookup, windowBounds, windowMatch
        case accessibilityTree, displayLookup, beforeAction, afterAction, beforeCapture, afterCapture
        case capture, hitTest, focus, systemSettings, wallpaper, inputMonitoring
    }

    public let error: String
    public let reason: Reason
    public let stage: Stage
    public let ax_error: Int32?
    public let ax_operation: String?
    public let candidate_count: Int?
    public let system_error: Int?
    public let retry_automatically: Bool

    public init(_ reason: Reason, stage: Stage, error: InteractionError = .changedTarget,
                axError: Int32? = nil, operation: String? = nil, candidates: Int? = nil, systemError: Int? = nil) {
        self.error = error.rawValue; self.reason = reason; self.stage = stage
        ax_error = axError; ax_operation = operation; candidate_count = candidates; system_error = systemError
        retry_automatically = false
    }

    public var next_action: String {
        switch reason {
        case .backgroundUnsupported:
            "This action is not supported in background mode. Do not replay automatically. Request a separately approved mode=foreground computer_act with a fresh observation if foreground control is needed."
        case .targetInUse:
            "The target app is currently in front, so background actions are paused. Do not replay automatically. Either request a separately approved mode=foreground computer_act using the latest observation, or ask the user to switch away before retrying background actions."
        case .pointerMoved, .inputDetected, .monitorLost, .stopRequested, .interactionEnded:
            "Foreground interaction has ended for this turn. Stop all desktop and browser calls. Do not infer permission loss. Ask the user to check the last action before sending a new message. Never replay input."
        case .applicationNotRunning:
            "Request approval for computer_launch with the target bundle_id, then observe its window."
        case .applicationNotInstalled:
            "Verify the installed application's bundle_id. Do not guess a path or launch a substitute."
        case .applicationLaunchFailed, .applicationLaunchUnconfirmed:
            "Inspect whether the app opened before requesting another launch. Never automatically replay a launch."
        case .ambiguousApplication, .applicationIdentityChanged, .ambiguousWindow:
            "Ask the user to select one application instance or window, then request fresh approval."
        case .windowUnavailable, .windowMinimized, .windowNotVisible:
            "Ask the user to show or restore the target window, or request approval for computer_launch, then observe again."
        case .accessibilityReadFailed:
            "Report the AX operation and error code. Check whether the target app responds; do not infer missing permissions."
        case .authorizationChanged, .foregroundContextChanged:
            "Return to the owning conversation, inspect the application's current state and request fresh approval. Never automatically replay a launch or input."
        default:
            "Report this specific reason. Re-observe and obtain fresh approval before further actions; do not replay input."
        }
    }

    private enum CodingKeys: String, CodingKey {
        case error, reason, stage, status, ax_error, ax_operation, candidate_count, system_error, retry_automatically, next_action
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        error = try values.decode(String.self, forKey: .error)
        reason = try values.decode(Reason.self, forKey: .reason)
        stage = try values.decode(Stage.self, forKey: .stage)
        ax_error = try values.decodeIfPresent(Int32.self, forKey: .ax_error)
        ax_operation = try values.decodeIfPresent(String.self, forKey: .ax_operation)
        candidate_count = try values.decodeIfPresent(Int.self, forKey: .candidate_count)
        system_error = try values.decodeIfPresent(Int.self, forKey: .system_error)
        retry_automatically = false
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(error, forKey: .error)
        try values.encode(reason, forKey: .reason)
        try values.encode(stage, forKey: .stage)
        if stage == .inputMonitoring {
            // The deadline can resolve during or after dispatch, before a receipt is available.
            try values.encode(InteractionReceipt.uncertain, forKey: .status)
        }
        try values.encodeIfPresent(ax_error, forKey: .ax_error)
        try values.encodeIfPresent(ax_operation, forKey: .ax_operation)
        try values.encodeIfPresent(candidate_count, forKey: .candidate_count)
        try values.encodeIfPresent(system_error, forKey: .system_error)
        try values.encode(false, forKey: .retry_automatically)
        try values.encode(next_action, forKey: .next_action)
    }

    public var errorDescription: String? { try? InteractionEvidence.json(self) }
}

extension InteractionRun {
    /// Preserve the same cause for the in-flight action and later rejected calls.
    public func desktopTermination(at stage: ComputerDiagnostic.Stage) -> ComputerDiagnostic? {
        guard let endReason else { return nil }
        let reason: ComputerDiagnostic.Reason = switch endReason {
        case .contextEnded: .interactionEnded
        case .pointerMoved: .pointerMoved
        case .inputDetected: .inputDetected
        case .monitorLost: .monitorLost
        case .stopRequested: .stopRequested
        }
        return ComputerDiagnostic(reason, stage: stage, error: endReason == .contextEnded ? .expired : .interrupted)
    }

    public func checkDesktop(allowPaused: Bool = false) throws {
        try Task.checkCancellation()
        if let failure = desktopTermination(at: .authorization) { throw failure }
        if !allowPaused, isPaused { throw ComputerDiagnostic(.targetInUse, stage: .authorization) }
    }
}
