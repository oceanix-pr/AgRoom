import SwiftUI
import AgRoomCore
import UniformTypeIdentifiers
import AppKit

extension ChatView {
    func exportSession(_ session: ChatSession) {
        Task {
            guard let document = await viewModel.markdownExport(for: session) else { return }
            await Self.presentSavePanel(sessionTitle: document.title, markdown: document.markdown)
        }
    }

    /// 将整段会话一键沉淀为当前空间笔记（保留在对话页并以轻提示条提供打开入口）。
    func saveSessionToNote(_ session: ChatSession) {
        let space = viewModel.space
        let generation = spaceScope.selectionGeneration
        Task {
            guard let document = await viewModel.markdownExport(for: session),
                  spaceScope.selectedSpace == space, spaceScope.selectionGeneration == generation,
                  let store = spaceScope.makeNoteStore() else { return }
            do {
                _ = try await store.createQuickNote(text: document.markdown, image: nil, imageName: "", imageTitle: "")
                guard !Task.isCancelled, spaceScope.selectedSpace == space,
                      spaceScope.selectionGeneration == generation else { return }
                noteSavedToastVisible = true
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    if noteSavedToastVisible { noteSavedToastVisible = false }
                }
            } catch {
                if spaceScope.selectedSpace == space, spaceScope.selectionGeneration == generation {
                    viewModel.errorMessage = L.actionableError(error, fallbackKey: "error.database")
                }
            }
        }
    }

    /// 仅预填知识草稿，仍由用户预览确认后写入。
    func saveSessionToKnowledge(_ session: ChatSession) {
        Task {
            guard let document = await viewModel.markdownExport(for: session) else { return }
            knowledgeDraftToSave = KnowledgeItem(
                title: document.title.isEmpty ? L.string("chat.new") : document.title,
                content: document.markdown,
                kind: .document,
                tags: ["Chat"]
            )
        }
    }

    /// 保存面板：默认文件名 = 会话标题（清洗非法字符）+ .md
    @MainActor
    private static func presentSavePanel(sessionTitle: String, markdown: String) async {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let sanitized = sessionTitle
            .map { char in
                let invalid = "/\\:?%*|\"<>"
                return invalid.contains(char) ? "-" : char
            }
            .reduce(into: "") { $0.append($1) }
            .trimmingCharacters(in: .whitespaces)
        panel.nameFieldStringValue = (sanitized.isEmpty ? "chat-export" : sanitized) + ".md"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try await writeMarkdown(markdown, to: url)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L.string("chat.session.export")
                alert.informativeText = L.actionableError(error, fallbackKey: "error.actionable.files")
                alert.addButton(withTitle: L.string("common.ok"))
                if let hostWindow = NSApp.windows.first(where: { $0.identifier == AgRoomWindowIdentifier.main }) ?? NSApp.keyWindow {
                    alert.beginSheetModal(for: hostWindow, completionHandler: nil)
                } else {
                    alert.runModal()
                }
            }
        }
    }

    @concurrent
    private static func writeMarkdown(_ markdown: String, to url: URL) async throws {
        try markdown.write(to: url, atomically: true, encoding: .utf8)
    }
}

extension ChatViewModel {
    /// 读出完整历史供三个导出入口使用。只读快照不替换正在显示或写入的分页会话。
    func markdownExport(for source: ChatSession) async -> (title: String, markdown: String)? {
        let generation = spaceScope.selectionGeneration
        func isCurrent() -> Bool {
            guard !Task.isCancelled, spaceScope.isCurrent, spaceScope.selectionGeneration == generation,
                  let current = session(id: source.id) else { return false }
            return current.restorationToken == source.restorationToken
        }
        guard isCurrent() else { return nil }
        do {
            let document = try await ChatMarkdown().render(source, service: sessionService)
            return isCurrent() ? document : nil
        } catch {
            guard isCurrent() else { return nil }
            if case SessionServiceError.saveBlockedByCorruption = error {
                errorMessage = L.string("chat.corruption.detail")
            } else {
                errorMessage = L.actionableError(error, fallbackKey: "error.database")
            }
            return nil
        }
    }
}

/// 在主线程固定本次导出的语言，逐条日期格式化与正文拼接在后台执行。
struct ChatMarkdown: Sendable {
    private let newTitle, meta, count, user, assistant, error, thoughtsLabel, attachmentsLabel: String
    private let requestedModel, selectedModel, gatewayHelp: String

