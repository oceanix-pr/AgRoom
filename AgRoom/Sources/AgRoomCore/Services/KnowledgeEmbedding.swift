import CryptoKit
import Foundation

/// 只有模型权重路径属于全局偏好；文本、分段与向量始终属于空间库。
public struct KnowledgeEmbeddingSettings: Sendable, Equatable {
    public static let enabledKey = "agroom.knowledge.embedding.enabled"
    public static let modelPathKey = "agroom.knowledge.embedding.modelPath"
    public static let modelFileName = "Qwen3-Embedding-0.6B-Q8_0.gguf"
    public static var defaultModelURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/AgRoom/models/Qwen3-Embedding-0.6B")
            .appendingPathComponent(modelFileName)
    }
    public var isEnabled: Bool
    public var modelPath: String

    public init(isEnabled: Bool = true, modelPath: String = Self.defaultModelURL.path) {
        self.isEnabled = isEnabled
        self.modelPath = modelPath
    }

    public static func load() -> Self {
        let defaults = UserDefaults.standard
        return Self(
            isEnabled: defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey),
            modelPath: defaults.string(forKey: modelPathKey) ?? defaultModelURL.path
        )
    }

    public func makeProvider() throws -> LocalKnowledgeEmbedder {
        guard isEnabled else { throw KnowledgeEmbeddingError.disabled }
        return try LocalKnowledgeEmbedder(modelURL: URL(fileURLWithPath: modelPath))
    }
}

/// 错误代码交给 UI 三语翻译；不传播含文档正文的进程输出。
public enum KnowledgeEmbeddingError: String, Error, Sendable {
    case disabled, modelMissing, invalidModel, runtimeMissing, inferenceFailed, invalidVector, timedOut, changed
}

public protocol KnowledgeEmbeddingProvider: Sendable {
    var indexIdentity: String { get }
    func embed(_ texts: [String], isQuery: Bool) async throws -> [[Float]]
}

public struct LocalKnowledgeEmbedder: KnowledgeEmbeddingProvider {
    public let indexIdentity: String
    let modelURL: URL
    let executableURL: URL

