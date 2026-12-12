import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

let chatSessionWidthRange = 180.0...360.0

let chatPanelWidthRange = 260.0...960.0

/// 右侧轨迹面板默认宽度：约占整个大窗体宽度的三分之一（夹在允许范围内）。
func defaultChatPanelWidth(available: CGFloat) -> Double {
    let third = Double(available) / 3.0
    return min(max(third, chatPanelWidthRange.lowerBound), chatPanelWidthRange.upperBound)
}

extension EnvironmentValues {
    @Entry var chatTranscriptDragWidth: CGFloat? = nil
}

struct ChatTranscriptViewport: ViewModifier {
    @Environment(\.chatTranscriptDragWidth) private var dragWidth

    func body(content: Content) -> some View {
        content
            .frame(width: dragWidth)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipped()
    }
}

/// Small transcripts can measure every row, including a streaming reply that changes height.
/// Longer conversations keep their offscreen Markdown views lazy.
struct ChatTranscriptRows<Rows: View>: View {
    let messageCount: Int
    @ViewBuilder let rows: Rows

    var body: some View {
        if messageCount <= 32 {
            VStack(alignment: .leading, spacing: 12) { rows }
                .scrollTargetLayout()
        } else {
            LazyVStack(alignment: .leading, spacing: 12) { rows }
                .scrollTargetLayout()
        }
    }
}

/// The divider moves the panes live. The transcript keeps its original proposal
/// until release so TextKit and Markdown tables only reflow at the final width.
struct ChatSplitLayout<Sessions: View, Conversation: View, Panel: View>: View {
    @Binding var sessionWidth: Double
    @Binding var panelWidth: Double?
    let sessionWidthKey: String
    let panelWidthKey: String
    let panelMode: RightPanelMode
    @ViewBuilder let sessions: Sessions
    @ViewBuilder let conversation: Conversation
    @ViewBuilder let panel: () -> Panel
    @State private var transcriptDragWidth: CGFloat?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let available = geometry.size.width
            let minimumDocked = chatSessionWidthRange.lowerBound + MeetLayout.minimumChatWidth
                + chatPanelWidthRange.lowerBound + 2 * SplitWidths.dividerWidth
            let docked = panelMode == .docked && available >= minimumDocked
            let resolvedPanelWidth = effectivePanelWidth(available: available)
            let widths = columnWidths(available: available, docked: docked, panelWidth: resolvedPanelWidth)
            let panelWidthBinding = Binding<Double>(
                get: { effectivePanelWidth(available: available) },
                set: { panelWidth = $0 }
            )
            HStack(spacing: 0) {
                sessions.frame(width: widths[0])
                SplitDivider(columnWidth: $sessionWidth, range: chatSessionWidthRange,
                             persistKey: sessionWidthKey, direction: 1) { dragging in
                    transcriptDragWidth = dragging ? widths[1] : nil
                }
                conversation
                    .environment(\.chatTranscriptDragWidth, transcriptDragWidth)
                    .frame(width: widths[1])
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .trailing) {
                        if !docked && panelMode != .closed {
                            floatingPanel(available: available, width: resolvedPanelWidth)
                        }
                    }
                if docked {
                    SplitDivider(columnWidth: panelWidthBinding, range: chatPanelWidthRange,
                                 persistKey: panelWidthKey, direction: -1) { dragging in
                        transcriptDragWidth = dragging ? widths[1] : nil
                    }
                    panel().frame(width: widths[2])
                }
            }
        }
    }

    private func effectivePanelWidth(available: CGFloat) -> Double {
        panelWidth ?? defaultChatPanelWidth(available: available)
    }

    private func columnWidths(available: CGFloat, docked: Bool, panelWidth: Double) -> [Double] {
        var columns = [
            SplitWidths.Column(width: sessionWidth, range: chatSessionWidthRange),
            SplitWidths.Column(width: 0, range: MeetLayout.minimumChatWidth...(.infinity), flexible: true)
        ]
        if docked { columns.append(.init(width: panelWidth, range: chatPanelWidthRange)) }
        return SplitWidths.resolve(available: available, dividers: columns.count - 1, columns: columns)
    }

    private func floatingPanel(available: CGFloat, width: Double) -> some View {
        panel()
            .frame(width: min(max(width, 280), max(280, available * 0.62)))
            .background(
                reduceTransparency
                    ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                    : AnyShapeStyle(.regularMaterial)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .padding(10)
            .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
    }
}
