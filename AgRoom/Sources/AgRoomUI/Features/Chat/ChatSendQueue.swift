import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatViewModel {

    // MARK: - Send Queue（批量对话排队）

    enum SendMode: Equatable {
        case immediate
        case afterCurrent
    }

    /// 运行中预输入的下一轮对话（内存态：切会话保留、重启即清，不持久化）
    struct QueuedMessage: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let attachments: [URL]
        var references: [ChatMessageReference] = []
        /// 只发给模型的宿主指令，不显示在用户气泡中。
        let engineInstruction: String?
        var memoryExcluded = false
        var requireCompleteSources = false
        var submittedModel: ChatModelChoice? = nil
        var executionSpec: TurnExecutionSpec? = nil
    }

    /// 待发送队列：入队与出队都按会话隔离，避免「在 A 会话排队、切到 B 会话后
    /// 由 A 的回答收尾把消息发进 B」这类跨会话串发。
    /// 预留也按会话保存：一个会话的续发在途不会挡住另一个会话出队；
    /// 发送成功提交预留，失败把队头放回，切换会话不清别家预留。
    struct ChatSendQueue {
        struct ImmediateSend {
            let message: QueuedMessage
            var waitingForRunID: ChatRunID?
        }
        private struct Reservation {
            let message: QueuedMessage
            let isImmediate: Bool
        }
        /// 队列存属会话：所有变更都要求调用方给出明确会话 id
        private var queuesBySession: [UUID: [QueuedMessage]] = [:]
        /// 已获准续发，但必须等这个会话的其他写入结束。
        var waitingForSave: Set<UUID> = []
        /// 各会话已摘出但尚未确认发送完成的队头（发送成功提交 / 失败回退）
        private var reservationsBySession: [UUID: Reservation] = [:]
        /// 立即发送有独立槽位，队列满员时仍可中断当前轮。必须等指定运行收尾后才能消费。
        private var immediateBySession: [UUID: ImmediateSend] = [:]
        var hasAnyPending: Bool {
            queuesBySession.values.contains { !$0.isEmpty } || !reservationsBySession.isEmpty || !immediateBySession.isEmpty
        }
        var attachmentURLs: [URL] {
            queuesBySession.values.flatMap { $0 }.flatMap(\.attachments)
                + reservationsBySession.values.flatMap { $0.message.attachments }
                + immediateBySession.values.flatMap { $0.message.attachments }
        }

        /// 队列上限：防止无限堆积（用户约定 50）
        static let limit = 50

        func queue(for sessionId: UUID) -> [QueuedMessage] {
            queuesBySession[sessionId] ?? []
        }

        func isEmpty(for sessionId: UUID) -> Bool {
            queue(for: sessionId).isEmpty
        }

        func immediate(for sessionId: UUID) -> ImmediateSend? { immediateBySession[sessionId] }

        func hasPending(for sessionId: UUID) -> Bool {
            !isEmpty(for: sessionId) || immediateBySession[sessionId] != nil || reservationsBySession[sessionId] != nil
        }

        @discardableResult
        mutating func requestImmediate(_ message: QueuedMessage, for sessionId: UUID, after runID: ChatRunID?) -> Bool {
            guard immediateBySession[sessionId] == nil, reservationsBySession[sessionId] == nil else { return false }
            immediateBySession[sessionId] = ImmediateSend(message: message, waitingForRunID: runID)
            return true
        }

        @discardableResult
        mutating func requestImmediate(id: UUID, for sessionId: UUID, after runID: ChatRunID?) -> Bool {
            guard let item = queuesBySession[sessionId]?.first(where: { $0.id == id }),
                  requestImmediate(item, for: sessionId, after: runID) else { return false }
            queuesBySession[sessionId]?.removeAll { $0.id == id }
            return true
        }

        /// 只接受实际等待的运行身份；迟到的其他运行不能提前释放待发消息。
        mutating func releaseImmediate(for sessionId: UUID, after runID: ChatRunID) {
            guard immediateBySession[sessionId]?.waitingForRunID == runID else { return }
            immediateBySession[sessionId]?.waitingForRunID = nil
        }

        func isFull(for sessionId: UUID) -> Bool {
            queue(for: sessionId).count >= Self.limit
        }

        /// 入队（守上限；满员由 UI 层禁发 + 这里双保险）
        mutating func enqueue(_ message: QueuedMessage, for sessionId: UUID) {
            guard !isFull(for: sessionId) else { return }
            queuesBySession[sessionId, default: []].append(message)
        }

        /// 预留该会话的队头用于发送；无消息可取或该会话已有预留返回 nil
        mutating func reserveNext(for sessionId: UUID) -> QueuedMessage? {
            guard reservationsBySession[sessionId] == nil else { return nil }
            if let immediate = immediateBySession[sessionId] {
                guard immediate.waitingForRunID == nil else { return nil }
                immediateBySession[sessionId] = nil
                reservationsBySession[sessionId] = Reservation(message: immediate.message, isImmediate: true)
                return immediate.message
            }
            guard var queue = queuesBySession[sessionId], let first = queue.first else { return nil }
            queue.removeFirst()
            queuesBySession[sessionId] = queue.isEmpty ? nil : queue
            reservationsBySession[sessionId] = Reservation(message: first, isImmediate: false)
            return first
        }

        /// 发送成功：提交该会话预留（队头已真正发出，直接丢弃）
        mutating func commitReservation(for sessionId: UUID) {
            reservationsBySession[sessionId] = nil
        }

        /// 发送失败：把该会话队头放回队首，等下次续发重试，不丢消息
        mutating func rollbackReservation(for sessionId: UUID) {
            guard let reserved = reservationsBySession[sessionId] else { return }
            reservationsBySession[sessionId] = nil
            if reserved.isImmediate {
                immediateBySession[sessionId] = ImmediateSend(message: reserved.message, waitingForRunID: nil)
            } else {
                queuesBySession[sessionId, default: []].insert(reserved.message, at: 0)
            }
        }

        /// 移除指定会话中某条
        mutating func remove(id: UUID, for sessionId: UUID) {
            if immediateBySession[sessionId]?.message.id == id { immediateBySession[sessionId] = nil }
            guard var queue = queuesBySession[sessionId] else { return }
            queue.removeAll { $0.id == id }
            queuesBySession[sessionId] = queue.isEmpty ? nil : queue
        }

        /// 清空指定会话队列（删除会话时同时清掉其积压，避免悬挂条目）
        mutating func removeAll(for sessionId: UUID) {
            queuesBySession[sessionId] = nil
            reservationsBySession[sessionId] = nil
            immediateBySession[sessionId] = nil
            waitingForSave.remove(sessionId)
        }
    }

    /// 活跃会话的队列（只读视图）
    var activeQueue: [QueuedMessage] {
        activeSessionId.map { sendQueue.queue(for: $0) } ?? []
    }

    var activeImmediateSend: QueuedMessage? {
        activeSessionId.flatMap { sendQueue.immediate(for: $0)?.message }
    }

    var sendQueueStatus: String? {
        if activeImmediateSend != nil {
            return L.string(isStoppingHere ? "chat.queue.stopping_then_send" : "chat.queue.immediate_pending")
        }
        if pendingConfirmation != nil { return L.string("chat.queue.waiting_confirmation") }
        if pendingQuestion != nil { return L.string("chat.queue.waiting_input") }
        return nil
    }

    func sendQueuedImmediately(id: UUID) {
        guard let sessionId = activeSessionId, canSendImmediately, canAcceptSend(for: sessionId) else { return }
        let run = runState.current(for: sessionId)
        guard sendQueue.requestImmediate(id: id, for: sessionId, after: run?.id) else { return }
        pauseGoalForUserTurn(in: sessionId)
        if let run { requestStop(run: run) } else { drainQueue(for: sessionId) }
    }

    /// 活跃会话是否有冻结的积压（空闲时的「发送」要先消化队头）
    var activeQueueHasBacklog: Bool {
        activeSessionId.map { sendQueue.hasPending(for: $0) } ?? false
    }

    var isQueueFull: Bool {
        activeSessionId.map { sendQueue.isFull(for: $0) } ?? false
    }

    /// 入队（内部守上限；满员由 UI 层禁发 + enqueue 双保险）。
    /// 显式接收目标会话 id：续发路径不得落到切换后的活跃会话上
    @discardableResult
    func enqueue(
        text: String,
        attachments: [URL],
        references: [ChatMessageReference] = [],
        engineInstruction: String? = nil,
        for sessionId: UUID?,
        requireCompleteSources: Bool = false,
        submittedModel: ChatModelChoice? = nil, executionSpec: TurnExecutionSpec? = nil
    ) -> Bool {
        guard let id = sessionId else { return false }
        guard !sendQueue.isFull(for: id) else { return false }
        sendQueue.enqueue(
            QueuedMessage(text: text, attachments: attachments, references: references, engineInstruction: engineInstruction,
                          memoryExcluded: memoryExclusion(for: id), requireCompleteSources: requireCompleteSources,
                          submittedModel: submittedModel ?? selectedChatModel(for: id), executionSpec: executionSpec),
            for: id
        )
        consumeMemoryExclusion(for: id)
        return true
    }

    /// 出队并立即发送队头（已就绪路径）。
    /// 目标会话空闲+无挂起+消息已加载才动作；发送失败把队头放回，不丢消息。
    func dequeueNext(sessionId: UUID? = nil) {
        guard let id = sessionId ?? activeSessionId else { return }
        drainQueue(for: id)
    }

    /// 待发送队列唯一入口：把「会话身份、可发送条件、消息就绪」三件事收在一处。
    /// - Parameter sessionId: 续发归属会话。运行收尾的自动续发必须传本轮归属会话
    ///   （切到别的会话后收尾，也继续续发本会话队列，不因界面切换而冻结）。
    /// - Parameter loadMessages: 消息未加载时是否按需加载后再续发。
    ///   只在活跃会话切换路径为 true：切会话时原会话的内存消息可能已被回收，
    ///   不加载就会只记一条日志、队列永远不出来。运行收尾路径必须为 false ——
    ///   此时会话内存态比库里新，从库重载会丢掉尚未落盘的流式正文。
    func drainQueue(for sessionId: UUID, loadMessages: Bool = false) {
        // 判定与动作都只针对目标会话：其他会话在跑/挂起不冻结本会话队列
        guard !isPreparingToQuit, canAcceptSend(for: sessionId), runState.current(for: sessionId) == nil,
              sendQueue.hasPending(for: sessionId), !preparingGoalSessions.contains(sessionId),
              pendingConfirmations[sessionId] == nil, pendingQuestions[sessionId] == nil else { return }
        guard savingCounts[sessionId, default: 0] == 0 else {
            sendQueue.waitingForSave.insert(sessionId)
            return
        }
        guard let idx = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        // 消息未加载（摘要态切换瞬间）时不出队：performSend 会静默失败导致队头丢失。
        // 判定用待发会话而非活跃会话——后台会话的积压不得因为「正在看别的会话」而丢
        guard sessions[idx].isMessagesLoaded else {
            if !loadMessages {
                HubLogger.shared.warning("Send queue waiting for unloaded session messages")
            }
            return
        }
        guard let next = sendQueue.reserveNext(for: sessionId) else { return }
        let sent = performSend(
            text: next.text,
            rawAttachments: next.attachments,
            references: next.references,
            engineInstruction: next.engineInstruction,
            sessionId: sessionId,
            submittedModel: next.submittedModel, executionSpec: next.executionSpec,
            requireCompleteSources: next.requireCompleteSources,
            memoryExcluded: next.memoryExcluded
        )
        if sent, let preparation = attachmentPreparations[sessionId] {
            Task {
                if await preparation.value { sendQueue.commitReservation(for: sessionId) }
                else { sendQueue.rollbackReservation(for: sessionId) }
            }
        } else if sent {
            sendQueue.commitReservation(for: sessionId)
        } else {
            sendQueue.rollbackReservation(for: sessionId)
        }
    }

    /// 活跃会话切换后补续发：回到有积压且空闲的会话时自动消化队头。
    /// 目标会话消息需要按需加载（且不能在有运行轮流式写回时加载），因此顺序是
    /// 先加载、再出队——否则「切回去也没有任何动作」
    func resumeQueueForActiveSession() async {
        guard let id = activeSessionId, sendQueue.hasPending(for: id) else { return }
        guard !isExecutionBlocked(id) else { return }
        // 运行中不加载消息：本会话内存态比库新，库快照会回退正在流式的正文
        if !isSessionRunning(id) {
            await loadMessagesIfNeeded()
        }
        drainQueue(for: id)
    }

    /// 移除队列中指定一条
    func removeQueuedMessage(id: UUID) {
        guard let sid = activeSessionId else { return }
        sendQueue.remove(id: id, for: sid)
    }

    /// 清空活跃会话队列
    func clearQueue() {
        guard let sid = activeSessionId else { return }
        sendQueue.removeAll(for: sid)
    }
}