    public init(modelURL: URL, executableURL: URL? = nil) throws {
        let url = modelURL.standardizedFileURL.resolvingSymlinksInPath()
        guard url.pathExtension.lowercased() == "gguf",
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw KnowledgeEmbeddingError.modelMissing
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() } // 只清理只读句柄。
        guard let stamp = try? FileIdentityStamp.opened(handle.fileDescriptor),
              try handle.read(upToCount: 4) == Data("GGUF".utf8),
              try FileIdentityStamp.read(url) == stamp else {
            throw KnowledgeEmbeddingError.invalidModel
        }
        let executable = executableURL ?? Self.bundledExecutableURL()
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw KnowledgeEmbeddingError.runtimeMissing
        }
        self.modelURL = url
        self.executableURL = executable
        // 权重换路径/被替换即视为新索引；分段、前缀、pooling、维度也参与版本。
        let identity = "qwen3-0.6b/1024/last/l2/chunk-v1/prompt-v2/\(url.path)/\(stamp.fingerprint)"
        indexIdentity = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func bundledExecutableURL() -> URL? {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let relative = "EmbeddingRuntime/\(architecture)/llama-embedding"
        let main = Bundle.main
        let spmBundleURL = main.executableURL?.deletingLastPathComponent().appendingPathComponent("AgRoom_AgRoom.bundle")
        let candidates = [
            main.bundleURL.appendingPathComponent("Contents/Helpers/\(relative)"),
            main.resourceURL?.appendingPathComponent(relative),
            main.executableURL?.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Helpers/\(relative)"),
            spmBundleURL.flatMap { Bundle(url: $0)?.resourceURL }?.appendingPathComponent(relative)
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public func embed(_ texts: [String], isQuery: Bool) async throws -> [[Float]] {
        try await KnowledgeEmbeddingExecutor.shared.embed(texts, isQuery: isQuery, provider: self)
    }
}

/// 串行化 GPU 使用。仅持有执行互斥标记，不缓存查询、向量或空间服务。
/// 相邻批次共用离线模型，匿名管道按帧交换，空闲或内存压力时释放。
actor KnowledgeEmbeddingExecutor {
    static let shared = KnowledgeEmbeddingExecutor()
    private var isBusy = false

    func embed(_ texts: [String], isQuery: Bool, provider: LocalKnowledgeEmbedder) async throws -> [[Float]] {
        while isBusy { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        guard try LocalKnowledgeEmbedder(modelURL: provider.modelURL, executableURL: provider.executableURL).indexIdentity == provider.indexIdentity else {
            throw KnowledgeEmbeddingError.changed
        }
        isBusy = true
        defer { isBusy = false }
        guard !texts.isEmpty, texts.count <= 16 else { throw KnowledgeEmbeddingError.invalidVector }
        let result = try await Self.run(texts, isQuery: isQuery, provider: provider)
        guard try LocalKnowledgeEmbedder(modelURL: provider.modelURL, executableURL: provider.executableURL).indexIdentity == provider.indexIdentity else {
            throw KnowledgeEmbeddingError.changed
        }
        return result
    }

    private static func run(_ texts: [String], isQuery: Bool, provider: LocalKnowledgeEmbedder) async throws -> [[Float]] {
        // Byte fallback can consume one token per byte. Including instructions and
        // reserving special tokens makes this bound safe even for dense punctuation.
        let inputs = texts.enumerated().compactMap { index, text in
            embeddingFrame(text, isQuery: isQuery).map { (index, $0) }
        }
        var vectors = Array(repeating: [Float](repeating: 0, count: KnowledgeVector.dimension), count: texts.count)
        guard !inputs.isEmpty else { return vectors }
        do {
            let encoded = try await worker.request(inputs.map { $0.1 }, configuration: .init(executable: provider.executableURL,
                model: provider.modelURL, identity: provider.indexIdentity), timeout: 120, limit: KnowledgeVector.dimension * 4)
            guard encoded.count == inputs.count else { throw KnowledgeEmbeddingError.invalidVector }
            for (input, data) in zip(inputs, encoded) { vectors[input.0] = try KnowledgeVector.decode(data) }
            return vectors
        } catch IdleExpiringProcessWorker.Failure.timeout { throw KnowledgeEmbeddingError.timedOut }
        catch is CancellationError { throw CancellationError() }
        catch { throw KnowledgeEmbeddingError.inferenceFailed }
    }

    static func embeddingFrame(_ text: String, isQuery: Bool) -> Data? {
        let ignored = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let trimmed = text.trimmingCharacters(in: ignored)
        guard !trimmed.isEmpty else { return nil }
        let prefix = isQuery ? "Instruct: Given a question, retrieve relevant passages from personal notes and documents that answer the question.\nQuery: " : ""
        var data = Data(prefix.utf8)
        for scalar in trimmed.unicodeScalars {
            guard data.count + scalar.utf8.count <= 1_896 else { break }
            data.append(contentsOf: scalar.utf8)
        }
        return data
    }

    private static let worker = IdleExpiringProcessWorker(label: "com.agroom.embedding")

    private struct Output: Decodable {
        struct Entry: Decodable { let index: Int; let embedding: [Float] }
        let data: [Entry]
    }
    static func decodeOutput(_ data: Data, count: Int) throws -> [[Float]] {
        guard let text = String(data: data, encoding: .utf8),
              let start = text.range(of: "{\n  \"object\": \"list\""),
              let end = text.range(of: "\n}", range: start.lowerBound..<text.endIndex) else {
            throw KnowledgeEmbeddingError.invalidVector
        }
        let object = try JSONDecoder().decode(Output.self, from: Data(text[start.lowerBound..<end.upperBound].utf8))
        let entries = object.data.sorted { $0.index < $1.index }
        guard entries.map(\.index) == Array(0..<count) else { throw KnowledgeEmbeddingError.invalidVector }
        return try entries.map { try KnowledgeVector.normalized($0.embedding) }
    }
}

enum KnowledgeVector {
    static let dimension = 1024
    static func normalized(_ vector: [Float]) throws -> [Float] {
        guard vector.count == dimension, let normalized = SIMDVectorMath.normalize(vector, minimumNorm: 1e-10) else {
            throw KnowledgeEmbeddingError.invalidVector
        }
        return normalized
    }
    static func encode(_ vector: [Float]) throws -> Data {
        let normalized = try normalized(vector)
        return normalized.withUnsafeBufferPointer { pointer in Data(buffer: pointer) }
    }
    /// Vectors are normalized on insertion. Reuse one aligned copy buffer for sliced BLOBs.
    static func dot(_ query: [Float], encoded: Data, scratch: inout [Float]) -> Float? {
        guard query.count == dimension, encoded.count == dimension * MemoryLayout<Float>.stride else { return nil }
        return encoded.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            let score: Float?
            if Int(bitPattern: base).isMultiple(of: MemoryLayout<Float>.alignment) {
                score = SIMDVectorMath.dot(query, UnsafeBufferPointer(start: base.assumingMemoryBound(to: Float.self), count: dimension))
            } else {
                if scratch.count != dimension { scratch = [Float](repeating: 0, count: dimension) }
                scratch.withUnsafeMutableBytes { $0.copyMemory(from: raw) }
                score = SIMDVectorMath.dot(query, scratch)
            }
            guard let score, abs(score) <= 1.0001 else { return nil }
            return score
        }
    }

    static func decode(_ data: Data) throws -> [Float] {
        guard data.count == dimension * MemoryLayout<Float>.size else { throw KnowledgeEmbeddingError.invalidVector }
        // macOS 支持的平台均为小端；不依赖 Data 的对齐。
        return try normalized(data.withUnsafeBytes { bytes in
            (0..<dimension).map { bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        })
    }
}
