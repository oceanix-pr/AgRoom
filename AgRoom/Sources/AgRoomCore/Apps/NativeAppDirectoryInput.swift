import Darwin
import Foundation
import UniformTypeIdentifiers

extension NativeAppWorkspace {
    /// Freeze explicitly selected directory contents before presenting the existing batch-import confirmation.
    public static func readSelectedDirectory(_ url: URL, space: AppSpace, contentTypes: [String]?, recursive: Bool,
                                            limit: Int = 32) async throws -> [NativeAppFileImport] {
        guard (1...32).contains(limit) else { throw NativeAppError(.tooLarge) }
        let task = Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try validateSelectedDirectory(url, space: space)
            let root = try AppDirectory(url: url, create: false)
            let origin = try root.kernelURL()
            var result: [NativeAppFileImport] = [], visited = 0, bytes = 0
            let types = contentTypes?.compactMap(UTType.init)
            func visit(_ directory: AppDirectory, depth: Int) throws {
                try Task.checkCancellation()
                guard depth <= 8 else { throw NativeAppError(.tooLarge) }
                let current = try directory.kernelURL()
                try validateSelectedDirectory(current, space: space)
                guard FileAreaService.isInside(current, root: origin) else { throw NativeAppError(.unsafePath) }
                for name in try directory.names(limit: 512).sorted() where !name.hasPrefix(".") {
                    try Task.checkCancellation()
                    visited += 1
                    guard visited <= 512 else { throw NativeAppError(.tooLarge) }
                    var info = stat()
                    guard fstatat(directory.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw NativeAppError(.storage) }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        if recursive { try visit(directory.child(name, create: false), depth: depth + 1) }
                    } else {
                        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw NativeAppError(.unsafePath) }
                        if let types {
                            guard let type = UTType(filenameExtension: (name as NSString).pathExtension), types.contains(where: { type.conforms(to: $0) }) else { continue }
                        }
                        guard result.count < limit, NativeAppDisk.validFileName(name) else { throw NativeAppError(.tooLarge) }
                        let data = try directory.read(name, limit: maximumFileBytes)
                        bytes += data.count
                        guard bytes <= 32 * 1024 * 1024 else { throw NativeAppError(.tooLarge) }
                        result.append(.init(name: name, data: data))
                    }
                }
                try directory.verifyIdentity(at: current)
            }
            try visit(root, depth: 0)
            try root.verifyIdentity(at: origin)
            return result
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
