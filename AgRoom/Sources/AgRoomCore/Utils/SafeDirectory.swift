import Darwin
import Foundation

enum SafeFileError: Error { case missing, unsafePath, storage, capacity, tooLarge, changed, exists }

/// Walk components relative to pinned directory descriptors, never through user links.
final class SafeDirectoryHandle {
    let fd: Int32
    static func checkName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw SafeFileError.unsafePath
        }
    }
    private init(fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }

    convenience init(url: URL, create: Bool) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.pathComponents.contains(".."), !url.path.utf8.contains(0) else { throw SafeFileError.unsafePath }
        var directory = SafeDirectoryHandle(fd: Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        guard directory.fd >= 0 else { throw SafeFileError.storage }
        let rawPath = url.path
        // Foundation canonicalizes the system temp directory back to /var even
        // after resolvingSymlinksInPath. Expand only these fixed macOS aliases;
        // user-controlled links at any level remain forbidden.
        let path = rawPath == "/var" || rawPath == "/tmp" || rawPath.hasPrefix("/var/") || rawPath.hasPrefix("/tmp/") ? "/private" + rawPath : rawPath
        for component in path.split(separator: "/").map(String.init) {
            directory = try directory.child(component, create: create)
        }
        let copied = fcntl(directory.fd, F_DUPFD_CLOEXEC, 0)
        guard copied >= 0 else { throw SafeFileError.storage }
        self.init(fd: copied)
    }

    func child(_ name: String, create: Bool, exclusive: Bool = false) throws -> SafeDirectoryHandle {
        try Self.checkName(name)
        if create, mkdirat(fd, name, 0o700) != 0, exclusive || errno != EEXIST { throw SafeFileError.storage }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else {
            throw errno == ENOENT ? SafeFileError.missing : SafeFileError.unsafePath
        }
        return SafeDirectoryHandle(fd: child)
    }

    func exists(_ name: String) -> Bool {
        guard (try? Self.checkName(name)) != nil else { return false }
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    func names(limit: Int = 512) throws -> [String] {
        let copied = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard copied >= 0 else { throw SafeFileError.storage }
        guard let stream = fdopendir(copied) else { Darwin.close(copied); throw SafeFileError.storage }
        defer { closedir(stream) }
        var result: [String] = []
        // A corrupt or externally populated directory cannot cause an unbounded scan.
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            if name != "." && name != ".." { result.append(name) }
            guard result.count <= limit else { throw SafeFileError.capacity }
        }
        return result
    }

    func read(_ name: String, limit: Int) throws -> Data {
        try Self.checkName(name)
        return try withRegularFile(name, limit: limit) { descriptor, _ in try Self.read(fd: descriptor, limit: limit) }
    }

    /// Pin the leaf and verify both the open descriptor and directory entry after the operation.
    func withRegularFile<T>(_ name: String, limit: Int, _ body: (Int32, stat) throws -> T) throws -> T {
        try Self.checkName(name)
        let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? SafeFileError.missing : SafeFileError.unsafePath }
        defer { Darwin.close(file) }
        var before = stat(), after = stat(), current = stat()
        guard fstat(file, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else { throw SafeFileError.unsafePath }
        guard before.st_size >= 0, before.st_size <= limit else { throw SafeFileError.tooLarge }
        let result = try body(file, before)
        guard fstat(file, &after) == 0, fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == current.st_dev, before.st_ino == current.st_ino,
              before.st_size == after.st_size, before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw SafeFileError.changed }
        return result
    }

    /// Publish with no replacement. APFS clones keep data private and copy on write.
    func copyFile(_ name: String, to destination: SafeDirectoryHandle, as target: String, limit: Int) throws {
        try Self.checkName(target)
        let temp = ".copy-" + UUID().uuidString
        defer { _ = unlinkat(destination.fd, temp, 0) }
        try withRegularFile(name, limit: limit) { source, info in
            try Task.checkCancellation()
            if fclonefileat(source, destination.fd, temp, UInt32(CLONE_NOOWNERCOPY)) == 0 {
                guard fchmodat(destination.fd, temp, 0o600, 0) == 0 else { throw SafeFileError.storage }
                return
            }
            // A readable file can still forbid cloning its metadata (e.g. a provider export).
            // Fall back only to reading the same pinned descriptor, never reopen by pathname.
            guard [ENOTSUP, EXDEV, EINVAL, ENOSYS, EPERM, EACCES].contains(errno) else { throw SafeFileError.storage }
            let output = openat(destination.fd, temp, O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY, 0o600)
            guard output >= 0 else { throw SafeFileError.storage }
            defer { Darwin.close(output) }
            let reader = FileHandle(fileDescriptor: source, closeOnDealloc: false)
            let writer = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            var copied = 0
            while let chunk = try reader.read(upToCount: 128 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= limit - copied else { throw SafeFileError.tooLarge }
                try writer.write(contentsOf: chunk)
                copied += chunk.count
            }
            guard copied == info.st_size else { throw SafeFileError.changed }
        }
        try Task.checkCancellation()
        guard renameatx_np(destination.fd, temp, destination.fd, target, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? SafeFileError.exists : SafeFileError.storage
        }
    }

    static func read(fd: Int32, limit: Int) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw SafeFileError.unsafePath }
        guard info.st_size <= limit else { throw SafeFileError.tooLarge }
        guard info.st_size >= 0 else { throw SafeFileError.storage }
        guard limit >= 0 else { throw SafeFileError.tooLarge }
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        var buffer = Data(count: min(64 * 1024 - 1, limit) + 1)
        while data.count <= limit {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress!, min($0.count - 1, limit - data.count) + 1)
            }
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw SafeFileError.storage }
            data.append(buffer.prefix(count))
        }
        guard data.count <= limit else { throw SafeFileError.tooLarge }
        return data
    }

    func write(_ data: Data, name: String) throws {
        try Self.checkName(name)
        let temporary = ".pending-" + UUID().uuidString
        let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw SafeFileError.storage }
        defer { Darwin.close(file); _ = unlinkat(fd, temporary, 0) }
        try data.withUnsafeBytes { bytes in
            var count = 0
            while count < bytes.count {
                let written = Darwin.write(file, bytes.baseAddress!.advanced(by: count), bytes.count - count)
                if written < 0 { if errno == EINTR { continue }; throw SafeFileError.storage }
                guard written > 0 else { throw SafeFileError.storage }
                count += written
            }
        }
        guard fsync(file) == 0, renameat(fd, temporary, fd, name) == 0 else { throw SafeFileError.storage }
        guard fsync(fd) == 0 else { throw SafeFileError.storage }
    }

    func checkRegular(_ name: String, missingOK: Bool = true, limit: Int = 64 * 1024 * 1024) throws {
        try Self.checkName(name)
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if missingOK && errno == ENOENT { return }
            throw SafeFileError.storage
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw SafeFileError.unsafePath }
        guard info.st_size <= limit else { throw SafeFileError.tooLarge }
    }

    /// macOS fdescfs does not support opening children through /dev/fd/<dirfd>.
    /// SQLite needs a real pathname; obtain it from the already validated handle
    /// and verify its directory identity before and after opening the connection.
    func kernelURL() throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard path.withUnsafeMutableBufferPointer({ fcntl(fd, F_GETPATH, $0.baseAddress!) }) == 0 else {
            throw SafeFileError.unsafePath
        }
        let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let url = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self), isDirectory: true)
        try verifyIdentity(at: url)
        return url
    }

    func verifyIdentity(at url: URL) throws {
        let current = try SafeDirectoryHandle(url: url, create: false)
        var original = stat(), reopened = stat()
        guard fstat(fd, &original) == 0, fstat(current.fd, &reopened) == 0,
              original.st_dev == reopened.st_dev, original.st_ino == reopened.st_ino else {
            throw SafeFileError.unsafePath
        }
    }

    func removeFile(_ name: String, missingOK: Bool = false) throws {
        try Self.checkName(name)
        if unlinkat(fd, name, 0) != 0, !(missingOK && errno == ENOENT) { throw SafeFileError.storage }
    }

    func removeTree(_ name: String, depth: Int = 0, entryLimit: Int = 512) throws {
        try Self.checkName(name)
        guard depth < 8 else { throw SafeFileError.unsafePath }
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw SafeFileError.storage }
        if info.st_mode & S_IFMT == S_IFDIR {
            let directory = try child(name, create: false)
            for child in try directory.names(limit: entryLimit) { try directory.removeTree(child, depth: depth + 1, entryLimit: entryLimit) }
            guard unlinkat(fd, name, AT_REMOVEDIR) == 0 else { throw SafeFileError.storage }
        } else {
            // Unlink links themselves; never follow them during deletion.
            try removeFile(name)
        }
    }
}
