import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import PDFKit

struct KnowledgeFileSnapshot: Sendable {
    let url: URL
    let data: Data
    let hash: String
}

enum KnowledgeSourceFile {
    static let maximumBytes = 32 * 1024 * 1024
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func validatedURL(_ input: URL, space: AppSpace) throws -> URL {
        guard input.isFileURL else { throw KnowledgeImportError.permission }
        let url = input.standardizedFileURL.resolvingSymlinksInPath()
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let documents = manager.urls(for: .documentDirectory, in: .userDomainMask).first
        var forbidden = support.map { root in [root.appendingPathComponent("AgRoom"), root.appendingPathComponent("AgentHub")] } ?? []
        if let root = documents?.appendingPathComponent("AgRoom") {
            let other = space == .work ? "personal" : "work"
            forbidden += [root.appendingPathComponent("default-chat/" + other), root.appendingPathComponent(space == .work ? "privatespace" : "workspace")]
        }
        guard !forbidden.contains(where: { FileAreaService.isInside(url, root: $0.standardizedFileURL.resolvingSymlinksInPath()) }) else { throw KnowledgeImportError.permission }
        return url
    }

    static func read(_ input: URL, space: AppSpace) throws -> KnowledgeFileSnapshot {
        try Task.checkCancellation()
        let access = input.startAccessingSecurityScopedResource()
        defer { if access { input.stopAccessingSecurityScopedResource() } }
        let url = try validatedURL(input, space: space)
        do {
            let parent = try SafeDirectoryHandle(url: input.deletingLastPathComponent(), create: false)
            let bytes = try parent.read(input.lastPathComponent, limit: maximumBytes)
            try parent.verifyIdentity(at: url.deletingLastPathComponent())
            try Task.checkCancellation()
            return KnowledgeFileSnapshot(url: url, data: bytes, hash: digest(bytes))
        } catch let error as SafeFileError {
            switch error {
            case .changed: throw KnowledgeImportError.changed
            case .tooLarge: throw KnowledgeImportError.tooLarge
            case .missing: throw KnowledgeImportError.sourceMissing
            case .unsafePath: throw KnowledgeImportError.permission
            default: throw KnowledgeImportError.unreadable
            }
        }
    }
}

public enum KnowledgeDocumentExtractor {
    public static let supportedExtensions = ["md", "markdown", "txt", "csv", "tsv", "pdf"] + OCRService.supportedExtensions
    public static let maximumContentBytes = 4 * 1024 * 1024

