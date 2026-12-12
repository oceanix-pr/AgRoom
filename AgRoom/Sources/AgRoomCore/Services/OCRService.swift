import Foundation
import Vision
import CoreGraphics
import ImageIO

// MARK: - OCR Service

/// OCR 服务：系统 Vision 框架识别（简体中文 + 英文），支持文件/剪贴板/屏幕截图来源
public enum OCRService {
    public static let maximumImagePixels = 40_000_000
    public static let recognitionDimension = 4096
    public struct TextLine: Sendable {
        public let text: String
        /// Vision coordinates: normalized, with the origin at the bottom left.
        public let rectangle: [Double]
        public let confidence: Float
    }

    public enum OCRError: LocalizedError {
        case cannotLoadImage
        case noTextFound
        case screenCaptureNotPermitted

        public var errorDescription: String? {
            switch self {
            case .cannotLoadImage:
                return "Cannot load image data."
            case .noTextFound:
                return "No text was found in the image."
            case .screenCaptureNotPermitted:
                return "Screen capture permission is required. Please grant it in System Settings → Privacy & Security."
            }
        }
    }

    /// 支持的图片扩展名
    public static let supportedExtensions = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "heic"]

    // MARK: - Recognition

    /// 识别 CGImage 中的文字（按阅读顺序逐行返回）
    public static func recognize(cgImage: CGImage) throws -> String {
        try validateDimensions(width: cgImage.width, height: cgImage.height)
        let request = VNRecognizeTextRequest()
        return try perform(cgImage, request: request)
    }

    private static func perform(_ image: CGImage, request: VNRecognizeTextRequest) throws -> String {
        try performLines(image, request: request).map(\.text).joined(separator: "\n")
    }

    private static func performLines(_ image: CGImage, request: VNRecognizeTextRequest) throws -> [TextLine] {
        try Task.checkCancellation()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        try Task.checkCancellation()

        let lines = (request.results ?? [])
            .compactMap { observation -> TextLine? in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let bounds = observation.boundingBox
                return TextLine(text: candidate.string, rectangle: [bounds.minX, bounds.minY, bounds.width, bounds.height], confidence: candidate.confidence)
            }
        guard !lines.isEmpty else {
            throw OCRError.noTextFound
        }
        return lines
    }

    /// Vision cancellation is forwarded to the actual request; decoding and recognition stay off the main actor.
    public static func recognizeCancellable(cgImage: CGImage) async throws -> String {
        try await recognizeLinesCancellable(cgImage: cgImage).map(\.text).joined(separator: "\n")
    }

    public static func recognizeLinesCancellable(cgImage: CGImage) async throws -> [TextLine] {
        try validateDimensions(width: cgImage.width, height: cgImage.height)
        let input = RecognitionInput(image: cgImage)
        return try await TaskDeadline.run(until: Date().addingTimeInterval(60)) {
            let job = Task.detached { try performLines(input.image, request: input.request) }
            return try await withTaskCancellationHandler {
                try await job.value
            } onCancel: { input.request.cancel(); job.cancel() }
        }
    }

    public static func recognizeCancellable(imageData: Data) async throws -> String {
        try await recognizeLinesCancellable(imageData: imageData).map(\.text).joined(separator: "\n")
    }

    public static func recognizeLinesCancellable(imageData: Data) async throws -> [TextLine] {
        let image = try await Task.detached {
            try Task.checkCancellation()
            guard imageData.count <= 32 * 1024 * 1024,
                  let source = CGImageSourceCreateWithData(imageData as CFData, nil) else { throw OCRError.cannotLoadImage }
            return try boundedImage(source)
        }.value
        return try await recognizeLinesCancellable(cgImage: image)
    }

    public static func recognizeCancellable(imageURL: URL) async throws -> String {
        let data = try await Task.detached {
            try Task.checkCancellation()
            let values = try imageURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, (values.fileSize ?? Int.max) <= 32 * 1024 * 1024 else { throw OCRError.cannotLoadImage }
            let handle = try FileHandle(forReadingFrom: imageURL)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 32 * 1024 * 1024 + 1) ?? Data()
            guard data.count <= 32 * 1024 * 1024 else { throw OCRError.cannotLoadImage }
            return data
        }.value
        return try await recognizeCancellable(imageData: data)
    }

    static func validateDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= maximumImagePixels / height else { throw OCRError.cannotLoadImage }
    }

    private final class RecognitionInput: @unchecked Sendable {
        let image: CGImage
        let request = VNRecognizeTextRequest()
        init(image: CGImage) { self.image = image }
    }

    /// 识别图片文件
    public static func recognize(imageURL: URL) throws -> String {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            throw OCRError.cannotLoadImage
        }
        return try recognize(cgImage: boundedImage(source))
    }

    /// 识别图片数据（剪贴板等）
    public static func recognize(imageData: Data) throws -> String {
        guard imageData.count <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            throw OCRError.cannotLoadImage
        }
        return try recognize(cgImage: boundedImage(source))
    }

    static func boundedImage(_ source: CGImageSource) throws -> CGImage {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maximumImagePixels / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: recognitionDimension,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { throw OCRError.cannotLoadImage }
        return image
    }

    /// 按屏幕坐标从全屏截图中裁剪区域（points → pixels 换算）
    public static func crop(_ image: CGImage, regionInPoints: CGRect, screenFrameInPoints: CGRect) -> CGImage? {
        guard screenFrameInPoints.width > 0, screenFrameInPoints.height > 0 else { return nil }
        let scaleX = CGFloat(image.width) / screenFrameInPoints.width
        let scaleY = CGFloat(image.height) / screenFrameInPoints.height
        // 屏幕坐标原点在左下，图像坐标原点在左上，需翻转 Y
        let pixelRect = CGRect(
            x: (regionInPoints.minX - screenFrameInPoints.minX) * scaleX,
            y: (screenFrameInPoints.maxY - regionInPoints.maxY) * scaleY,
            width: regionInPoints.width * scaleX,
            height: regionInPoints.height * scaleY
        ).integral
        guard pixelRect.width >= 1, pixelRect.height >= 1 else { return nil }
        return image.cropping(to: pixelRect)
    }
}
