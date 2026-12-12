import SwiftUI

// MARK: - Markdown Preview

/// 复用聊天、技能与知识预览的同一渲染链路（供小应用预览调用）。
struct MarkdownPreview: View {
    let content: String
    var documentID = ""
    var sourceContext = MarkdownSourceContext()

    var body: some View {
        MarkdownView(text: content, documentID: documentID, sourceContext: sourceContext)
    }
}
