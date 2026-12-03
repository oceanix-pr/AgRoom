import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

/// A tool receipt is a request for a user action, never directory authorization.
/// The current answer and exact workspace are checked again after the system picker.
@MainActor
enum WorkspaceFolderDraftCardPolicy {
    struct Origin: Equatable {
        let space: AppSpace
        let workspaceID: UUID
        let workspacePath: String
        let rootIdentity: TaskDirectoryIdentity
        let sessionID: UUID
        let sessionGeneration: Int
        let messageID: UUID
        let answerVersion: Int
        let runID: UUID
        let receiptID: UUID
    }

    enum Denial: Equatable {
        case leftContext, blocked, unavailable, changed
    }

    enum Check {
        case valid(Origin)
        case denied(Denial)
    }

    static func workspaceID(for session: ChatSession, in model: ChatViewModel) -> UUID? {
        if let raw = session.workspaceId { return UUID(uuidString: raw) }
        return model.workspaces.first(where: { $0.isDefault && $0.space == model.space })?.id
    }

    static func receipts(
        in message: ChatMessage,
        space: AppSpace,
        workspaceID: UUID,
        sessionID: UUID
    ) -> [WorkspaceFolderDraftReceipt] {
        guard message.role == .assistant,
              message.taskRun != nil, message.sourceTaskRunID == nil,
              message.runStatus == .succeeded || message.runStatus == .incomplete else { return [] }
        var seen = Set<UUID>()
        return (message.trace ?? []).compactMap { entry in
            guard entry.toolName == "workspace_folder_draft", entry.succeeded,
                  let receipt = try? WorkspaceFolderDraftReceipt.read(
                    entry.resultFull ?? entry.resultPreview,
                    space: space, workspaceID: workspaceID, sessionID: sessionID
                  ), seen.insert(receipt.id).inserted else { return nil }
            return receipt
        }
    }

    static func currentOrigin(
        receiptID: UUID,
        sessionID: UUID,
        messageID: UUID,
        space: AppSpace,
        spaceScope: SpaceScope,
        model: ChatViewModel
    ) -> Check {
        guard spaceScope.isCurrent && spaceScope.space == space, model.space == space,
              model.activeSessionId == sessionID else { return .denied(.leftContext) }
        model.reloadWorkspaces()
        guard let session = model.session(id: sessionID),
              let boundWorkspaceID = workspaceID(for: session, in: model) else {
            return .denied(.changed)
        }
        guard let workspace = model.exactAccessibleWorkspace(id: boundWorkspaceID) else {
            return .denied(.unavailable)
        }
        guard !model.hasBlockingWork(in: workspace) else { return .denied(.blocked) }
        guard let message = session.messages.first(where: { $0.id == messageID }),
              let runID = message.taskRun?.id,
              receipts(in: message, space: space, workspaceID: boundWorkspaceID, sessionID: sessionID)
                .contains(where: { $0.id == receiptID }) else { return .denied(.changed) }
        guard let identity = try? TaskDirectoryIdentity.capture(workspace.url) else {
            return .denied(.unavailable)
        }
        return .valid(.init(
            space: space, workspaceID: boundWorkspaceID,
            workspacePath: workspace.path, rootIdentity: identity,
            sessionID: sessionID, sessionGeneration: model.folderDraftSessionGeneration,
            messageID: messageID, answerVersion: message.activeVariationIndex,
            runID: runID, receiptID: receiptID
        ))
    }

    static func completionDenial(_ opened: Origin, current: Check) -> Denial? {
        guard case .valid(let now) = current else {
            if case .denied(let denial) = current { return denial }
            return .changed
        }
        if now.sessionGeneration != opened.sessionGeneration { return .leftContext }
        if now.rootIdentity != opened.rootIdentity { return .unavailable }
        return now == opened ? nil : .changed
    }
}

/// One active picker per card. Disappearing or switching context invalidates the
/// ticket, so an A → B → A round trip cannot revive the old panel callback.
struct WorkspaceFolderDraftPickerState {
    private(set) var ticket: UUID?
    private(set) var applied = false

    mutating func begin() -> UUID? {
        guard ticket == nil, !applied else { return nil }
        let value = UUID()
        ticket = value
        return value
    }

    mutating func invalidate() { ticket = nil }

    mutating func take(_ value: UUID) -> Bool {
        guard ticket == value else { return false }
        ticket = nil
        return true
    }

    mutating func markApplied() { applied = true }
}

struct WorkspaceFolderDraftCards: View {
    let message: ChatMessage
    let session: ChatSession
    let spaceScope: SpaceScope
    let model: ChatViewModel

    var body: some View {
        if let workspaceID = WorkspaceFolderDraftCardPolicy.workspaceID(for: session, in: model) {
            let receipts = WorkspaceFolderDraftCardPolicy.receipts(
                in: message, space: model.space, workspaceID: workspaceID, sessionID: session.id
            )
            ForEach(receipts) { receipt in
                WorkspaceFolderDraftCard(
                    receipt: receipt, sessionID: session.id, messageID: message.id,
                    answerVersion: message.activeVariationIndex, runID: message.taskRun?.id,
                    spaceScope: spaceScope, model: model
                )
            }
        }
    }
}

