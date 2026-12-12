import Foundation

/// Keep the last finalized sample after ScreenCaptureKit releases the output.
public struct NoteScreenProgress {
    public init() {}
    var startedAt = Date()
    private var final: (duration: Double, bytes: Int64)?
    public mutating func finish(duration: Double, bytes: Int64) { final = (duration, bytes) }
    public func failure(now: Date, duration: Double, bytes: Int64) -> NoteStoreError? {
        if (final?.bytes ?? bytes) >= 96 * 1024 * 1024 { return .tooLarge }
        let seconds = final?.duration ?? duration
        if now.timeIntervalSince(startedAt) > 15 && !(seconds.isFinite && seconds > 0) { return .invalidContent }
        return nil
    }
    public static func shouldRotate(bytes: Int64) -> Bool { bytes >= 80 * 1024 * 1024 }
}
