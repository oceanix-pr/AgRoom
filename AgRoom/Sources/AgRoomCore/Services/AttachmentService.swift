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

    public enum ImportError: String, LocalizedError, Equatable, Sendable, CaseIterable {
        case fileNotFound = "missing"
        case permissionDenied = "permission"
        case unsafePath
        case notRegularFile = "notRegular"
        case tooLarge
        case sourceChanged = "changed"
        case otherSpace = "space"
        case unreadable
        case destinationUnavailable = "destination"
        case destinationPermissionDenied = "destinationPermission"
        case diskFull
        case copyFailed

        public var errorDescription: String? {
            switch self {
            case .fileNotFound: return "The source file does not exist."
            case .permissionDenied: return "Permission to read the source file was denied."
            case .unsafePath: return "The source path contains a symbolic link or is unsafe."
            case .notRegularFile: return "The source is not a regular file."
            case .tooLarge: return "The file exceeds the 256 MiB attachment limit."
            case .sourceChanged: return "The source changed while it was being copied."
            case .otherSpace: return "Files from the other space cannot be imported directly."
            case .unreadable: return "The source file could not be read."
            case .destinationUnavailable: return "The attachment storage directory is unavailable."
            case .destinationPermissionDenied: return "Permission to write to attachment storage was denied."
            case .diskFull: return "There is not enough disk space to import the file."
            case .copyFailed: return "The file could not be copied."
            }
        }
    }

    /// Stable, path-free reasons for UI localization and diagnostic logs.
    public static func importFailureReason(_ error: any Error) -> ImportError {
        mappedImportError(error, destination: false)
    }

    fileprivate static func mappedImportError(_ error: any Error, destination: Bool) -> ImportError {
        if let reason = error as? ImportError { return reason }
        if let safe = error as? SafeFileError {
            return switch safe {
            case .missing: destination ? .destinationUnavailable : .fileNotFound
            case .unsafePath: destination ? .destinationUnavailable : .unsafePath
            case .tooLarge: .tooLarge
            case .changed: .sourceChanged
            case .storage, .capacity, .exists: destination ? .destinationUnavailable : .copyFailed
            }
        }
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain {
            return posixImportError(Int32(failure.code), destination: destination)
        }
        if failure.domain == NSCocoaErrorDomain {
            switch failure.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError: return destination ? .destinationUnavailable : .fileNotFound
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return destination ? .destinationPermissionDenied : .permissionDenied
            case NSFileWriteOutOfSpaceError: return .diskFull
            default: break
            }
            if let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
                return posixImportError(Int32(underlying.code), destination: destination)
            }
        }
        return destination ? .destinationUnavailable : .copyFailed
    }

    fileprivate static func posixImportError(_ code: Int32, destination: Bool = false) -> ImportError {
        switch code {
        case EACCES, EPERM: return destination ? .destinationPermissionDenied : .permissionDenied
        case ENOSPC, EDQUOT: return .diskFull
        case ENOENT: return destination ? .destinationUnavailable : .fileNotFound
        case ELOOP, ENOTDIR: return destination ? .destinationUnavailable : .unsafePath
        default: return destination ? .destinationUnavailable : .unreadable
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
        guard let owner = AppSpace(rawValue: space) else { throw ImportError.unsafePath }
        let other = attachmentsDirectory(space: owner == .work ? "personal" : "work").deletingLastPathComponent()
        return try importFile(at: sourceURL, destinationDirectory: isAudio(url: sourceURL)
            ? meetMemoDirectory : attachmentsDirectory(space: space), excluding: other)
    }

    /// Explicit composition for disposable native hosts; production destinations
    /// continue to be selected only by the public space-bound entry point.
    static func importFile(at sourceURL: URL, destinationDirectory: URL, excluding otherSpace: URL? = nil) throws -> URL {
        guard sourceURL.isFileURL else { throw ImportError.unsafePath }
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }
        if let otherSpace, FileAreaService.isInside(sourceURL, root: otherSpace) { throw ImportError.otherSpace }
        let source = try AttachmentImportSource(url: sourceURL, excluding: otherSpace)
        let destination: SafeDirectoryHandle
        do { destination = try SafeDirectoryHandle(url: destinationDirectory, create: true) }
        catch SafeFileError.storage { throw posixImportError(errno, destination: true) }
        catch { throw mappedImportError(error, destination: true) }
        let stamp = timestamp(), ext = sourceURL.pathExtension.lowercased()
        for sequence in 0..<10_000 {
            try Task.checkCancellation()
            let name = stamp + (sequence == 0 ? "" : "-\(sequence)") + (ext.isEmpty ? "" : "." + ext)
            // Avoid cloning/copying the whole file for every same-second collision.
            // copyFile still publishes with RENAME_EXCL if a competing writer wins.
            if destination.exists(name) { continue }
            do {
                try source.copyFile(to: destination, as: name)
                do { try destination.verifyIdentity(at: destinationDirectory) }
                catch { throw mappedImportError(error, destination: true) }
                return destinationDirectory.appendingPathComponent(name)
            } catch SafeFileError.exists { continue }
        }
        throw ImportError.destinationUnavailable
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

/// Only explicit user uploads use this reader. Managed storage and model tools
/// keep SafeDirectoryHandle's single-link policy. Imports always publish a new inode.
final class AttachmentImportSource {
    private let directory: FileHandle
    private let file: FileHandle
    private let url: URL
    private let otherSpace: URL?

    init(url: URL, excluding otherSpace: URL? = nil) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.pathComponents.contains(".."), !url.path.utf8.contains(0),
              (try? SafeDirectoryHandle.checkName(url.lastPathComponent)) != nil else { throw AttachmentService.ImportError.unsafePath }
        self.url = url
        self.otherSpace = otherSpace
        directory = try Self.openDirectory(url.deletingLastPathComponent())
        let descriptor = openat(directory.fileDescriptor, url.lastPathComponent, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw AttachmentService.posixImportError(errno) }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        _ = try snapshot()
        try verifySpace()
    }

    private static func openDirectory(_ url: URL) throws -> FileHandle {
        // A selected file needs directory search permission, not permission to
        // enumerate its parents. Never follow user-controlled directory links.
        var descriptor = Darwin.open("/", O_SEARCH | O_CLOEXEC)
        guard descriptor >= 0 else { throw AttachmentService.posixImportError(errno) }
        do {
            let raw = url.path
            let path = raw == "/var" || raw == "/tmp" || raw.hasPrefix("/var/") || raw.hasPrefix("/tmp/") ? "/private" + raw : raw
            for component in path.split(separator: "/") {
                let next = openat(descriptor, String(component), O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw AttachmentService.posixImportError(errno) }
                Darwin.close(descriptor)
                descriptor = next
            }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    func snapshot() throws -> stat {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw AttachmentService.posixImportError(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw AttachmentService.ImportError.notRegularFile }
        guard info.st_size >= 0, info.st_size <= AttachmentService.maximumFileBytes else { throw AttachmentService.ImportError.tooLarge }
        return info
    }

    /// A ctime-only change can be a provider finishing its export or removing a
    /// hard link. Retry once from the same descriptor; never accept an unstable copy.
    func verifySnapshot(_ before: stat) throws -> Bool {
        let after = try snapshot()
        var entry = stat(), pinnedParent = stat(), currentParent = stat()
        guard fstatat(directory.fileDescriptor, url.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_dev == before.st_dev, entry.st_ino == before.st_ino,
              after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw AttachmentService.ImportError.sourceChanged }
        let reopened = try Self.openDirectory(url.deletingLastPathComponent())
        guard fstat(directory.fileDescriptor, &pinnedParent) == 0, fstat(reopened.fileDescriptor, &currentParent) == 0,
              pinnedParent.st_dev == currentParent.st_dev, pinnedParent.st_ino == currentParent.st_ino else {
            throw AttachmentService.ImportError.sourceChanged
        }
        try verifySpace()
        return before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private func verifySpace() throws {
        guard let otherSpace else { return }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard path.withUnsafeMutableBufferPointer({ fcntl(file.fileDescriptor, F_GETPATH, $0.baseAddress!) }) == 0 else {
            throw AttachmentService.ImportError.unsafePath
        }
        let actual = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        guard !FileAreaService.isInside(actual, root: otherSpace) else { throw AttachmentService.ImportError.otherSpace }
    }

    func copyFile(to destination: SafeDirectoryHandle, as name: String) throws {
        try SafeDirectoryHandle.checkName(name)
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let before = try snapshot()
            let temporary = ".copy-" + UUID().uuidString
            defer { _ = unlinkat(destination.fd, temporary, 0) }
            if fclonefileat(file.fileDescriptor, destination.fd, temporary, UInt32(CLONE_NOOWNERCOPY)) == 0 {
                guard fchmodat(destination.fd, temporary, 0o600, 0) == 0 else {
                    throw AttachmentService.posixImportError(errno, destination: true)
                }
            } else {
                guard [ENOTSUP, EXDEV, EINVAL, ENOSYS, EPERM, EACCES].contains(errno) else {
                    throw AttachmentService.posixImportError(errno, destination: true)
                }
                try copyBytes(to: destination, name: temporary, size: before.st_size)
            }
            if try !verifySnapshot(before) {
                guard attempt == 0 else { throw AttachmentService.ImportError.sourceChanged }
                continue
            }
            try Task.checkCancellation()
            guard renameatx_np(destination.fd, temporary, destination.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw SafeFileError.exists }
                throw AttachmentService.posixImportError(errno, destination: true)
            }
            return
        }
    }

    private func copyBytes(to destination: SafeDirectoryHandle, name: String, size: off_t) throws {
        let descriptor = openat(destination.fd, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw AttachmentService.posixImportError(errno, destination: true) }
        let writer = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do { try file.seek(toOffset: 0) }
        catch { throw AttachmentService.importFailureReason(error) }
        var copied = 0
        while true {
            try Task.checkCancellation()
            let chunk: Data
            do { chunk = try file.read(upToCount: 128 * 1024) ?? Data() }
            catch { throw AttachmentService.importFailureReason(error) }
            if chunk.isEmpty { break }
            guard chunk.count <= AttachmentService.maximumFileBytes - copied else { throw AttachmentService.ImportError.tooLarge }
            do { try writer.write(contentsOf: chunk) }
            catch { throw AttachmentService.mappedImportError(error, destination: true) }
            copied += chunk.count
        }
        guard copied == size else { throw AttachmentService.ImportError.sourceChanged }
    }
}
