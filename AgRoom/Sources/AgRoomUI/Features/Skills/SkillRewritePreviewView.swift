import AgRoomCore
import SwiftUI

struct SkillRewritePreviewView: View {
    let draft: SkillRewriteDraft
    let onApply: () throws -> Void
    let onCancel: () -> Void
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L.string("skills.rewrite.preview.title")).font(.title2).fontWeight(.semibold)
            Text(L.string("skills.rewrite.preview.hint")).font(.callout).foregroundStyle(.secondary)
            if draft.willDisable {
                Label(L.string("skills.rewrite.preview.disabled"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if draft.changes.isEmpty { Text(L.string("skills.rewrite.preview.empty")) }
                    ForEach(draft.changes) { change in
                        DisclosureGroup {
                            HStack(alignment: .top, spacing: 12) {
                                sourceColumn(title: "skills.rewrite.preview.before",
                                    text: change.before ?? L.string(change.existed ? "skills.editor.binary" : "skills.rewrite.preview.new"))
                                sourceColumn(title: "skills.rewrite.preview.after", text: change.after)
                            }.padding(.top, 8)
                        } label: {
                            Label(change.path, systemImage: change.existed ? "pencil" : "doc.badge.plus")
                                .font(.callout.monospaced())
                        }
                    }
                }.padding(4)
            }
            Divider()
            HStack {
                Spacer()
                Button(L.string("common.cancel"), action: onCancel).keyboardShortcut(.cancelAction)
                Button(L.string("skills.rewrite.preview.apply")) {
                    do { try onApply() } catch { errorMessage = L.errorDescription(error) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(draft.changes.isEmpty && !draft.willDisable)
            }
        }
        .padding(20).resizableSheet(minWidth: 680, idealWidth: 860, minHeight: 500, idealHeight: 660)
        .alert(L.string("common.error"), isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button(L.string("common.ok"), role: .cancel) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func sourceColumn(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L.string(title)).font(.caption).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Text(text).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(height: 260)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
