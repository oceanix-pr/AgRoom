import SwiftUI
import AgRoomCore

// MARK: - Turn Anchor Model

/// Pure value model representing one user-initiated conversation turn.
/// Equatable so SwiftUI skips re-rendering the navigator while assistant replies stream.
struct ChatTurnAnchor: Identifiable, Equatable, Sendable {
    /// Scroll target ID (the user message that opened this turn).
    let id: UUID
    /// 1-based ordinal displayed in the hover preview list.
    let index: Int
    /// Single-line trimmed summary of the user prompt.
    let preview: String
    fileprivate static func makePreview(from message: ChatMessage) -> String {
        // Stop at the first extra visible character. A whitespace-only suffix
        // must not produce an ellipsis on an exactly full preview.
        var preview = ""
        var pendingSpace = false
        for character in message.content {
            if character.isWhitespace {
                pendingSpace = !preview.isEmpty
                continue
            }
            if pendingSpace { preview.append(" ") }
            pendingSpace = false
            preview.append(character)
            if preview.utf8.count > 44, preview.count > 44 {
                return String(preview.prefix(44)) + "…"
            }
        }
        if !preview.isEmpty { return preview }
        if let firstAttachment = message.attachments?.first {
            return firstAttachment.name
        }
        return "…"
    }
}

/// One index per chat model. Loading/replacing history and editing a question
/// invalidate it explicitly. Streaming changes only the assistant body.
@MainActor
final class ChatTurnIndex {
    private struct Key: Equatable {
        let sessionID: UUID
        let count: Int
        let first: UUID?
        let last: UUID?
    }
    private var key: Key?
    private(set) var turns: [ChatTurnAnchor] = []
    private var owners: [UUID: UUID] = [:]
    private(set) var rebuildCount = 0

    func invalidate() {
        key = nil
        turns.removeAll()
        owners.removeAll()
    }

    @discardableResult
    func update(_ session: ChatSession) -> [ChatTurnAnchor] {
        let messages = session.messages
        let next = Key(sessionID: session.id, count: messages.count, first: messages.first?.id, last: messages.last?.id)
        guard key != next else { return turns }
        var anchors: [ChatTurnAnchor] = []
        var lookup: [UUID: UUID] = [:]
        lookup.reserveCapacity(messages.count)
        for message in messages {
            if message.role == .user {
                anchors.append(.init(id: message.id, index: anchors.count + 1,
                                     preview: ChatTurnAnchor.makePreview(from: message)))
            }
            if let owner = anchors.last?.id { lookup[message.id] = owner }
        }
        turns = anchors
        owners = lookup
        key = next
        rebuildCount += 1
        return turns
    }

    func owner(of messageID: UUID?) -> UUID? { messageID.flatMap { owners[$0] } }
}

// MARK: - Turn Navigator View

/// Floating Apple-style vertical pill rail for quick jumping between conversation turns.
///
/// Design & performance notes:
/// - Renders as a minimal frosted pill of rounded horizontal ticks; active turn is emphasized.
/// - Hovering the rail smoothly opens a floating preview card with single-line turn summaries.
/// - Pure value-type state with cancellable hover grace task (cancelled on disappear — zero leaks).
/// - Stable user message IDs preserve row identity while the assistant streams.
struct ChatTurnNavigator: View {
    let turns: [ChatTurnAnchor]
    let activeTurnID: UUID?
    var edge: HorizontalEdge = .trailing
    var railWidth: CGFloat = 28
    let onSelect: (UUID) -> Void

    private static let cardWidth: CGFloat = 272
    private static let rowHeight: CGFloat = 30
    private static let rowSpacing: CGFloat = 2
    private static let cardPadding: CGFloat = 8
    private static let maxVisibleRows: Int = 9

    @State private var isRailHovered = false
    @State private var isPopoverHovered = false
    @State private var hoveredTurnID: UUID?
    @State private var showPreviewCard = false
    @State private var dismissTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var effectiveActiveID: UUID? {
        activeTurnID ?? turns.last?.id
    }

    private var indexColumnWidth: CGFloat {
        turns.count >= 100 ? 24 : (turns.count >= 10 ? 20 : 14)
    }

