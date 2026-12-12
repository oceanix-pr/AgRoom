import AgRoomCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Vision
import CoreText
import UniformTypeIdentifiers

/// NSImage never crosses this boundary. Pixel storage exists only during one capture.
struct InteractionCapture: Sendable {
    let image: CGImage
    let bounds: CGRect
    let masks: [CGRect]
    let sourceScale: Double
    var annotations: [InteractionNode] = []
    var ocr = false
}

/// Run-local provider capability, shared synchronously with the provider rejection callback.
final class InteractionImageSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled: Bool
    init(_ enabled: Bool = true) { self.enabled = enabled }
    var supportsImages: Bool { lock.withLock { enabled } }
    func markTextOnly() { lock.withLock { enabled = false } }
}

actor InteractionImages {
    struct OCRBlock: Encodable, Sendable {
        let text: String
        let bounds: CGRect
        init(text: String, normalizedBounds: CGRect, frame: InteractionFrame) {
            self.text = text
            bounds = CGRect(x: frame.bounds.minX + normalizedBounds.minX * frame.bounds.width,
                y: frame.bounds.minY + (1 - normalizedBounds.maxY) * frame.bounds.height,
                width: normalizedBounds.width * frame.bounds.width, height: normalizedBounds.height * frame.bounds.height)
        }
    }
    struct Receipt: Encodable, Sendable {
        let frame: InteractionFrame
        let sourceScale: Double
        let unchanged: Bool
        let observation_id: UUID
        let bytes: Int
        let masked: Int
        var text: String? = nil
        var ocr_blocks: [OCRBlock]? = nil
        var visual_omitted_reason: String? = nil
        var changed_regions: [CGRect] = []
    }
    typealias Recognizer = @Sendable (CGImage, InteractionFrame) throws -> [OCRBlock]

    private struct Source: Equatable {
        let tool: String
        let target: String
        let frame: InteractionFrame
    }
    private struct Annotation: Equatable {
        let id: Int
        let bounds: CGRect
    }
    private struct ImageKey: Equatable {
        let source: Source
        let pixels: SHA256.Digest
        let annotations: [Annotation]
    }
    /// Only the last redacted frame can supply OCR and change detection.
    /// No source pixels, AX text or control states are retained.
    private struct Analysis {
        let key: ImageKey
        let thumbnail: [UInt8]
        let blocks: [OCRBlock]?
    }
    private struct Entry {
        let key: ImageKey
        let file: URL
        let kind: SpaceTemporaryImages.Kind
        let count: Int
    }
    private let imageSupport: InteractionImageSupport
    private let run: InteractionRun
    private let files: SpaceTemporaryImages
    private let preview: ComputerPreview?
    private var cache: [Entry] = []
    private var uploaded = 0
    private let recognize: Recognizer
    private var previous: Analysis?
    private static let qualities = [0.82, 0.66, 0.48, 0.32, 0.20]

    init(run: InteractionRun, files: SpaceTemporaryImages = .init(), preview: ComputerPreview? = nil,
         imageSupport: InteractionImageSupport = .init(), recognize: @escaping Recognizer = InteractionImages.readText) {
        self.recognize = recognize
        self.imageSupport = imageSupport
        self.preview = preview
        self.run = run
        self.files = files
    }

    func submit(_ capture: InteractionCapture, tool: String, target: String, observation: UUID) async throws -> String {
        let allowPaused = tool == ComputerPlan.Tool.screenshot.rawValue
        try run.check(allowPaused: allowPaused)
        try InteractionOutput.requireCall(tool, owner: run.owner)
        let result = try process(capture, tool: tool, target: target, observation: observation)
        try run.check(allowPaused: allowPaused)
        if let data = result.data {
            try InteractionOutput.emit(data, mime: "image/jpeg", owner: run.owner, tool: tool)
            if let preview, tool == ComputerPlan.Tool.screenshot.rawValue,
               let image = Self.previewImage(data) {
                try run.check(allowPaused: allowPaused)
                await preview.attach(image, id: observation, bounds: result.receipt.frame.bounds, run: run)
            }
            try run.check(allowPaused: allowPaused)
        }
        return InteractionEvidence.boundary + (try InteractionEvidence.json(result.receipt))
    }

    func process(_ capture: InteractionCapture, tool: String, target: String, observation: UUID)
        throws -> (receipt: Receipt, data: Data?) {
        let allowPaused = tool == ComputerPlan.Tool.screenshot.rawValue
        try run.check(allowPaused: allowPaused)
        let supportsImages = imageSupport.supportsImages
        let source = capture.image
        let size = Double(max(source.width, source.height))
        let ratio = min(1, Double(InteractionLimits.longEdge) / size)
        let w = max(1, Int(Double(source.width) * ratio)), h = max(1, Int(Double(source.height) * ratio))
        let frame = try InteractionFrame(bounds: capture.bounds, width: w, height: h)
        let identity = Source(tool: tool, target: target, frame: frame)
        let needsText = capture.ocr || !supportsImages
        let fullyMasked = capture.masks.contains { $0.contains(frame.bounds) }
        let (analysis, data): (Analysis, Data?) = try autoreleasepool {
            let ctx = try Self.redact(capture, frame: frame, fullyMasked: fullyMasked)
            guard let bytes = ctx.data else { throw InteractionError.unsafeCapture }
            var hash = SHA256()
            hash.update(bufferPointer: .init(start: bytes, count: ctx.bytesPerRow * h))
            let key = ImageKey(source: identity, pixels: hash.finalize(), annotations: capture.annotations.compactMap {
                frame.bounds.contains($0.bounds) ? Annotation(id: $0.id, bounds: $0.bounds) : nil
            })
            try run.check(allowPaused: allowPaused)
            let analysis = try analyze(ctx, key: key, needsText: needsText, fullyMasked: fullyMasked)
            guard supportsImages, previous?.key != key else { return (analysis, nil) }
            try run.check(allowPaused: allowPaused)
            if !key.annotations.isEmpty { try Self.annotate(key.annotations, frame: frame, in: ctx) }
            return (analysis, try encode(ctx, allowPaused: allowPaused))
        }
        try run.check(allowPaused: allowPaused)
        if let data { try store(data, key: analysis.key) }
        try run.check(allowPaused: allowPaused)
        let unchanged = previous?.key == analysis.key
        let changed = changedRegions(analysis)
        let blocks = analysis.blocks
        // Commit the comparison baseline only after successful analysis, encoding and budget checks.
        previous = analysis
        return (Receipt(frame: frame, sourceScale: capture.sourceScale, unchanged: unchanged,
                        observation_id: observation, bytes: data?.count ?? 0, masked: capture.masks.count,
                        text: blocks?.map(\.text).joined(separator: "\n"), ocr_blocks: blocks,
                        visual_omitted_reason: supportsImages ? nil : "model_text_only", changed_regions: changed), data)
    }

    private static func redact(_ capture: InteractionCapture, frame: InteractionFrame, fullyMasked: Bool) throws -> CGContext {
        guard let ctx = CGContext(data: nil, width: frame.width, height: frame.height, bitsPerComponent: 8,
                bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw InteractionError.unsafeCapture }
        let canvas = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        ctx.setFillColor(gray: 0, alpha: 1)
        if fullyMasked {
            ctx.fill(canvas)
            return ctx
        }
        ctx.interpolationQuality = .medium
        ctx.draw(capture.image, in: canvas)
        for mask in capture.masks {
            let clipped = mask.intersection(frame.bounds)
            guard !clipped.isNull, !clipped.isEmpty else { continue }
            let rect = try frame.pixels(for: clipped)
            ctx.fill(InteractionFrame.appKitRect(rect, primaryHeight: Double(frame.height)).insetBy(dx: -2, dy: -2))
        }
        return ctx
    }

    private func analyze(_ ctx: CGContext, key: ImageKey, needsText: Bool, fullyMasked: Bool) throws -> Analysis {
        let same = previous?.key.source == key.source && previous?.key.pixels == key.pixels
        let reusable = same ? previous : nil
        var blocks = needsText ? reusable?.blocks : nil
        if needsText, fullyMasked { blocks = [] }
        if let reusable, !needsText || blocks != nil {
            return Analysis(key: key, thumbnail: reusable.thumbnail, blocks: blocks)
        }
        // Release the clean snapshot before drawing labels to avoid a full bitmap copy.
        return try autoreleasepool {
            guard let clean = ctx.makeImage() else { throw InteractionError.unsafeCapture }
            if needsText, blocks == nil { blocks = try recognize(clean, key.source.frame) }
            return Analysis(key: key, thumbnail: reusable?.thumbnail ?? Self.sample(clean), blocks: blocks)
        }
    }

    private static func readText(_ image: CGImage, _ frame: InteractionFrame) throws -> [OCRBlock] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        var blocks: [OCRBlock] = [], characters = 0
        for result in request.results ?? [] {
            guard blocks.count < 80, characters < 4000 else { break }
            guard let candidate = result.topCandidates(1).first?.string else { continue }
            let text = String(candidate.prefix(4000 - characters))
            guard !text.isEmpty else { continue }
            blocks.append(OCRBlock(text: text, normalizedBounds: result.boundingBox, frame: frame))
            characters += text.count + 1
        }
        return blocks
    }

    private static func sample(_ image: CGImage) -> [UInt8] {
        var tiny = [UInt8](repeating: 0, count: 16 * 12)
        let sampled = tiny.withUnsafeMutableBytes { buffer -> Bool in
            guard let sample = CGContext(data: buffer.baseAddress, width: 16, height: 12, bitsPerComponent: 8,
                bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            sample.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 12))
            return true
        }
        return sampled ? tiny : []
    }

    private func changedRegions(_ analysis: Analysis) -> [CGRect] {
        guard let previous, previous.key.source == analysis.key.source, previous.key.pixels != analysis.key.pixels,
              previous.thumbnail.count == analysis.thumbnail.count else { return [] }
        let bounds = analysis.key.source.frame.bounds
        let width = bounds.width / 16, height = bounds.height / 12
        var regions: [CGRect] = []
        for i in analysis.thumbnail.indices where abs(Int(analysis.thumbnail[i]) - Int(previous.thumbnail[i])) > 16 {
            regions.append(CGRect(x: bounds.minX + CGFloat(i % 16) * width,
                                  y: bounds.minY + CGFloat(11 - i / 16) * height, width: width, height: height))
        }
        return regions
    }

    private func encode(_ ctx: CGContext, allowPaused: Bool) throws -> Data {
        guard let image = ctx.makeImage() else { throw InteractionError.unsafeCapture }
        for quality in Self.qualities {
            try run.check(allowPaused: allowPaused)
            if let encoded = autoreleasepool(invoking: { Self.jpeg(image, quality) }),
               encoded.count <= InteractionLimits.imageBytes { return encoded }
        }
        throw InteractionError.budgetExceeded
    }

    private func store(_ data: Data, key: ImageKey) throws {
        guard uploaded + data.count <= InteractionLimits.turnBytes,
              data.count <= InteractionLimits.cacheBytes else { throw InteractionError.budgetExceeded }
        if let index = cache.firstIndex(where: { $0.key == key }) {
            // Never read external bytes back into a provider request.
            let entry = cache.remove(at: index)
            cache.append(entry)
        } else {
            while cache.count >= InteractionLimits.cacheEntries || usage.bytes + data.count > InteractionLimits.cacheBytes {
                discardFirst()
            }
            let kind: SpaceTemporaryImages.Kind = key.source.tool == "browser_screenshot" ? .browser : .computer
            let file = try files.write(data, kind: kind, space: run.owner.space, ext: "jpg")
            cache.append(Entry(key: key, file: file, kind: kind, count: data.count))
        }
        uploaded += data.count
    }

    private static func previewImage(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 768
        ] as CFDictionary)
    }

    static func badgeRect(for control: CGRect, textSize: CGSize, canvas: CGSize, occupied: [CGRect]) -> CGRect? {
        let width = ceil(textSize.width) + 6, height = ceil(textSize.height) + 4
        guard width <= canvas.width, height <= canvas.height else { return nil }
        // Try nearby corners and the space above/below. Omit a crowded label
        // instead of obscuring an earlier ID or moving it to an unrelated control.
        let top = max(0, control.maxY - height)
        for y in [top, control.maxY + 1, control.minY, control.minY - height - 1, top + height + 1, top - height - 1] {
            for x in [control.minX, control.maxX - width] {
                let rect = CGRect(x: min(max(x, 0), canvas.width - width),
                                  y: min(max(y, 0), canvas.height - height), width: width, height: height)
                if !occupied.contains(where: { $0.intersects(rect) }) { return rect }
            }
        }
        return nil
    }

    private static func annotate(_ nodes: [Annotation], frame: InteractionFrame, in ctx: CGContext) throws {
        let canvas = CGSize(width: frame.width, height: frame.height)
        let attributes = [kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 12, nil),
                          kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary
        var occupied: [CGRect] = []
        var labels: [(CTLine, CGPoint)] = []
        ctx.setStrokeColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
        for node in nodes {
            let rect = try frame.pixels(for: node.bounds)
            let control = InteractionFrame.appKitRect(rect, primaryHeight: canvas.height)
            ctx.stroke(control)
            guard let label = CFAttributedStringCreate(nil, "#\(node.id)" as CFString, attributes) else { continue }
            let line = CTLineCreateWithAttributedString(label)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let size = CGSize(width: width, height: ascent + descent)
            guard let badge = badgeRect(for: control, textSize: size, canvas: canvas, occupied: occupied) else { continue }
            occupied.append(badge)
            labels.append((line, CGPoint(x: badge.minX + 3, y: badge.minY + 2 + descent)))
        }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(occupied)
        for (line, origin) in labels {
            ctx.textPosition = origin
            CTLineDraw(line, ctx)
        }
    }

    private static func jpeg(_ image: CGImage, _ quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    private func discardFirst() {
        let entry = cache.removeFirst()
        files.discardFrame(entry.file, kind: entry.kind, space: run.owner.space)
    }
    var usage: (entries: Int, bytes: Int) { (cache.count, cache.reduce(0) { $0 + $1.count }) }
    func clear() async {
        previous = nil
        while !cache.isEmpty { discardFirst() }
        await preview?.clear()
    }
}