    @MainActor init() {
        newTitle = L.string("chat.new")
        meta = L.string("chat.export.meta")
        count = L.string("chat.export.message_count")
        user = L.string("chat.export.role.user")
        assistant = L.string("chat.export.role.assistant")
        error = L.string("chat.export.role.error")
        thoughtsLabel = L.string("chat.export.thoughts")
        attachmentsLabel = L.string("chat.export.attachments")
        requestedModel = L.string("chat.model.requested")
        selectedModel = L.string("chat.model.selected")
        gatewayHelp = L.string("chat.model.gateway_help")
    }

    private func completeSession(_ source: ChatSession, service: SessionService?) async throws -> ChatSession {
        guard source.messageLoadHealth == .healthy else {
            throw SessionServiceError.saveBlockedByCorruption(sessionId: source.id.uuidString)
        }
        if source.isMessagesLoaded && source.messageOffset == 0 { return source }
        guard var stored = try await service?.fetch(id: source.id) else {
            throw SessionServiceError.recordDecodingFailed
        }
        guard stored.restorationToken == source.restorationToken else { throw SessionServiceError.staleAfterRestore }
        guard stored.messageLoadHealth == .healthy else {
            throw SessionServiceError.saveBlockedByCorruption(sessionId: source.id.uuidString)
        }
        if source.isMessagesLoaded {
            // 保留点击时可见的尾页（包括尚未落盘的修改），不把不同历史的前后两段拼在一起。
            let start = source.messageOffset
            guard stored.messages.indices.contains(start), stored.messages[start].id == source.messages.first?.id else {
                throw SessionServiceError.recordDecodingFailed
            }
            stored.messages.replaceSubrange(start..., with: source.messages)
        }
        stored.title = source.title
        return stored
    }

    @concurrent
    func render(_ source: ChatSession, service: SessionService?) async throws -> (title: String, markdown: String) {
        try Task.checkCancellation()
        let session = try await completeSession(source, service: service)
        try Task.checkCancellation()
        var lines: [String] = []
        let displayTitle = session.displayTitle
        let title = displayTitle.isEmpty ? newTitle : displayTitle
        lines.append("# \(title)")
        lines.append("")
        lines.append("> \(meta) · \(AppDate.string(from: Date())) · \(session.messages.count) \(count)")
        lines.append("")

        for message in session.messages {
            try Task.checkCancellation()
            let time = AppDate.string(from: message.timestamp)
            switch message.role {
            case .user:
                lines.append("## 🧑 \(user) · \(time)")
            case .assistant:
                lines.append("## 🤖 \(assistant) · \(time)")
            case .error:
                lines.append("## ⚠️ \(error) · \(time)")
            }
            lines.append("")
            if message.role != .user, let model = message.modelSnapshot {
                // Portable display metadata only; never export endpoint URLs or credentials.
                let heading = String(format: model.isResolved ? requestedModel : selectedModel, model.modelID)
                let details = model.chatModelHelp(heading: heading, gatewayHelp: model.isResolved ? gatewayHelp : "")
                    .components(separatedBy: .newlines)
                lines.append(contentsOf: details.map { "> " + $0 })
                lines.append("")
            }
            if !message.content.isEmpty {
                lines.append(message.content)
            }
            // 思维链：折叠引用块保留（导出完整上下文）
            if let thoughts = message.thoughts, !thoughts.isEmpty {
                lines.append("")
                lines.append("<details><summary>\(thoughtsLabel)</summary>")
                lines.append("")
                lines.append(thoughts)
                lines.append("")
                lines.append("</details>")
            }
            // 附件：列出文件名（不嵌路径）
            if let attachments = message.attachments, !attachments.isEmpty {
                lines.append("")
                lines.append("**\(attachmentsLabel)**: " + attachments.map { "`\($0.name)`" }.joined(separator: "、"))
            }
            lines.append("")
            lines.append("---")
            lines.append("")
        }
        // 去掉末尾多余的分隔线
        while let last = lines.last, (last.isEmpty || last == "---") {
            lines.removeLast()
        }
        lines.append("")
        return (displayTitle, lines.joined(separator: "\n"))
    }
}
