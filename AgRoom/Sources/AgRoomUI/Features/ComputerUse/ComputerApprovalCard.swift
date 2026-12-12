import AgRoomCore
import SwiftUI

struct ComputerApprovalCard: View {
    let pending: PendingConfirmation
    let approval: InteractionApproval
    let onDecision: (ConfirmationDecision) -> Void
    @State private var allowRound = true
    @State private var permissions: ComputerPermissions?
    private var tint: Color { approval.risk == .high ? .red : .orange }
    private var isControlLease: Bool { ["computer_launch", "computer_act"].contains(pending.toolName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(ChatView.localizedToolName(pending.toolName), systemImage: "macwindow")
                .font(.headline).foregroundStyle(tint)
            Text(verbatim: approval.target).font(.body.monospaced()).textSelection(.enabled)
                .environment(\.layoutDirection, .leftToRight)
            ForEach(Array(approval.actions.enumerated()), id: \.offset) { _, detail in
                let parts = detail.split(separator: " ", maxSplits: 1)
                if let key = parts.first, ComputerAction.Kind(rawValue: String(key)) != nil {
                    Text(L.string("computer.action." + key) + " " + (parts.count > 1 ? String(parts[1]) : ""))
                } else { Text(verbatim: detail) }
            }
            if let mode = approval.desktopMode {
                Label(L.string("computer.mode." + mode.rawValue),
                      systemImage: mode == .background ? "macwindow.on.rectangle" : "cursorarrow.click.2")
                    .font(.headline)
            }
            if pending.toolName == "computer_launch" {
                Text(L.string("computer.backgroundLaunch")).font(.callout)
            } else if pending.toolName == "computer_settings" {
                Text(L.string(approval.actions.isEmpty ? "computer.settings.open" : "computer.settings.wallpaper"))
                    .font(.callout)
            } else if pending.toolName == "computer_act" {
                if approval.desktopMode == .background {
                    Text(L.string("computer.backgroundHelp")).font(.callout)
                } else {
                    Text(L.string("computer.refocus")).font(.callout)
                    Text(L.string("computer.interrupt")).font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup(L.string("computer.details")) {
                    ScrollView { Text(verbatim: pending.argumentsDisplay).font(.caption.monospaced()).textSelection(.enabled) }
                        .frame(maxHeight: 160)
                }
            } else {
                Text(L.string(approval.visual ? "computer.visual" : "computer.observe")).font(.callout)
            }
            if approval.irreversible {
                Label(L.string("computer.high"), systemImage: "exclamationmark.triangle").foregroundStyle(tint)
            }
            if !["computer_settings", "computer_launch", "computer_list_apps"].contains(pending.toolName), let permissions {
                ComputerPermissionRows(status: permissions, tool: pending.toolName)
            }
            if pending.requirement?.roundKey != nil {
                Toggle(L.string(isControlLease ? "computer.allowAppControlRound" : "computer.allowReadRound"), isOn: $allowRound)
            }
            HStack {
                Spacer()
                Button(L.string("chat.confirm.reject")) { onDecision(.reject) }.keyboardShortcut(.cancelAction)
                Button(L.string(approval.desktopMode == .foreground ? "computer.allowForeground" : "chat.confirm.approve_once")) {
                    onDecision(.init(approved: true, allowRound: allowRound && pending.requirement?.roundKey != nil, persistRule: false))
                }.buttonStyle(.borderedProminent).tint(tint)
            }
        }
        .padding(12)
        .background(tint.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .task { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        guard !["computer_settings", "computer_launch", "computer_list_apps"].contains(pending.toolName) else { return }
        let value = ComputerPermissions.current()
        if permissions != value { permissions = value }
    }
}

/// An opt-in mirror of the live card, with no separate approval path. The panel
/// cannot become key, and a stale click cannot approve the next pending call.
@MainActor
private final class BackgroundApprovalPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

extension ChatViewModel {
    func presentBackgroundApproval(_ pending: PendingConfirmation) async {
        guard let id = pending.approvalID, let run = activeRun?.interactions?.run,
              run.active, run.owner.space == space, run.owner.sessionID == activeSessionId,
              UserDefaults.standard.bool(forKey: "computer.floatingApproval." + space.rawValue),
              EngineHostCapabilities.computerToolNames.contains(pending.toolName),
              let approval = pending.requirement?.presentation?.interaction, approval.desktopMode != .foreground,
              let screen = NSScreen.main else { return }
        let area = screen.visibleFrame
        let width = min(400, area.width - 32), height = min(380, area.height - 32)
        let panel = BackgroundApprovalPanel(contentRect: CGRect(x: area.maxX - width - 16, y: area.maxY - height - 16,
            width: width, height: height), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let view = ScrollView {
            ComputerApprovalCard(pending: pending, approval: approval) { [weak self, weak panel] decision in
                guard let self, run.active, self.foregroundChatVisible, self.activeRun?.interactions?.run === run,
                      self.pendingConfirmation?.approvalID == id, self.activeSessionId == run.owner.sessionID,
                      !self.isRunningHere else { return }
                panel?.orderOut(nil)
                self.confirmPending(approved: decision.approved, alwaysAllow: decision.allowRound)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .environment(\.layoutDirection, LanguageManager.shared.layoutDirection)
        panel.contentView = NSHostingView(rootView: view)
        let registration = UUID()
        let ended = AsyncStream<Void> { continuation in
            run.register(registration) { continuation.finish() }
        }
        defer {
            run.unregister(registration)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        guard run.active, !Task.isCancelled, pendingConfirmation?.approvalID == id else { return }
        panel.orderFrontRegardless()
        for await _ in ended { }
    }
}