    static func extract(_ snapshot: KnowledgeFileSnapshot, options: KnowledgeImportOptions) async throws -> KnowledgeExtraction {
        let title = snapshot.url.deletingPathExtension().lastPathComponent
        let ext = snapshot.url.pathExtension.lowercased()
        let extraction: KnowledgeExtraction
        if ["md", "markdown", "txt", "csv", "tsv"].contains(ext) {
            let text: String?
            switch options.encoding {
            case "utf8": text = String(data: snapshot.data, encoding: .utf8)
            case "utf16": text = String(data: snapshot.data, encoding: .utf16)
            case "automatic":
                if snapshot.data.starts(with: [0xff, 0xfe]) || snapshot.data.starts(with: [0xfe, 0xff]) { text = String(data: snapshot.data, encoding: .utf16) }
                else { text = String(data: snapshot.data, encoding: .utf8) }
            default: throw KnowledgeImportError.encoding
            }
            guard let text else { throw KnowledgeImportError.encoding }
            let body = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            if ext == "csv" || ext == "tsv" {
                extraction = try KnowledgeTableExtractor.extract(body, title: title, separator: ext == "csv" ? "," : "\t")
            } else { extraction = .init(title: title, blocks: [.init(text: body)], parser: "text-v1") }
        } else if ext == "pdf" {
            extraction = try await pdf(snapshot.data, title: title, options: options)
        } else if OCRService.supportedExtensions.contains(ext) {
            guard options.ocr != .textOnly else { throw KnowledgeImportError.empty }
            let asset = try KnowledgeAsset(contents: snapshot.data, name: snapshot.url.lastPathComponent)
            var blocks = [KnowledgeBlock(kind: "image", text: asset.markdown, location: .init(page: 1))]
            var warnings = ["ocr"]
            do {
                let lines = try await OCRService.recognizeLinesCancellable(imageData: snapshot.data)
                guard lines.count <= 20_000 else { throw KnowledgeImportError.tooLarge }
                blocks += lines.map { .init(kind: "ocr", text: $0.text, location: .init(page: 1, rectangle: $0.rectangle)) }
            } catch OCRService.OCRError.noTextFound { warnings = ["imageWithoutText"] }
            var image = KnowledgeExtraction(title: title, blocks: blocks, warnings: warnings, parser: "vision-image-v3")
            image.pendingAssets = [asset]
            extraction = image
        } else { throw KnowledgeImportError.unsupported }
        guard !extraction.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw KnowledgeImportError.empty }
        guard extraction.content.utf8.count <= maximumContentBytes else { throw KnowledgeImportError.tooLarge }
        try Task.checkCancellation()
        return extraction
    }

    private static func pdf(_ data: Data, title: String, options: KnowledgeImportOptions) async throws -> KnowledgeExtraction {
        guard let document = PDFDocument(data: data) else { throw KnowledgeImportError.corrupt }
        guard !document.isLocked else { throw KnowledgeImportError.encrypted }
        let first = options.firstPage ?? 1, last = options.lastPage ?? document.pageCount
        guard first >= 1, last >= first, last <= document.pageCount, last - first < 200 else { throw KnowledgeImportError.tooLarge }
        var blocks: [KnowledgeBlock] = [], warnings: [String] = [], bytes = 0
        for index in (first - 1)..<last {
            try Task.checkCancellation()
            let (page, text) = try autoreleasepool {
                guard let page = document.page(at: index) else { throw KnowledgeImportError.corrupt }
                return (page, page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            }
            let needsOCR = options.ocr == .force || (options.ocr == .automatic && text.count < 40)
            if needsOCR {
                do {
                    let lines = try await OCRService.recognizeLinesCancellable(cgImage: render(page))
                    bytes += lines.reduce(0) { $0 + $1.text.utf8.count + 2 }
                    guard bytes <= maximumContentBytes, blocks.count + lines.count <= 20_000 else { throw KnowledgeImportError.tooLarge }
                    warnings.append("ocr:\(index + 1)")
                    blocks += lines.map { .init(kind: "ocr", text: $0.text, location: .init(page: index + 1, rectangle: $0.rectangle)) }
                    continue
                } catch OCRService.OCRError.noTextFound { warnings.append("blank:\(index + 1)") }
            } else if text.isEmpty { warnings.append("noTextLayer:\(index + 1)") }
            bytes += text.utf8.count
            guard bytes <= maximumContentBytes else { throw KnowledgeImportError.tooLarge }
            blocks.append(.init(kind: "page", text: text, location: .init(page: index + 1)))
        }
        return .init(title: title, blocks: blocks, warnings: warnings, parser: "pdf-vision-v2", metadata: ["pageCount": String(document.pageCount), "firstPage": String(first), "lastPage": String(last)])
    }

    private static func render(_ page: PDFPage) throws -> CGImage {
        try autoreleasepool {
            guard let reference = page.pageRef else { throw KnowledgeImportError.corrupt }
            let bounds = reference.getBoxRect(.mediaBox)
            guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { throw KnowledgeImportError.corrupt }
            let scale = min(3, 2400 / max(bounds.width, bounds.height))
            let width = max(1, Int(bounds.width * scale)), height = max(1, Int(bounds.height * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw KnowledgeImportError.tooLarge }
            let target = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(target)
            context.concatenate(reference.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(reference)
            guard let image = context.makeImage() else { throw KnowledgeImportError.corrupt }
            return image
        }
    }
}
