import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import zlib

// MARK: - Native Team Document Preparation (PPTX & PDF)

/// In-process, sandbox-safe document extraction for team `input_files`.
/// Uses descriptor-verified binary reads via `WorkspaceTextReader.readBinary` — no Shell,
/// Python, or external conversion processes — and enforces strict size, ZIP-bomb, and text budgets.
enum TeamDocumentInputPreparation {
    static let maximumBinaryBytes = 16 * 1024 * 1024
    static let maximumDocumentCharacters = 32_000
    static let maximumDocumentStageCharacters = 48_000
    static let maximumDocumentTaskCharacters = 64_000
    static let maximumSlidesOrPages = 120
    static let maximumVisualSnapshots = 6
    static let maximumVisualSnapshotBytes = 256 * 1024

    static func isSupportedDocumentExtension(_ ext: String) -> Bool {
        ext == "pptx" || ext == "pdf"
    }

    static func isUnsupportedOfficeExtension(_ ext: String) -> Bool {
        ["ppt", "docx", "doc", "xlsx", "xls"].contains(ext)
    }

    static func prepareDocument(_ path: String, service: FileAreaService) async throws -> TeamPreparedInput {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        let snapshot = try await WorkspaceTextReader.perform {
            try WorkspaceTextReader.readBinary(path: path, service: service, limit: maximumBinaryBytes)
        }
        return try await extract(snapshot, ext: ext)
    }

    private static func extract(_ snapshot: WorkspaceTextReader.BinarySnapshot, ext: String) async throws -> TeamPreparedInput {
        try Task.checkCancellation()
        switch ext {
        case "pptx":
            return try await WorkspaceTextReader.perform {
                try PPTXOpenXMLParser.extract(data: snapshot.data, path: snapshot.path, sha256: snapshot.sha256)
            }
        case "pdf":
            return try await extractPDF(data: snapshot.data, path: snapshot.path, sha256: snapshot.sha256)
        default:
            throw TeamError.workerUnavailable("Unsupported document format '.\(ext)'")
        }
    }

    /// Lives only as long as this scoped files_read tool. Never caches an access decision.
    actor PageCache {
        private var entries: [TeamPreparedInput] = []
        private(set) var extractions = 0
        private static let byteLimit = 256 * 1024
        private static let entryLimit = 3

        private func size(_ input: TeamPreparedInput) -> Int {
            input.content.utf8.count + input.path.utf8.count + input.sha256.utf8.count + input.parser.utf8.count
                + (input.visualPages?.count ?? 0) * MemoryLayout<Int>.stride
        }

        func prepared(_ snapshot: WorkspaceTextReader.BinarySnapshot, ext: String) async throws -> TeamPreparedInput {
            try Task.checkCancellation()
            if let index = entries.firstIndex(where: { $0.path == snapshot.path && $0.sha256 == snapshot.sha256 }) {
                let hit = entries.remove(at: index)
                entries.append(hit)
                return hit
            }
            extractions += 1
            let input = try await TeamDocumentInputPreparation.extract(snapshot, ext: ext)
            try Task.checkCancellation()
            guard size(input) <= Self.byteLimit else { return input }
            entries.removeAll { $0.path == input.path }
            entries.append(input)
            while entries.count > Self.entryLimit || entries.reduce(0, { $0 + size($1) }) > Self.byteLimit {
                entries.removeFirst()
            }
            return input
        }
    }

