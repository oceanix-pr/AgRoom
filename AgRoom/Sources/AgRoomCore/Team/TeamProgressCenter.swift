import Foundation

// MARK: - Progress Entry

/// 某个子任务最近一次工具动作的快照。只存在内存，不落库；
/// 任务结束后由协调器清理。用于任务板显示“谁正在做什么”。
public struct TeamProgressEntry: Sendable, Equatable, Identifiable {
    public let taskID: UUID
    public let subtaskID: UUID
    public let subtaskTitle: String
    public let agentName: String
    public let toolName: String
    public let succeeded: Bool?
    public let duration: TimeInterval
    public let updatedAt: Date

    public var id: UUID { subtaskID }

    public init(
        taskID: UUID,
        subtaskID: UUID,
        subtaskTitle: String,
        agentName: String,
        toolName: String,
        succeeded: Bool?,
        duration: TimeInterval,
        updatedAt: Date = Date()
    ) {
        self.taskID = taskID
        self.subtaskID = subtaskID
        self.subtaskTitle = subtaskTitle
        self.agentName = agentName
        self.toolName = toolName
        self.succeeded = succeeded
        self.duration = max(0, duration)
        self.updatedAt = updatedAt
    }
}

// MARK: - Progress Center

/// Latest in-process progress, shared by the task board and the conversation inspector.
/// A task UUID from one space must not identify a task in another space (e.g. after restore).
public actor TeamProgressCenter {
    public static let shared = TeamProgressCenter()

    public struct Run: Hashable, Sendable {
        public let space: AppSpace
        public let taskID: UUID
        public init(space: AppSpace, taskID: UUID) { self.space = space; self.taskID = taskID }
    }

    private typealias Signal = AsyncStream<Void>.Continuation
    private var entries: [Run: [UUID: TeamProgressEntry]] = [:]
    private var observers: [Run: [UUID: Signal]] = [:]

    public init() {}

    func begin(_ run: Run, stage: UUID, title: String, agent: String) {
        store(.init(taskID: run.taskID, subtaskID: stage, subtaskTitle: title, agentName: agent,
                    toolName: "starting", succeeded: nil, duration: 0), in: run)
    }

    /// A late trace callback cannot recreate a cleared run or rewind a more recent tool update.
    func record(_ run: Run, stage: UUID, tool: String, succeeded: Bool, duration: TimeInterval, at date: Date) {
        guard let previous = entries[run]?[stage], previous.updatedAt <= date else { return }
        store(.init(taskID: run.taskID, subtaskID: stage, subtaskTitle: previous.subtaskTitle, agentName: previous.agentName,
                    toolName: tool, succeeded: succeeded, duration: duration, updatedAt: date), in: run)
    }

    private func store(_ entry: TeamProgressEntry, in run: Run) {
        entries[run, default: [:]][entry.subtaskID] = entry
        guard let listeners = observers[run] else { return }
        for signal in listeners.values { signal.yield(()) }
    }

    public func progress(in run: Run) -> [TeamProgressEntry] {
        (entries[run] ?? [:]).values.sorted { $0.updatedAt < $1.updatedAt }
    }

    /// Structured observation: register and take the first snapshot on the same actor. Only an
    /// invalidation is buffered, not one array per tool call. Cancellation releases the listener.
    public func observe(_ run: Run, receive: @Sendable ([TeamProgressEntry]) async -> Void) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        let (updates, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[run, default: [:]][id] = signal
        defer {
            observers[run]?[id] = nil
            if observers[run]?.isEmpty == true { observers[run] = nil }
            signal.finish()
        }
        signal.yield(())
        for await _ in updates {
            guard !Task.isCancelled else { return }
            await receive(progress(in: run))
        }
    }

    func clear(_ run: Run) {
        entries[run] = nil
        guard let listeners = observers.removeValue(forKey: run) else { return }
        for signal in listeners.values { signal.yield(()); signal.finish() }
    }
}
