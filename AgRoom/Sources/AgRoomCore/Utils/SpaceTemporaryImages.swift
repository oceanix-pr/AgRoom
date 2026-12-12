import Foundation
import Darwin

/// Private staging directories shared by the app and its background runs.
public struct SpaceTemporaryImages: Sendable {
    public enum Kind: String, CaseIterable, Sendable { case paste, browser, computer }
    let root: URL
    public init(root: URL = FileManager.default.temporaryDirectory) { self.root = root }

    private func folder(_ kind: Kind, _ space: AppSpace) -> URL {
        root.appendingPathComponent("agroom-\(kind.rawValue)-\(space.rawValue)", isDirectory: true)
    }

    public func write(_ data: Data, kind: Kind, space: AppSpace, ext: String = "png") throws -> URL {
        let prefix = kind == .paste ? "pasted-" : kind == .browser ? "browser_shot_" : "computer_shot_"
        let name = prefix + UUID().uuidString + "." + ext
        guard owns(name, kind) else { throw CocoaError(.fileWriteInvalidFileName) }
        let url = folder(kind, space)
        let directory = try AppDirectory(url: url, create: true)
        guard fchmod(directory.fd, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try directory.write(data, name: name)
        return url.appendingPathComponent(name)
    }

    private func owns(_ name: String, _ kind: Kind) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let prefix = kind == .paste ? "pasted-" : kind == .browser ? "browser_shot_" : "computer_shot_"
        guard parts[0].hasPrefix(prefix),
              (kind != .paste ? ["png", "jpg"] : ["png", "jpg", "jpeg", "gif", "webp"]).contains(String(parts[1])) else { return false }
        let id = String(parts[0].dropFirst(prefix.count))
        return UUID(uuidString: id) != nil || (kind == .browser && id.count == 8 && id.allSatisfy(\.isHexDigit))
    }

    public func discardFrame(_ url: URL, kind: Kind, space: AppSpace) {
        let parent = folder(kind, space)
        guard kind != .paste, url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path,
              owns(url.lastPathComponent, kind), let dir = try? AppDirectory(url: parent, create: false) else { return }
        remove(url.lastPathComponent, from: dir, olderThan: nil)
    }

    public func discardOrphanFrames(space: AppSpace) {
        for kind in [Kind.browser, .computer] {
            guard let dir = try? AppDirectory(url: folder(kind, space), create: false),
                  let names = try? dir.names(limit: 100_000) else { continue }
            for name in names where name.hasSuffix(".jpg") && owns(name, kind) {
                remove(name, from: dir, olderThan: nil)
            }
        }
    }

    public func discardPaste(_ url: URL, space: AppSpace) {
        let parent = folder(.paste, space)
        guard url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path,
              owns(url.lastPathComponent, .paste), let dir = try? AppDirectory(url: parent, create: false) else { return }
        remove(url.lastPathComponent, from: dir, olderThan: nil)
    }

    /// Scan textual snapshot fields only. Image payloads never need to be expanded to base64.
    public static func referencedNames<T: Encodable>(in snapshot: T) throws -> Set<String> {
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { _, encoder in
            var value = encoder.singleValueContainer()
            try value.encodeNil()
        }
        let text = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        guard text.contains("pasted-") || text.contains("browser_shot_") else { return [] }
        let pattern = #"(?:pasted-[0-9a-fA-F-]{36}\.(?:png|jpeg|jpg|gif|webp)|browser_shot_(?:[0-9a-fA-F-]{36}|[0-9a-fA-F]{8})\.png)"#
        let matches = try NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(matches.compactMap { Range($0.range, in: text).map { String(text[$0]) } })
    }

    public func prune(space: AppSpace, retaining namesInUse: Set<String> = [], now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-2 * 3600)
        for kind in Kind.allCases {
            guard let dir = try? AppDirectory(url: folder(kind, space), create: false),
                  let names = try? dir.names(limit: 100_000) else { continue }
            for name in names where !namesInUse.contains(name) && owns(name, kind) { remove(name, from: dir, olderThan: cutoff) }
        }
    }

    private func remove(_ name: String, from dir: AppDirectory, olderThan cutoff: Date?) {
        var info = stat()
        guard fstatat(dir.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              cutoff.map({ Double(info.st_mtimespec.tv_sec) < $0.timeIntervalSince1970 }) ?? true else { return }
        _ = unlinkat(dir.fd, name, 0)
    }
}
