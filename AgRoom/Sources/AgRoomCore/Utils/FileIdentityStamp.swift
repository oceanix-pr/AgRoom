import Darwin
import Foundation

/// Use the identity alone for live databases, whose own writes change size and times.
struct FileIdentityStamp: Sendable, Equatable {
    struct Identity: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
    }
    let identity: Identity
    let bytes: Int
    let modifiedSeconds: Int
    let modifiedNanos: Int
    let changedSeconds: Int
    let changedNanos: Int

    var fingerprint: String {
        "\(identity.device)-\(identity.inode)-\(bytes)-\(modifiedSeconds)-\(modifiedNanos)-\(changedSeconds)-\(changedNanos)"
    }

    static func read(_ url: URL) throws -> Self {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return try Self(info)
    }

    static func opened(_ descriptor: Int32) throws -> Self {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return try Self(info)
    }

    init(_ info: stat) throws {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size >= 0 else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        identity = .init(device: UInt64(bitPattern: Int64(info.st_dev)), inode: UInt64(info.st_ino))
        bytes = Int(info.st_size)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }
}
