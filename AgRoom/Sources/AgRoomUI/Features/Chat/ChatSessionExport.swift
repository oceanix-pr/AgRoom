import SwiftUI
import AgRoomCore
import Combine
import UniformTypeIdentifiers
import WebKit
import AppKit

extension ChatView {

    // MARK: - Export Markdown

    /// 导出会话为 Markdown 文件：懒加载会话先补载完整消息，再经保存面板落盘
    func exportSession(_ session: ChatSession) {
        Task {
            var full = session
            // 懒加载摘要会话：导出前补载完整消息
            if !session.isMessagesLoaded {
                full = await viewModel.loadFullSession(id: session.id) ?? session
            }
            let markdown = Self.buildMarkdown(session: full)
            await MainActor.run {
                Self.presentSavePanel(sessionTitle: full.displayTitle, markdown: markdown)
            }
        }
    }

    /// 组装会话的 Markdown 文本：标题 + 导出信息 + 逐消息（角色/时间/正文/附件）
    private static func buildMarkdown(session: ChatSession) -> String {
        var lines: [String] = []
        let title = session.displayTitle.isEmpty ? L.string("chat.new") : session.displayTitle
        lines.append("# \(title)")
        lines.append("")
        lines.append("> \(L.string("chat.export.meta")) · \(AppDate.string(from: Date())) · \(session.messages.count) \(L.string("chat.export.message_count"))")
        lines.append("")

        for message in session.messages {
            let time = AppDate.string(from: message.timestamp)
            switch message.role {
            case .user:
                lines.append("## 🧑 \(L.string("chat.export.role.user")) · \(time)")
            case .assistant:
                lines.append("## 🤖 \(L.string("chat.export.role.assistant")) · \(time)")
            case .error:
                lines.append("## ⚠️ \(L.string("chat.export.role.error")) · \(time)")
            }
            lines.append("")
            if !message.content.isEmpty {
                lines.append(message.content)
            }
            // 思维链：折叠引用块保留（导出完整上下文）
            if let thoughts = message.thoughts, !thoughts.isEmpty {
                lines.append("")
                lines.append("<details><summary>\(L.string("chat.export.thoughts"))</summary>")
                lines.append("")
                lines.append(thoughts)
                lines.append("")
                lines.append("</details>")
            }
            // 附件：列出文件名（不嵌路径）
            if let attachments = message.attachments, !attachments.isEmpty {
                lines.append("")
                lines.append("**\(L.string("chat.export.attachments"))**: " + attachments.map { "`\($0.name)`" }.joined(separator: "、"))
            }
            lines.append("")
            lines.append("---")
            lines.append("")
        }
        // 去掉末尾多余的分隔线
        while let last = lines.last, (last.isEmpty || last == "---") {
            lines.removeLast()
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 保存面板：默认文件名 = 会话标题（清洗非法字符）+ .md
    @MainActor
    private static func presentSavePanel(sessionTitle: String, markdown: String) {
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
                try markdown.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }
}
