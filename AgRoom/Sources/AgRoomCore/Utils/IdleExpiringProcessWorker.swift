import Darwin
import Foundation

/// A private, length-framed pipe. One serial queue owns the child and every descriptor.
final class IdleExpiringProcessWorker: ManagedSubprocessOwner, @unchecked Sendable {
    typealias Failure = SubprocessChannelError

    struct Configuration: Equatable, Sendable {
        let executable: URL
        let model: URL
        let identity: String
        var prefix: Data? = nil
    }

    private let lifetime: ManagedSubprocessLifetime
    private let generationLock = NSLock()
    private var generation = CancellationGate()
    private var channelGeneration: CancellationGate?
    private var channel: ManagedSubprocessChannel<LengthPrefixedFramer>?
    private var configuration: Configuration?
    private var outputLimit = 0

    init(label: String) {
        lifetime = ManagedSubprocessLifetime(label: label)
        lifetime.register(self)
    }
    deinit { lifetime.dispose { close() } }
    func shutdown() {
        let previous = generationLock.withLock {
            let previous = generation
            generation = CancellationGate()
            return previous
        }
        previous.markCancelled()
        lifetime.sync { if channelGeneration === previous { close() } }
    }

    func request(_ frames: [Data], configuration: Configuration, timeout: TimeInterval, limit: Int) async throws -> [Data] {
        let cancellation = CancellationGate()
        let current = generationLock.withLock { generation }
        let cancelled: @Sendable () -> Bool = { cancellation.isCancelled || current.isCancelled }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let frames = try frames.map(LengthPrefixedFramer.encode)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lifetime.queue.async { [self] in
                    do {
                        if cancelled() { throw CancellationError() }
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
                        if channelGeneration !== current || self.configuration != configuration || outputLimit != limit || channel?.isLive != true {
                            close()
                            let process = Process()
                            process.executableURL = configuration.executable
                            process.arguments = [configuration.model.path, "--stdio", "--offline"]
                            process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
                            let pipe = try ManagedSubprocessChannel(process: process, framer: LengthPrefixedFramer(limit: limit),
                                label: "local-inference", outgoingLimit: 65_540)
                            channel = pipe
                            channelGeneration = current
                            self.configuration = configuration
                            outputLimit = limit
                            if let prefix = configuration.prefix {
                                _ = try pipe.exchange(LengthPrefixedFramer.encode(prefix), expectsReply: false,
                                    deadline: deadline, cancelled: cancelled) { _ in .ignore }
                            }
                        }
                        guard let channel else { throw Failure.disconnected }
                        let result = try frames.map {
                            try channel.exchange($0, expectsReply: true, deadline: deadline,
                                cancelled: cancelled) { .result($0) }
                        }
                        lifetime.arm(seconds: 90) { [weak self] in self?.close() }
                        continuation.resume(returning: result)
                    } catch {
                        if channelGeneration === current { close() }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: { cancellation.markCancelled() }
    }

    private func close() {
        lifetime.cancelTimer()
        channel?.close()
        channel = nil
        channelGeneration = nil
        configuration = nil
    }
}
