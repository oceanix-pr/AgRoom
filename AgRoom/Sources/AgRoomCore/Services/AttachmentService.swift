import Foundation
import Darwin

// MARK: - Attachment Service

/// 附件落地服务：用户交给调度 Agent 的文件按约定归档。
/// 音频文件必须存入 `~/Documents/MeetMemo/`，以年月日时分秒（yyyyMMddHHmmss）命名；
/// 其余文件存入空间附件目录 `Application Support/AgRoom/<space>/attachments/`。
public enum AttachmentService {

    /// 音频扩展名（落入 MeetMemo 约定的判定依据）
    public static let audioExtensions: Set<String> = [
        "m4a", "mp3", "wav", "aac", "flac", "ogg", "wma", "aiff", "aif"
    ]

    public enum ImportError: LocalizedError, Equatable {
        case fileNotFound
        case copyFailed(String)

        public var errorDescription: String? {
            switch self {
            case .fileNotFound: return "The source file does not exist."
            case .copyFailed(let reason): return "Failed to import the file: \(reason)"
            }
        }
    }

    /// MeetMemo 归档目录（音频专用，用户可读可改）
    public static var meetMemoDirectory: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("MeetMemo", isDirectory: true)
    }

    /// 空间附件目录（非音频文件）
    public static func attachmentsDirectory(space: String) -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent("AgRoom", isDirectory: true)
            .appendingPathComponent(space, isDirectory: true)
            .appendingPathComponent("attachments", isDirectory: true)
    }

    /// Conversation results are app-owned attachments, never implicit writes to
    /// the user's workspace. Exporting them continues to use the normal UI.
    public static func storeGeneratedImages(_ images: [EngineImage], space: AppSpace) throws -> [ChatAttachment] {
        try storeGeneratedImages(images, directory: attachmentsDirectory(space: space.rawValue))
    }

    static func storeGeneratedImages(_ images: [EngineImage], directory: URL) throws -> [ChatAttachment] {
        guard images.count == 1, images[0].mimeType == "image/png" else { throw ImageGenerationError.invalidImage }
        try CloudProvider.validateGeneratedPNG(images[0].data)
        do {
            let root = try SafeDirectoryHandle(url: directory, create: true)
            let name = "generated-" + UUID().uuidString + ".png"
            try root.write(images[0].data, name: name)
            return [.init(name: name, path: directory.appendingPathComponent(name).path, isImage: true)]
        } catch { throw ImageGenerationError.saveFailed }
    }

    /// 判断文件是否为音频（按扩展名）
    public static func isAudio(url: URL) -> Bool {
        audioExtensions.contains(url.pathExtension.lowercased())
    }

    /// 导入文件：拷贝到约定位置并返回落地路径。
    /// 音频 → `~/Documents/MeetMemo/yyyyMMddHHmmss.ext`
    /// 其他 → `<空间>/attachments/yyyyMMddHHmmss.ext`
    /// 同秒冲突时追加 `-1`、`-2` 序号（命名规则不变，仅消歧）。
    @discardableResult
    public static func importFile(at sourceURL: URL, space: String) throws -> URL {
        guard let owner = AppSpace(rawValue: space) else { throw SafeFileError.unsafePath }
        let other = attachmentsDirectory(space: owner == .work ? "personal" : "work").deletingLastPathComponent()
        guard !FileAreaService.isInside(sourceURL, root: other) else { throw SafeFileError.unsafePath }
        return try importFile(at: sourceURL, destinationDirectory: isAudio(url: sourceURL)
            ? meetMemoDirectory : attachmentsDirectory(space: space))
    }

    /// Explicit composition for disposable native hosts; production destinations
    /// continue to be selected only by the public space-bound entry point.
    static func importFile(at sourceURL: URL, destinationDirectory: URL) throws -> URL {
        guard sourceURL.isFileURL else { throw SafeFileError.unsafePath }
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }
        let source = try SafeDirectoryHandle(url: sourceURL.deletingLastPathComponent(), create: false)
        let destination = try SafeDirectoryHandle(url: destinationDirectory, create: true)
        let stamp = timestamp(), ext = sourceURL.pathExtension.lowercased()
        for sequence in 0..<10_000 {
            try Task.checkCancellation()
            let name = stamp + (sequence == 0 ? "" : "-\(sequence)") + (ext.isEmpty ? "" : "." + ext)
            // Avoid cloning/copying the whole file for every same-second collision.
            // copyFile still publishes with RENAME_EXCL if a competing writer wins.
            if destination.exists(name) { continue }
            do {
                try source.copyFile(sourceURL.lastPathComponent, to: destination, as: name, limit: maximumFileBytes)
                try destination.verifyIdentity(at: destinationDirectory)
                return destinationDirectory.appendingPathComponent(name)
            } catch SafeFileError.exists { continue }
            catch SafeFileError.missing { throw ImportError.fileNotFound }
        }
        throw SafeFileError.capacity
    }

    static let maximumFileBytes = 256 * 1024 * 1024

    /// 年月日时分秒命名（yyyyMMddHHmmss）
    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMddHHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }
}