    private var cardContentHeight: CGFloat {
        let visibleCount = min(turns.count, Self.maxVisibleRows)
        return CGFloat(visibleCount) * Self.rowHeight
            + CGFloat(max(0, visibleCount - 1)) * Self.rowSpacing
            + Self.cardPadding * 2
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            if edge == .trailing, showPreviewCard {
                previewCard
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .trailing)))
            }
            pillRail
            if edge == .leading, showPreviewCard {
                previewCard
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
            }
        }
        .onDisappear {
            dismissTask?.cancel()
            dismissTask = nil
        }
    }

    // MARK: - Pill Rail

    private var isEngaged: Bool {
        isRailHovered || isPopoverHovered || showPreviewCard
    }

    private var pillRail: some View {
        Group {
            if turns.count > 18 {
                ScrollView(.vertical, showsIndicators: false) {
                    tickStack
                }
                .frame(maxHeight: 220)
            } else {
                tickStack
            }
        }
        .frame(width: railWidth)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                        : AnyShapeStyle(.ultraThinMaterial)
                )
                .opacity(isEngaged ? 1 : 0)
        }
        .overlay {
            Capsule()
                .stroke(Color.primary.opacity(isEngaged ? 0.09 : 0), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(isEngaged ? 0.08 : 0), radius: 8, y: 2)
        .opacity(isEngaged ? 1 : 0.72)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isEngaged)
        .contentShape(Capsule())
        .onHover { hovering in
            isRailHovered = hovering
            updatePreviewVisibility()
        }
    }

    private var tickStack: some View {
        LazyVStack(spacing: 6) {
            ForEach(turns) { turn in
                let isActive = turn.id == effectiveActiveID
                let isHovered = turn.id == hoveredTurnID
                Button {
                    selectTurn(turn.id)
                } label: {
                    Capsule()
                        .fill(tickColor(isActive: isActive, isHovered: isHovered))
                        .frame(
                            width: isActive ? 16 : (isHovered ? 13 : 10),
                            height: isActive ? 3 : 2.5
                        )
                        .frame(width: 16, height: 7, alignment: .center)
                        .contentShape(Rectangle())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: isActive)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: isHovered)
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        hoveredTurnID = turn.id
                    } else if hoveredTurnID == turn.id {
                        hoveredTurnID = nil
                    }
                }
                .accessibilityLabel(Text("\(turn.index). \(turn.preview)"))
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
    }

    private func tickColor(isActive: Bool, isHovered: Bool) -> Color {
        if isActive { return .primary.opacity(0.85) }
        if isHovered { return .primary.opacity(0.55) }
        return .primary.opacity(0.24)
    }

    // MARK: - Hover Preview Card

    private var previewCard: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: turns.count > Self.maxVisibleRows) {
                LazyVStack(alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(turns) { turn in
                        let isActive = turn.id == effectiveActiveID
                        let isHovered = turn.id == hoveredTurnID
                        Button {
                            selectTurn(turn.id)
                        } label: {
                            HStack(alignment: .center, spacing: 8) {
                                Text("\(turn.index)")
                                    .font(.system(size: 11, weight: isActive ? .semibold : .regular).monospacedDigit())
                                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                    .frame(width: indexColumnWidth, alignment: .trailing)
                                Text(turn.preview)
                                    .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.76))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Circle()
                                    .fill(Color.accentColor)
                                    .frame(width: 5, height: 5)
                                    .opacity(isActive ? 1 : 0)
                            }
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(
                                        isActive
                                            ? Color.accentColor.opacity(0.13)
                                            : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                                    )
                            )
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("\(turn.index). \(turn.preview)"))
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                        .id(turn.id)
                        .onHover { hovering in
                            if hovering {
                                hoveredTurnID = turn.id
                            } else if hoveredTurnID == turn.id {
                                hoveredTurnID = nil
                            }
                        }
                    }
                }
                .padding(Self.cardPadding)
            }
            .frame(width: Self.cardWidth, height: cardContentHeight)
            .onAppear {
                if let target = effectiveActiveID {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                        : AnyShapeStyle(.regularMaterial)
                )
                .overlay {
                    if !reduceTransparency {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.45))
                    }
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
        .shadow(color: .black.opacity(0.05), radius: 2, y: 1)
        .onHover { hovering in
            isPopoverHovered = hovering
            updatePreviewVisibility()
        }
    }

    // MARK: - Actions & Hover Grace

    private func selectTurn(_ id: UUID) {
        dismissTask?.cancel()
        dismissTask = nil
        onSelect(id)
        withAccessibleAnimation(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
            showPreviewCard = false
        }
    }

    private func updatePreviewVisibility() {
        dismissTask?.cancel()
        dismissTask = nil
        if isRailHovered || isPopoverHovered {
            if !showPreviewCard {
                withAccessibleAnimation(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                    showPreviewCard = true
                }
            }
        } else {
            dismissTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled, !isRailHovered, !isPopoverHovered else { return }
                withAccessibleAnimation(.easeOut(duration: 0.14), reduceMotion: reduceMotion) {
                    showPreviewCard = false
                }
            }
        }
    }
}
