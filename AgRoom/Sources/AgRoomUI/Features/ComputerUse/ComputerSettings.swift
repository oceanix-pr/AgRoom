import AgRoomCore
import AppKit
import SwiftUI

struct ComputerPermissionRows: View {
    let status: ComputerPermissions
    var tool: String? = nil

    var body: some View {
        if tool == nil || !status.accessibility { row("accessibility", "Accessibility", status.accessibility) }
        if tool == nil || (tool == "computer_screenshot" && !status.recording) { row("recording", "ScreenCapture", status.recording) }
        if tool == nil || (tool == "computer_act" && !status.monitoring) { row("monitoring", "ListenEvent", status.monitoring) }
    }

    private func row(_ title: String, _ pane: String, _ granted: Bool) -> some View {
        LabeledContent(L.string("computer." + title)) {
            ViewThatFits(in: .horizontal) {
                HStack { statusLabel(granted); openButton(pane) }
                VStack(alignment: .trailing) { statusLabel(granted); openButton(pane) }
            }
        }
    }
    private func statusLabel(_ granted: Bool) -> some View {
        Label(L.string(granted ? "settings.permissions.granted" : "settings.permissions.denied"),
              systemImage: granted ? "checkmark.circle" : "exclamationmark.circle")
            .foregroundStyle(granted ? Color.secondary : .orange).font(.caption)
    }
    private func openButton(_ pane: String) -> some View {
        Button(L.string("settings.permissions.open_settings")) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
                NSWorkspace.shared.open(url)
            }
        }.controlSize(.small)
    }
}

enum ComputerCursorStyle: String, CaseIterable {
    case preview, desktop, hidden
    static func key(_ space: AppSpace) -> String { "computer.cursor." + space.rawValue }
    static func current(_ space: AppSpace) -> Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key(space)) ?? "") ?? .preview
    }
}

struct ComputerSettings: View {
    let scope: SpaceScope
    @State private var enabled = false
    @State private var cursor: ComputerCursorStyle = .preview
    @State private var pending = true
    @State private var failed = false
    @State private var status: ComputerPermissions?
    @State private var generation = UUID()

    var body: some View {
        Section {
            Toggle(L.string("computer.enable"), isOn: Binding(get: { enabled }, set: { value in save(value) }))
                .disabled(pending || scope.selectedSpace != scope.space)
            Picker(L.string("computer.cursor"), selection: Binding(get: { cursor }, set: { style in
                guard scope.selectedSpace == scope.space else { return }
                cursor = style
                UserDefaults.standard.set(style.rawValue, forKey: ComputerCursorStyle.key(scope.space))
            })) {
                ForEach(ComputerCursorStyle.allCases, id: \.self) { style in
                    Text(L.string("computer.cursor." + style.rawValue)).tag(style)
                }
            }
            FloatingApprovalPreference(space: scope.space).id(scope.space)
            if let status { ComputerPermissionRows(status: status) }
            if failed { Text(L.string("computer.settingsError")).foregroundStyle(.red) }
        } header: {
            Text(L.string("computer.title"))
        } footer: {
            Text(L.string("computer.help") + "\n" + L.string("computer.backgroundHelp"))
        }
        .task(id: scope.space) {
            let token = UUID()
            generation = token
            cursor = ComputerCursorStyle.current(scope.space)
            refresh()
            do {
                guard let service = scope.makeProductPreferencesService() else { throw InteractionError.unavailable }
                let value = try await service.load(Bool.self, key: "computer-use") ?? false
                guard !Task.isCancelled, generation == token, scope.selectedSpace == scope.space else { return }
                enabled = value; pending = false
            } catch { if generation == token && !Task.isCancelled { failed = true } }
        }
        .onDisappear { generation = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        let value = ComputerPermissions.current()
        if status != value { status = value }
    }
    private func save(_ value: Bool) {
        guard !pending, scope.selectedSpace == scope.space, let service = scope.makeProductPreferencesService() else { return }
        let token = generation
        pending = true
        if !value { ChatRunRegistry.shared.revokeDesktop(in: scope.space) }
        Task {
            do {
                try await service.save(value, key: "computer-use")
                guard token == generation, scope.selectedSpace == scope.space else { return }
                enabled = value; failed = false
            } catch { if token == generation, scope.selectedSpace == scope.space { failed = true } }
            if token == generation, scope.selectedSpace == scope.space { pending = false }
        }
    }
}

private struct FloatingApprovalPreference: View {
    @AppStorage private var enabled: Bool
    init(space: AppSpace) {
        _enabled = AppStorage(wrappedValue: false, "computer.floatingApproval." + space.rawValue)
    }
    var body: some View {
        Toggle(L.string("computer.floatingApproval"), isOn: $enabled)
    }
}
