import AgRoomCore
import AppKit
import ScreenCaptureKit

extension OCRService {
    /// 从 NSImage 识别（兼容多表示格式）
    public static func recognize(nsImage: NSImage) throws -> String {
        guard let tiff = nsImage.tiffRepresentation else {
            throw OCRError.cannotLoadImage
        }
        return try recognize(imageData: tiff)
    }

    // MARK: - Screen Capture

    /// 屏幕录制权限预检（规范：调用前先 preflight）
    public static var screenCapturePermitted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 请求屏幕录制权限（异步，授权后需提示重启生效由 UI 处理）
    @discardableResult
    public static func requestScreenCapturePermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// 截取主显示器全屏（ScreenCaptureKit；需屏幕录制权限，调用前已 preflight）
    public static func captureMainDisplay() async throws -> CGImage {
        guard screenCapturePermitted else {
            throw OCRError.screenCaptureNotPermitted
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? content.displays.first else {
            throw OCRError.cannotLoadImage
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let width = CGDisplayPixelsWide(display.displayID)
        let height = CGDisplayPixelsHigh(display.displayID)
        guard width > 0, height > 0 else { throw OCRError.cannotLoadImage }
        let scale = min(1, Double(recognitionDimension) / Double(max(width, height)))
        config.width = max(1, Int(Double(width) * scale))
        config.height = max(1, Int(Double(height) * scale))
        config.showsCursor = false
        config.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}