    /// Paginated read for `files_read` when targeting native `.pptx` or `.pdf` documents.
    /// Uses the exact same descriptor-verified binary reader, SHA-256 digest, and cursor format as UTF-8 `files_read`.
    static func readDocumentPage(path: String, service: FileAreaService, args: [String: Any], cache: PageCache = PageCache()) async throws -> String {
        struct DocumentCursor: Codable {
            let pathHash: String
            let sha256: String
            let offset: Int
        }
        struct DocumentPage: Codable {
            let path: String
            let sha256: String
            let total_characters: Int
            let offset: Int
            let next_cursor: String?
            let content: String
            let parser: String
            let page_count: Int?
        }

        let invalidCursor = "The read cursor is invalid or the file changed. Start files_read again without a cursor; do not combine pages from different file versions."
        var cursor: DocumentCursor?
        if let raw = args["cursor"] {
            guard let value = raw as? String, value.utf8.count <= 1024,
                  let data = Data(base64Encoded: value),
                  let parsed = try? JSONDecoder().decode(DocumentCursor.self, from: data),
                  (0...maximumDocumentCharacters).contains(parsed.offset),
                  [parsed.pathHash, parsed.sha256].allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }) else {
                throw ToolExecutionFailure(message: invalidCursor)
            }
            cursor = parsed
        }
        let maximum = args["max_chars"] as? Int ?? 3500
        guard args["max_chars"] == nil || (args["max_chars"] is Int &&
              (args["max_chars"] as? NSNumber).map({ CFGetTypeID($0) != CFBooleanGetTypeID() }) == true),
              (1...4000).contains(maximum) else {
            throw ToolExecutionFailure(message: "max_chars must be an integer from 1 to 4000.")
        }
        let snapshot = try await WorkspaceTextReader.perform {
            try WorkspaceTextReader.readBinary(path: path, service: service, limit: maximumBinaryBytes)
        }
        try Task.checkCancellation()
        let url = URL(fileURLWithPath: snapshot.path)
        let offset = cursor?.offset ?? 0
        if let cursor {
            guard cursor.sha256 == snapshot.sha256,
                  cursor.pathHash == WorkspaceTextReader.cursorPathHash(url) else {
                throw ToolExecutionFailure(message: invalidCursor)
            }
        }
        let prepared = try await cache.prepared(snapshot, ext: url.pathExtension.lowercased())
        try Task.checkCancellation()
        let totalCharacters = prepared.content.count
        guard offset <= totalCharacters else { throw ToolExecutionFailure(message: invalidCursor) }

        let fullCount = min(maximum, totalCharacters - offset)
        let startIdx = prepared.content.index(prepared.content.startIndex, offsetBy: offset)
        let endIdx = prepared.content.index(startIdx, offsetBy: fullCount)
        let window = String(prepared.content[startIdx..<endIdx])

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func encodedPage(characterCount count: Int) throws -> Data {
            let next = offset + count
            let nextCursor = next < totalCharacters
                ? try WorkspaceTextReader.cursor(url: url, sha256: prepared.sha256, offset: next) : nil
            let page = DocumentPage(
                path: prepared.path,
                sha256: prepared.sha256,
                total_characters: totalCharacters,
                offset: offset,
                next_cursor: nextCursor,
                content: String(window.prefix(count)),
                parser: prepared.parser,
                page_count: prepared.pageCount
            )
            return try encoder.encode(page)
        }

        let fullPage = try encodedPage(characterCount: fullCount)
        if fullPage.count <= 5500 { return String(decoding: fullPage, as: UTF8.self) }

        var lower = 0
        var upper = fullCount - 1
        var bestCount = -1
        var bestPage: Data?
        while lower <= upper {
            let count = lower + (upper - lower) / 2
            let candidate = try encodedPage(characterCount: count)
            if candidate.count <= 5500 {
                bestCount = count
                bestPage = candidate
                lower = count + 1
            } else {
                upper = count - 1
            }
        }
        guard bestCount > 0, let bestPage else {
            throw ToolExecutionFailure(message: "The document metadata or extracted text exceeds the page budget.")
        }
        return String(decoding: bestPage, as: UTF8.self)
    }

    /// Renders bounded JPEG visual snapshots for prepared PDF inputs at worker launch time.
    /// Re-verifies the file's SHA-256 through the same descriptor-safe reader so visuals can never
    /// drift from the prepared text snapshot; silently skips if the file changed or is not a PDF.
    static func renderVisualSnapshots(
        for inputs: [TeamPreparedInput],
        service: FileAreaService?
    ) async -> [EngineImage] {
        guard let service else { return [] }
        var images: [EngineImage] = []
        for input in inputs where images.count < maximumVisualSnapshots {
            guard URL(fileURLWithPath: input.path).pathExtension.lowercased() == "pdf" else { continue }
            guard let snapshot = try? await WorkspaceTextReader.perform({
                try WorkspaceTextReader.readBinary(path: input.path, service: service, limit: maximumBinaryBytes)
            }), snapshot.sha256 == input.sha256 else { continue }
            let remaining = maximumVisualSnapshots - images.count
            let rendered = try? await WorkspaceTextReader.perform {
                Self.renderPDFPages(data: snapshot.data, pages: input.visualPages, limit: remaining)
            }
            if let rendered { images.append(contentsOf: rendered) }
        }
        return images
    }

    // MARK: PDF Extraction & Rendering

    private static func extractPDF(data: Data, path: String, sha256: String) async throws -> TeamPreparedInput {
        guard let document = PDFDocument(data: data) else {
            throw TeamError.workerUnavailable("Corrupt or unreadable PDF document")
        }
        guard !document.isLocked else {
            throw TeamError.workerUnavailable("Encrypted or password-protected PDF documents are not supported")
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw TeamError.workerUnavailable("PDF document contains no pages")
        }
        guard pageCount <= maximumSlidesOrPages else {
            throw TeamError.workerUnavailable("PDF document has \(pageCount) pages, exceeding the \(maximumSlidesOrPages)-page team limit; split the document")
        }

        var sections: [String] = []
        var totalCharacters = 0
        var ocrPages: [Int] = []
        var visualPages: [Int] = []

        for index in 0..<pageCount {
            try Task.checkCancellation()
            let pageNumber = index + 1
            let rawText: String = try autoreleasepool {
                guard let page = document.page(at: index) else {
                    throw TeamError.workerUnavailable("PDF page \(pageNumber) could not be read")
                }
                return page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }
            var pageText = rawText
            var marker = ""
            if rawText.count < 20 {
                if let rendered = try? autoreleasepool(invoking: { () -> CGImage? in
                    guard let page = document.page(at: index) else { return nil }
                    return try renderCGImage(page, maxDimension: 1800)
                }) {
                    do {
                        let lines = try await OCRService.recognizeLinesCancellable(cgImage: rendered)
                        let recognized = lines.map(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !recognized.isEmpty {
                            pageText = recognized
                            ocrPages.append(pageNumber)
                            marker = " [OCR]"
                        } else if rawText.isEmpty {
                            pageText = "[blank or visual-only page; no selectable text]"
                        }
                    } catch {
                        if rawText.isEmpty {
                            pageText = "[visual-only page; no selectable text]"
                        }
                    }
                } else if rawText.isEmpty {
                    pageText = "[visual-only page; no selectable text]"
                }
            }
            if visualPages.count < maximumVisualSnapshots {
                visualPages.append(pageNumber)
            }
            let block = "# Page \(pageNumber)\(marker)\n\(pageText)"
            totalCharacters += block.count + 2
            guard totalCharacters <= maximumDocumentCharacters else {
                throw TeamError.workerUnavailable("PDF extracted text exceeds the \(maximumDocumentCharacters)-character document limit; split the document without claiming full coverage")
            }
            sections.append(block)
        }

        let content = sections.joined(separator: "\n\n")
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TeamError.workerUnavailable("PDF document produced no extractable text")
        }
        let ocrNote = ocrPages.isEmpty ? "" : "; OCR applied on pages \(ocrPages.map(String.init).joined(separator: ","))"
        let visualNote = visualPages.isEmpty
            ? "no visual snapshots"
            : "visual snapshots prepared for pages \(visualPages.map(String.init).joined(separator: ",")) (vision models only)"
        return TeamPreparedInput(
            path: path,
            sha256: sha256,
            content: content,
            parser: "pdf-pdfkit-v1; extracted \(pageCount)/\(pageCount) pages\(ocrNote); \(visualNote)",
            pageCount: pageCount,
            visualPages: visualPages
        )
    }

    private static func renderPDFPages(data: Data, pages: [Int]?, limit: Int) -> [EngineImage] {
        guard limit > 0, let document = PDFDocument(data: data), !document.isLocked else { return [] }
        let targetPages = (pages ?? Array(1...min(document.pageCount, limit))).prefix(limit)
        var results: [EngineImage] = []
        for pageNumber in targetPages {
            guard pageNumber >= 1, pageNumber <= document.pageCount,
                  let page = document.page(at: pageNumber - 1) else { continue }
            guard let cgImage = try? renderCGImage(page, maxDimension: 1024),
                  let jpeg = encodeJPEG(cgImage, quality: 0.72),
                  jpeg.count <= maximumVisualSnapshotBytes else { continue }
            results.append(EngineImage(data: jpeg, mimeType: "image/jpeg"))
        }
        return results
    }

    private static func renderCGImage(_ page: PDFPage, maxDimension: CGFloat) throws -> CGImage {
        try autoreleasepool {
            guard let reference = page.pageRef else {
                throw TeamError.workerUnavailable("PDF page reference unavailable")
            }
            let bounds = reference.getBoxRect(.mediaBox)
            guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
                throw TeamError.workerUnavailable("Invalid PDF page dimensions")
            }
            let scale = min(2.0, maxDimension / max(bounds.width, bounds.height))
            let width = max(1, Int(bounds.width * scale))
            let height = max(1, Int(bounds.height * scale))
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else {
                throw TeamError.workerUnavailable("Could not allocate PDF render context")
            }
            let target = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(target)
            context.concatenate(reference.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(reference)
            guard let image = context.makeImage() else {
                throw TeamError.workerUnavailable("Could not rasterize PDF page")
            }
            return image
        }
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

// MARK: - Hardened Pure-Swift ZIP Reader

/// Minimal, read-only, ZIP-bomb-hardened ZIP reader supporting stored (0) and raw deflate (8) entries.
/// Rejects encrypted entries, path traversal, oversized entries, and CRC-32 mismatches.
struct HardenedZipArchive {
    struct Entry {
        let name: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    static let maxEntries = 512
    static let maxEntryUncompressedBytes = 2 * 1024 * 1024
    static let maxTotalUncompressedBytes = 8 * 1024 * 1024

    private let data: Data
    let entriesByName: [String: Entry]

    init(data: Data) throws {
        guard data.count >= 22 else {
            throw TeamError.workerUnavailable("Invalid or truncated PPTX archive")
        }
        // Locate End of Central Directory (EOCD) signature 0x06054b50
        let minOffset = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= minOffset {
            if Self.readUInt32LE(data, at: cursor) == 0x06054b50 {
                let commentLength = Int(Self.readUInt16LE(data, at: cursor + 20))
                if cursor + 22 + commentLength == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else {
            throw TeamError.workerUnavailable("File is not a valid PPTX/ZIP archive")
        }
        let diskNumber = Self.readUInt16LE(data, at: eocd + 4)
        let cdDisk = Self.readUInt16LE(data, at: eocd + 6)
        guard diskNumber == 0, cdDisk == 0 else {
            throw TeamError.workerUnavailable("Multi-disk ZIP archives are not supported")
        }
        let entryCount = Int(Self.readUInt16LE(data, at: eocd + 10))
        let cdSize = Int(Self.readUInt32LE(data, at: eocd + 12))
        let cdOffset = Int(Self.readUInt32LE(data, at: eocd + 16))
        guard entryCount > 0, entryCount <= Self.maxEntries,
              cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocd else {
            throw TeamError.workerUnavailable("PPTX archive directory is invalid or exceeds entry limits")
        }

        var map: [String: Entry] = [:]
        var pos = cdOffset
        var totalUncompressed = 0
        for _ in 0..<entryCount {
            guard pos + 46 <= cdOffset + cdSize,
                  Self.readUInt32LE(data, at: pos) == 0x02014b50 else {
                throw TeamError.workerUnavailable("Corrupt PPTX central directory entry")
            }
            let flags = Self.readUInt16LE(data, at: pos + 8)
            guard (flags & 0x0001) == 0 else {
                throw TeamError.workerUnavailable("Encrypted PPTX archives are not supported")
            }
            let method = Self.readUInt16LE(data, at: pos + 10)
            let crc = Self.readUInt32LE(data, at: pos + 16)
            let compressedSize = Int(Self.readUInt32LE(data, at: pos + 20))
            let uncompressedSize = Int(Self.readUInt32LE(data, at: pos + 24))
            let nameLen = Int(Self.readUInt16LE(data, at: pos + 28))
            let extraLen = Int(Self.readUInt16LE(data, at: pos + 30))
            let commentLen = Int(Self.readUInt16LE(data, at: pos + 32))
            let localOffset = Int(Self.readUInt32LE(data, at: pos + 42))
            let headerEnd = pos + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cdOffset + cdSize else {
                throw TeamError.workerUnavailable("Truncated PPTX directory entry")
            }
            let nameData = data.subdata(in: (pos + 46)..<(pos + 46 + nameLen))
            guard let name = String(data: nameData, encoding: .utf8),
                  !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\0") else {
                throw TeamError.workerUnavailable("PPTX archive contains an unsafe entry path")
            }
            let segments = name.split(separator: "/")
            guard !segments.contains("..") else {
                throw TeamError.workerUnavailable("PPTX archive contains path traversal")
            }
            guard compressedSize >= 0, uncompressedSize >= 0,
                  uncompressedSize <= Self.maxEntryUncompressedBytes else {
                throw TeamError.workerUnavailable("PPTX entry '\(name)' exceeds decompression size limit")
            }
            // Only count XML/rels text entries toward the XML decompression budget; media binaries are skipped.
            if name.hasSuffix(".xml") || name.hasSuffix(".rels") {
                totalUncompressed += uncompressedSize
                guard totalUncompressed <= Self.maxTotalUncompressedBytes else {
                    throw TeamError.workerUnavailable("PPTX XML content exceeds safe decompression budget")
                }
            }
            map[name] = Entry(
                name: name,
                compressionMethod: method,
                crc32: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localOffset
            )
            pos = headerEnd
        }
        self.data = data
        self.entriesByName = map
    }

    func extract(_ name: String) throws -> Data {
        guard let entry = entriesByName[name] else {
            throw TeamError.workerUnavailable("PPTX entry '\(name)' not found")
        }
        let offset = entry.localHeaderOffset
        guard offset >= 0, offset + 30 <= data.count,
              Self.readUInt32LE(data, at: offset) == 0x04034b50 else {
            throw TeamError.workerUnavailable("Corrupt PPTX local header for '\(name)'")
        }
        let localNameLen = Int(Self.readUInt16LE(data, at: offset + 26))
        let localExtraLen = Int(Self.readUInt16LE(data, at: offset + 28))
        let payloadStart = offset + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= offset + 30, payloadEnd <= data.count else {
            throw TeamError.workerUnavailable("Truncated PPTX entry payload for '\(name)'")
        }
        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        let output: Data
        switch entry.compressionMethod {
        case 0:
            guard compressed.count == entry.uncompressedSize else {
                throw TeamError.workerUnavailable("Stored PPTX entry size mismatch for '\(name)'")
            }
            output = compressed
        case 8:
            output = try Self.inflateRawDeflate(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw TeamError.workerUnavailable("Unsupported ZIP compression method \(entry.compressionMethod) in PPTX")
        }
        let actualCRC = output.withUnsafeBytes { raw -> UInt32 in
            guard let base = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, base, uInt(output.count)))
        }
        guard actualCRC == entry.crc32 else {
            throw TeamError.workerUnavailable("CRC-32 mismatch while extracting PPTX entry '\(name)'")
        }
        return output
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        guard expectedSize <= maxEntryUncompressedBytes else {
            throw TeamError.workerUnavailable("Decompressed PPTX entry exceeds size limit")
        }
        if expectedSize == 0 { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw TeamError.workerUnavailable("Failed to initialize zlib decompressor")
        }
        defer { inflateEnd(&stream) }

        var output = Data(count: expectedSize)
        var resultStatus: Int32 = Z_OK
        compressed.withUnsafeBytes { inBytes in
            output.withUnsafeMutableBytes { outBytes in
                stream.next_in = UnsafeMutablePointer(mutating: inBytes.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(compressed.count)
                stream.next_out = outBytes.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(expectedSize)
                resultStatus = inflate(&stream, Z_FINISH)
            }
        }
        guard resultStatus == Z_STREAM_END, Int(stream.total_out) == expectedSize else {
            throw TeamError.workerUnavailable("Corrupt or oversized deflate stream in PPTX archive")
        }
        return output
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

// MARK: - OpenXML PPTX Parser

/// Pure-Swift OpenXML PPTX extractor: parses presentation slide order, slide text, tables,
/// speaker notes, and non-text visual element indicators (images, charts, diagrams).
enum PPTXOpenXMLParser {
    static func extract(data: Data, path: String, sha256: String) throws -> TeamPreparedInput {
        let archive = try HardenedZipArchive(data: data)
        guard archive.entriesByName["[Content_Types].xml"] != nil else {
            throw TeamError.workerUnavailable("Archive is missing [Content_Types].xml and is not a valid PPTX")
        }
        let slidePaths = try orderedSlidePaths(in: archive)
        guard !slidePaths.isEmpty else {
            throw TeamError.workerUnavailable("PPTX presentation contains no slides")
        }
        guard slidePaths.count <= TeamDocumentInputPreparation.maximumSlidesOrPages else {
            throw TeamError.workerUnavailable("PPTX presentation has \(slidePaths.count) slides, exceeding the \(TeamDocumentInputPreparation.maximumSlidesOrPages)-slide team limit; split the deck")
        }

        var slideBlocks: [String] = []
        var totalCharacters = 0
        var totalImages = 0
        var totalCharts = 0

        for (index, slidePath) in slidePaths.enumerated() {
            try Task.checkCancellation()
            let slideNumber = index + 1
            let slideData = try archive.extract(slidePath)
            let parsed = try SlideXMLDelegate.parse(slideData)
            totalImages += parsed.imageCount
            totalCharts += parsed.chartCount

            var lines: [String] = ["# Slide \(slideNumber)"]
            if !parsed.body.isEmpty {
                lines.append(parsed.body)
            } else {
                lines.append("[no text on slide]")
            }

            if let notesPath = try notesPathForSlide(slidePath, in: archive),
               archive.entriesByName[notesPath] != nil {
                let notesData = try archive.extract(notesPath)
                let notes = try SlideXMLDelegate.parse(notesData)
                if !notes.body.isEmpty {
                    lines.append("[Speaker Notes]\n\(notes.body)")
                }
            }

            var visualParts: [String] = []
            if parsed.imageCount > 0 { visualParts.append("\(parsed.imageCount) image(s)") }
            if parsed.chartCount > 0 { visualParts.append("\(parsed.chartCount) chart(s)") }
            if parsed.diagramCount > 0 { visualParts.append("\(parsed.diagramCount) diagram(s)") }
            if !visualParts.isEmpty {
                lines.append("[Visual elements: \(visualParts.joined(separator: ", ")) — graphics/layout not visually rendered]")
            }

            let block = lines.joined(separator: "\n")
            totalCharacters += block.count + 2
            guard totalCharacters <= TeamDocumentInputPreparation.maximumDocumentCharacters else {
                throw TeamError.workerUnavailable("PPTX extracted text exceeds the \(TeamDocumentInputPreparation.maximumDocumentCharacters)-character document limit; split the presentation without claiming full coverage")
            }
            slideBlocks.append(block)
        }

        let content = slideBlocks.joined(separator: "\n\n")
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TeamError.workerUnavailable("PPTX presentation produced no extractable content")
        }
        var visualSummary = "no slide rasterization"
        if totalImages > 0 || totalCharts > 0 {
            visualSummary = "\(totalImages) image(s) and \(totalCharts) chart(s) detected; no slide rasterization"
        }
        return TeamPreparedInput(
            path: path,
            sha256: sha256,
            content: content,
            parser: "pptx-openxml-v1; extracted \(slidePaths.count)/\(slidePaths.count) slides (text, tables, speaker notes); \(visualSummary)",
            pageCount: slidePaths.count,
            visualPages: nil
        )
    }

    private static func orderedSlidePaths(in archive: HardenedZipArchive) throws -> [String] {
        if archive.entriesByName["ppt/presentation.xml"] != nil,
           archive.entriesByName["ppt/_rels/presentation.xml.rels"] != nil {
            let presData = try archive.extract("ppt/presentation.xml")
            let relsData = try archive.extract("ppt/_rels/presentation.xml.rels")
            let relIDs = try PresentationOrderDelegate.parse(presData)
            let relMap = try RelationshipsDelegate.parse(relsData)
            let ordered = relIDs.compactMap { relID -> String? in
                guard let target = relMap[relID] else { return nil }
                let resolved = resolveRelative(target: target, baseDirectory: "ppt")
                return archive.entriesByName[resolved] != nil ? resolved : nil
            }
            if !ordered.isEmpty { return ordered }
        }
        // Fallback: numeric order of ppt/slides/slideN.xml
        return archive.entriesByName.keys
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { lhs, rhs in
                let lNum = Int(lhs.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)) ?? Int.max
                let rNum = Int(rhs.dropFirst("ppt/slides/slide".count).dropLast(".xml".count)) ?? Int.max
                return lNum == rNum ? lhs < rhs : lNum < rNum
            }
    }

    private static func notesPathForSlide(_ slidePath: String, in archive: HardenedZipArchive) throws -> String? {
        let filename = (slidePath as NSString).lastPathComponent
        let dir = (slidePath as NSString).deletingLastPathComponent
        let relsPath = "\(dir)/_rels/\(filename).rels"
        guard archive.entriesByName[relsPath] != nil else { return nil }
        let relsData = try archive.extract(relsPath)
        let notesTargets = try RelationshipsDelegate.parseByTypeSuffix(relsData, suffix: "/notesSlide")
        guard let target = notesTargets.first else { return nil }
        return resolveRelative(target: target, baseDirectory: dir)
    }

    private static func resolveRelative(target: String, baseDirectory: String) -> String {
        if target.hasPrefix("/") {
            return String(target.dropFirst())
        }
        var parts = baseDirectory.split(separator: "/").map(String.init)
        for segment in target.split(separator: "/").map(String.init) {
            if segment == "." || segment.isEmpty { continue }
            if segment == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(segment)
            }
        }
        return parts.joined(separator: "/")
    }

    // MARK: XML Delegates

    private final class PresentationOrderDelegate: NSObject, XMLParserDelegate {
        private var relIDs: [String] = []

        static func parse(_ data: Data) throws -> [String] {
            let delegate = PresentationOrderDelegate()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            guard parser.parse() else {
                throw TeamError.workerUnavailable("Malformed ppt/presentation.xml")
            }
            return delegate.relIDs
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if elementName == "p:sldId" || elementName.hasSuffix(":sldId") || elementName == "sldId" {
                if let rid = attributeDict["r:id"] ?? attributeDict["id"] {
                    relIDs.append(rid)
                }
            }
        }
    }

    private final class RelationshipsDelegate: NSObject, XMLParserDelegate {
        private var byID: [String: String] = [:]
        private var byType: [(type: String, target: String)] = []

        static func parse(_ data: Data) throws -> [String: String] {
            let delegate = RelationshipsDelegate()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            guard parser.parse() else {
                throw TeamError.workerUnavailable("Malformed OpenXML relationships file")
            }
            return delegate.byID
        }

        static func parseByTypeSuffix(_ data: Data, suffix: String) throws -> [String] {
            let delegate = RelationshipsDelegate()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            guard parser.parse() else { return [] }
            return delegate.byType.filter { $0.type.hasSuffix(suffix) }.map(\.target)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if elementName == "Relationship" || elementName.hasSuffix(":Relationship") {
                if let id = attributeDict["Id"], let target = attributeDict["Target"] {
                    byID[id] = target
                    if let type = attributeDict["Type"] {
                        byType.append((type: type, target: target))
                    }
                }
            }
        }
    }

    private final class SlideXMLDelegate: NSObject, XMLParserDelegate {
        struct ParsedSlide {
            let body: String
            let imageCount: Int
            let chartCount: Int
            let diagramCount: Int
        }

        private var paragraphs: [String] = []
        private var currentParagraph = ""
        private var inTextRun = false
        private var inTableRow = false
        private var inTableCell = false
        private var currentRowCells: [String] = []
        private var currentCellParagraphs: [String] = []
        private var imageCount = 0
        private var chartCount = 0
        private var diagramCount = 0

        static func parse(_ data: Data) throws -> ParsedSlide {
            let delegate = SlideXMLDelegate()
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            guard parser.parse() else {
                throw TeamError.workerUnavailable("Malformed slide XML in PPTX")
            }
            let body = delegate.paragraphs
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return ParsedSlide(
                body: body,
                imageCount: delegate.imageCount,
                chartCount: delegate.chartCount,
                diagramCount: delegate.diagramCount
            )
        }

        private static func localName(_ element: String) -> String {
            if let colon = element.lastIndex(of: ":") {
                return String(element[element.index(after: colon)...])
            }
            return element
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let local = Self.localName(elementName)
            switch local {
            case "tr":
                inTableRow = true
                currentRowCells = []
            case "tc":
                inTableCell = true
                currentCellParagraphs = []
            case "p":
                currentParagraph = ""
            case "t":
                inTextRun = true
            case "br":
                currentParagraph += "\n"
            case "tab":
                currentParagraph += "\t"
            case "pic":
                imageCount += 1
            case "chart":
                chartCount += 1
            case "relIds":
                if elementName.hasPrefix("dgm:") { diagramCount += 1 }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inTextRun {
                currentParagraph += string
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            let local = Self.localName(elementName)
            switch local {
            case "t":
                inTextRun = false
            case "p":
                let trimmed = currentParagraph.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    if inTableCell {
                        currentCellParagraphs.append(trimmed)
                    } else {
                        paragraphs.append(trimmed)
                    }
                }
                currentParagraph = ""
            case "tc":
                if inTableRow {
                    currentRowCells.append(currentCellParagraphs.joined(separator: " "))
                }
                currentCellParagraphs = []
                inTableCell = false
            case "tr":
                let row = currentRowCells.joined(separator: " | ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !row.isEmpty {
                    paragraphs.append("| \(row) |")
                }
                currentRowCells = []
                inTableRow = false
            default:
                break
            }
        }
    }
}