struct WorkspaceFolderDraftCard: View {
    let receipt: WorkspaceFolderDraftReceipt
    let sessionID: UUID
    let messageID: UUID
    let answerVersion: Int
    let runID: UUID?
    let spaceScope: SpaceScope
    let model: ChatViewModel
    var chooseFolder: @MainActor (NSOpenPanel) async -> URL? = { panel in
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        return response == .OK ? panel.url : nil
    }

    @State private var picker = WorkspaceFolderDraftPickerState()
    @State private var activePanel: NSOpenPanel?
    @State private var feedbackKey: String?

    private var registeredWorkspace: ChatWorkspace? {
        model.workspaces.first { $0.id == receipt.workspaceID && $0.space == receipt.space }
    }

    private var isUnavailable: Bool {
        guard let registeredWorkspace else { return true }
        return model.isWorkspaceBroken(registeredWorkspace)
    }

    private var isBlocked: Bool {
        registeredWorkspace.map { model.hasBlockingWork(in: $0) } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L.string("workspace.folderDraft.title"), systemImage: "folder.badge.plus")
                .font(.headline)
            if let registeredWorkspace {
                Text(L.format(
                    "workspace.folderDraft.target",
                    L.string(receipt.space.nameKey), model.workspaceName(registeredWorkspace)
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Text(L.string("workspace.folderDraft.scope"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(L.string("workspace.folderDraft.reason"))
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(receipt.reason)
                .font(.caption)
                .lineLimit(3)
                .textSelection(.enabled)
            if isBlocked {
                Text(L.string("workspace.folderDraft.busy"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if isUnavailable {
                Text(L.string("workspace.folderDraft.unavailable"))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let feedbackKey {
                Text(L.string(feedbackKey))
                    .font(.caption)
                    .foregroundColor(picker.applied ? Color.secondary : Color.orange)
            }
            Button(L.string("workspace.folderDraft.choose")) { beginSelection() }
                .buttonStyle(.bordered)
                .disabled(picker.applied || picker.ticket != nil || isBlocked || isUnavailable)
                .accessibilityHint(L.string("workspace.folderDraft.scope"))
                .accessibilityIdentifier("workspace.folderDraft.choose")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .onChange(of: model.folderDraftSessionGeneration) { _, _ in invalidatePicker() }
        .onChange(of: spaceScope.selectedSpace) { _, space in
            if space != receipt.space { invalidatePicker() }
        }
        .onChange(of: answerVersion) { _, _ in invalidatePicker() }
        .onChange(of: runID) { _, _ in invalidatePicker() }
        .onDisappear { invalidatePicker() }
    }

    private func beginSelection() {
        let check = WorkspaceFolderDraftCardPolicy.currentOrigin(
            receiptID: receipt.id, sessionID: sessionID, messageID: messageID,
            space: receipt.space, spaceScope: spaceScope, model: model
        )
        guard case .valid(let origin) = check else {
            if case .denied(let denial) = check { show(denial) }
            return
        }
        guard let ticket = picker.begin() else { return }
        feedbackKey = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = L.string("workspace.folderDraft.choose")
        panel.message = L.string("workspace.folderDraft.panelMessage")
        activePanel = panel
        Task { @MainActor in
            let selectedURL = await chooseFolder(panel)
            completeSelection(ticket: ticket, origin: origin, selectedURL: selectedURL)
        }
    }

    private func completeSelection(
        ticket: UUID,
        origin: WorkspaceFolderDraftCardPolicy.Origin,
        selectedURL: URL?
    ) {
        guard picker.take(ticket) else { return }
        activePanel = nil
        guard let selectedURL else { return } // User cancellation has no effect.
        let check = WorkspaceFolderDraftCardPolicy.currentOrigin(
            receiptID: origin.receiptID, sessionID: origin.sessionID,
            messageID: origin.messageID, space: origin.space, spaceScope: spaceScope, model: model
        )
        if let denial = WorkspaceFolderDraftCardPolicy.completionDenial(origin, current: check) {
            show(denial)
            return
        }
        do {
            try model.addReferencedFolders([selectedURL], to: origin.workspaceID)
            picker.markApplied()
            feedbackKey = "workspace.folderDraft.added"
        } catch {
            HubLogger.shared.warning("Workspace folder reference failed: \(HubLogger.safeErrorSummary(error))")
            feedbackKey = "workspace.folderDraft.failed"
        }
    }

    private func show(_ denial: WorkspaceFolderDraftCardPolicy.Denial) {
        switch denial {
        case .leftContext: break // Old card must not show an error in another context.
        case .blocked: feedbackKey = "workspace.folderDraft.busy"
        case .unavailable: feedbackKey = "workspace.folderDraft.unavailable"
        case .changed: feedbackKey = "workspace.folderDraft.changed"
        }
    }

    private func invalidatePicker() {
        picker.invalidate()
        activePanel?.cancel(nil)
        activePanel = nil
    }
}
