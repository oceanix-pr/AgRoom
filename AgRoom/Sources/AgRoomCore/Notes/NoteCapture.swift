import Foundation
import AVFoundation

public enum NoteCaptureMode: String, CaseIterable, Sendable { case microphone, system, mixed, screen }

public struct NoteCaptureManifest: Codable, Sendable, Identifiable {
    public struct Part: Codable, Sendable, Identifiable {
        public let id: UUID
        public let name: String
        public let offset: TimeInterval
        public let source: String
        public var interrupted: Bool? = nil
        public init(id: UUID, name: String, offset: TimeInterval, source: String, interrupted: Bool? = nil) {
            self.id = id; self.name = name; self.offset = offset; self.source = source; self.interrupted = interrupted
        }
    }
    public let id: UUID
    public let noteID: UUID
    public let startedAt: Date
    public var parts: [Part]
    public var echoReduction: Bool? = true
    public var issues: [String]?
    public init(id: UUID, noteID: UUID, startedAt: Date, parts: [Part], echoReduction: Bool? = true, issues: [String]? = nil) {
        self.id = id; self.noteID = noteID; self.startedAt = startedAt; self.parts = parts
        self.echoReduction = echoReduction; self.issues = issues
    }
}

/// Files are always retained until their UUID-bound database imports all succeed.
/// The fixed space root is supplied by Hub; manifest names never grant path access.
public struct NoteCaptureRecovery: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }
    public func sessions() throws -> [NoteCaptureManifest] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        try Self.regularDirectory(root)
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]).filter { UUID(uuidString: $0.lastPathComponent) != nil }.map { directory in
            try Self.regularDirectory(directory)
            let url = directory.appendingPathComponent("manifest.json")
            let data = try Self.read(url, maximum: 256 * 1024)
            let manifest = try JSONDecoder().decode(NoteCaptureManifest.self, from: data)
            guard manifest.id.uuidString == directory.lastPathComponent, manifest.parts.count <= 2000 else { throw NoteStoreError.invalidContent }
            return manifest
        }.sorted { $0.startedAt < $1.startedAt }
    }
    public func discard(_ manifest: NoteCaptureManifest) throws {
        try Self.regularDirectory(root)
        let directory = root.appendingPathComponent(manifest.id.uuidString)
        try Self.regularDirectory(directory)
        try FileManager.default.removeItem(at: directory)
    }
    public func save(_ manifest: NoteCaptureManifest) throws {
        try Self.regularDirectory(root)
        let directory = root.appendingPathComponent(manifest.id.uuidString)
        try Self.regularDirectory(directory)
        try JSONEncoder().encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
    }
    public func recover(_ manifest: NoteCaptureManifest, store: NoteStore) async throws {
        guard try await store.get(id: manifest.noteID) != nil else { throw NoteStoreError.missing }
        let directory = root.appendingPathComponent(manifest.id.uuidString)
        try Self.regularDirectory(root); try Self.regularDirectory(directory)
        var playable: [UUID: URL] = [:], repaired: [URL] = []
        var issues = manifest.issues ?? []
        defer { for file in repaired { try? FileManager.default.removeItem(at: file) } }
        for part in manifest.parts {
            try Task.checkCancellation()
            guard [part.id.uuidString + ".caf", part.id.uuidString + ".mp4"].contains(part.name), part.offset.isFinite, part.offset >= 0, part.offset <= 28_800 else { throw NoteStoreError.invalidContent }
            let url = directory.appendingPathComponent(part.name)
            if part.interrupted == true, !FileManager.default.fileExists(atPath: url.path) || (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
                // A device failure before the first sample has no media bytes.
                // Archive its explicit evidence instead of inventing an audio file.
                let evidence = try JSONEncoder().encode(part)
                try await store.addMedia(id: part.id, noteID: manifest.noteID, name: part.source + "-no-samples.json", data: evidence)
                issues.append("unreadable-fragment")
                continue
            }
            try await store.addMediaFile(id: part.id, noteID: manifest.noteID, name: part.source + "-" + String(Int(part.offset)) + "." + URL(fileURLWithPath: part.name).pathExtension, file: url)
            // Empty / unplayable fragments are evidence, never silently discarded.
            var readable = url
            let duration = try? await AVURLAsset(url: url).load(.duration).seconds
            if duration?.isFinite != true || (duration ?? 0) <= 0 {
                guard let copy = await NotePCMRepair.playableCopy(url) else {
                    guard part.interrupted == true else { throw NoteStoreError.invalidContent }
                    issues.append("unreadable-fragment"); continue
                }
                repaired.append(copy); readable = copy
            }
            playable[part.id] = readable
        }
        guard !playable.isEmpty else { throw NoteStoreError.invalidContent }
        var echoCount = 0
        if manifest.echoReduction != false {
            let mic = manifest.parts.filter { $0.source == "microphone" && playable[$0.id] != nil }.sorted { $0.offset < $1.offset }
            let system = manifest.parts.filter { $0.source == "system" && playable[$0.id] != nil }.sorted { $0.offset < $1.offset }
            if let reduced = await NoteEchoReductionService.reduceEcho(micURLs: mic.compactMap { playable[$0.id] }, sysURLs: system.compactMap { playable[$0.id] }, deadline: Date().addingTimeInterval(120), isCancelled: { Task.isCancelled }) {
                for (index, part) in mic.enumerated() where index < reduced.micURLs.count { playable[part.id] = reduced.micURLs[index] }
                repaired += reduced.createdURLs; echoCount = reduced.createdURLs.count
            }
        }
        try Task.checkCancellation()
        if (manifest.parts.count > 1 || !repaired.isEmpty), try await !store.media(noteID: manifest.noteID).contains(where: { $0.id == manifest.id }) {
            let output = directory.appendingPathComponent("assembled.m4a")
            if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
            try await NoteAudioAssembler.assemble(manifest.parts.filter { playable[$0.id] != nil }.map {
                NoteAudioPart(url: playable[$0.id] ?? directory.appendingPathComponent($0.name), offset: $0.offset, source: $0.source)
            }, to: output)
            try await store.addMediaFile(id: manifest.id, noteID: manifest.noteID, name: "meeting.m4a", file: output)
        }
        try await store.saveCaptureReport(.init(id: manifest.id, noteID: manifest.noteID, startedAt: manifest.startedAt,
            fragments: manifest.parts.count, repaired: repaired.count - echoCount, echoReduced: echoCount, issues: Array(Set(issues)).sorted()))
        try FileManager.default.removeItem(at: directory)
    }
    public static func regularDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw NoteStoreError.invalidContent }
    }
    static func read(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .linkCountKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.linkCount == 1,
              let size = values.fileSize, size > 0, size <= maximum else { throw NoteStoreError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw NoteStoreError.tooLarge }
        return data
    }
}

public struct NoteStreamHeartbeat {
    public init() {}
    private var last = Date()
    public mutating func touch(at now: Date = Date()) { last = now }
    public func timedOut(at now: Date = Date()) -> Bool { now.timeIntervalSince(last) > 12 }
}
