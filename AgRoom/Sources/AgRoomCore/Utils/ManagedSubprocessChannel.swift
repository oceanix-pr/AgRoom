import Darwin
import Foundation

/// Framing and descriptors are confined to one owner's serial queue.
protocol SubprocessWireFramer {
    mutating func feed(_ data: UnsafeRawBufferPointer) throws
    mutating func nextFrame() throws -> Data?
}

enum SubprocessChannelError: Error { case invalidFrame, disconnected, timeout }

struct LengthPrefixedFramer: SubprocessWireFramer {
    let limit: Int
    private var buffer = Data()
    init(limit: Int) { self.limit = limit }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count <= limit + 65_540 - buffer.count else { throw SubprocessChannelError.invalidFrame }
        buffer.append(contentsOf: bytes)
    }
    mutating func nextFrame() throws -> Data? {
        guard buffer.count >= 4 else { return nil }
        let count = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard count > 0, count <= limit else { throw SubprocessChannelError.invalidFrame }
        guard buffer.count >= 4 + count else { return nil }
        let data = Data(buffer.dropFirst(4).prefix(count))
        buffer.removeFirst(count + 4)
        compactBuffer(&buffer)
        return data
    }
    static func encode(_ data: Data) throws -> Data {
        guard !data.isEmpty, data.count <= 65_536 else { throw SubprocessChannelError.invalidFrame }
        var length = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(data)
        return frame
    }
}

protocol ManagedSubprocessOwner: AnyObject, Sendable { func shutdown() }

/// The registry owns no worker. Shutdown callbacks and process I/O always run outside its lock.
public final class ManagedSubprocessLifetime: @unchecked Sendable {
    private final class WeakOwner: @unchecked Sendable {
        weak var owner: (any ManagedSubprocessOwner)?
        init(_ owner: any ManagedSubprocessOwner) { self.owner = owner }
    }
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var owners: [WeakOwner] = []
    }
    private static let registry = Registry()
    let queue: DispatchQueue
    private let key = DispatchSpecificKey<Void>()
    private let pressure: DispatchSourceMemoryPressure
    private var expiry: DispatchWorkItem?

    init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        queue.setSpecific(key: key, value: ())
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        pressure.resume()
    }
    func register(_ owner: any ManagedSubprocessOwner) {
        pressure.setEventHandler { [weak owner] in owner?.shutdown() }
        Self.registry.lock.withLock {
            Self.registry.owners.removeAll { $0.owner == nil }
            Self.registry.owners.append(WeakOwner(owner))
        }
    }
    public static func shutdownAllWorkers() {
        let live = registry.lock.withLock { registry.owners.compactMap(\.owner) }
        for owner in live { owner.shutdown() }
    }
    func sync(_ operation: () -> Void) {
        if DispatchQueue.getSpecific(key: key) != nil { operation() } else { queue.sync(execute: operation) }
    }
    func arm(seconds: Int, close: @escaping @Sendable () -> Void) {
        cancelTimer()
        let item = DispatchWorkItem(block: close)
        expiry = item
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }
    func cancelTimer() { expiry?.cancel(); expiry = nil }
    func dispose(_ close: () -> Void) { pressure.cancel(); sync(close) }
}

final class ManagedSubprocessChannel<Framer: SubprocessWireFramer> {
    enum Action { case ignore, control(Data), result(Data) }
    private let process: Process
    private let input = Pipe(), output = Pipe(), errors: Pipe?
    private let label: String
    private let outgoingLimit: Int
    private var framer: Framer
    private var pendingControl = Data()
    private var closed = false
    var isLive: Bool { !closed && process.isRunning }

    init(process: Process, framer: Framer, label: String, outgoingLimit: Int, drainErrors: Bool = false) throws {
        self.process = process
        self.framer = framer
        self.label = label
        self.outgoingLimit = outgoingLimit
        errors = drainErrors ? Pipe() : nil
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors.map { $0 as Any } ?? FileHandle.nullDevice
        let handles = [input.fileHandleForWriting, output.fileHandleForReading] + [errors?.fileHandleForReading].compactMap { $0 }
        for handle in handles {
            let flags = fcntl(handle.fileDescriptor, F_GETFL)
            guard flags >= 0, fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { throw SubprocessChannelError.disconnected }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw SubprocessChannelError.disconnected }
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errors?.fileHandleForWriting.close()
    }
    private func enqueue(_ data: Data) throws {
        guard data.count <= outgoingLimit - pendingControl.count else { throw SubprocessChannelError.invalidFrame }
        pendingControl.append(data)
    }
    func exchange(_ request: Data, expectsReply: Bool, deadline: TimeInterval, cancelled: () -> Bool,
                  receive: (Data) throws -> Action) throws -> Data {
        try enqueue(request)
        var result: Data? = expectsReply ? nil : Data()
        var received = 0
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if cancelled() { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw SubprocessChannelError.timeout }
            while result == nil, let frame = try framer.nextFrame() {
                switch try receive(frame) {
                case .ignore: continue
                case .control(let reply): try enqueue(reply)
                case .result(let value): result = value
                }
            }
            if let result, pendingControl.isEmpty { return result }
            var fds = [
                pollfd(fd: input.fileHandleForWriting.fileDescriptor, events: pendingControl.isEmpty ? 0 : Int16(POLLOUT), revents: 0),
                pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
                pollfd(fd: errors?.fileHandleForReading.fileDescriptor ?? -1, events: Int16(POLLIN), revents: 0)
            ]
            let count = poll(&fds, nfds_t(fds.count), 30)
            if count < 0 { if errno == EINTR { continue }; throw SubprocessChannelError.disconnected }
            if fds[0].revents & Int16(POLLOUT) != 0, !pendingControl.isEmpty {
                let n = pendingControl.withUnsafeBytes { Darwin.write(fds[0].fd, $0.baseAddress!, min($0.count, 16 * 1024)) }
                if n > 0 { pendingControl.removeFirst(n) }
                else if errno != EAGAIN && errno != EINTR { throw SubprocessChannelError.disconnected }
            }
            if !pendingControl.isEmpty, fds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw SubprocessChannelError.disconnected }
            for i in 1...2 where fds[i].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                let n = Darwin.read(fds[i].fd, &bytes, bytes.count)
                if n > 0 {
                    received += n
                    guard received <= 8 * 1024 * 1024 else { throw SubprocessChannelError.invalidFrame }
                    if i == 1 { try bytes.withUnsafeBytes { try framer.feed(.init(rebasing: $0.prefix(n))) } }
                } else if i == 1, n == 0 || (errno != EAGAIN && errno != EINTR) {
                    if let result, pendingControl.isEmpty { return result }
                    throw SubprocessChannelError.disconnected
                }
            }
        }
    }
    func close() {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        if process.isRunning { ProcessTerminator.terminate(process: process, label: label) }
        try? output.fileHandleForReading.close()
        try? errors?.fileHandleForReading.close()
    }
    deinit { close() }
}
