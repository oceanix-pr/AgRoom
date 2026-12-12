import Observation
import SwiftUI
import AgRoomCore

@MainActor @Observable
final class KnowledgeHistoryModel {
    let service: KnowledgeHistoryService
    let itemID: UUID
    private let isCurrent: @MainActor () -> Bool
    private var visible = true
    private var generation = UUID()
    private(set) var items: [KnowledgeRevisionSummary] = []
    private(set) var next: KnowledgeRevisionCursor?
    private(set) var loading = false
    private(set) var restoring = false
    private(set) var comparison: KnowledgeRevisionComparison?
    var errorText: String?
    init(service: KnowledgeHistoryService, itemID: UUID, isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.service = service; self.itemID = itemID; self.isCurrent = isCurrent
    }
    func activate() { visible = true }
    private func accepts(_ ticket: UUID) -> Bool { visible && isCurrent() && generation == ticket && !Task.isCancelled }
    func load(reset: Bool) async {
        guard visible, isCurrent(), !loading else { return }
        let ticket = generation
        loading = true; errorText = nil
        defer { if generation == ticket { loading = false } }
        do {
            let page = try await service.page(itemID: itemID, after: reset ? nil : next)
            guard accepts(ticket) else { return }
            if reset { items = page.items }
            else { for row in page.items where !items.contains(where: { $0.id == row.id }) { items.append(row) } }
            next = page.next
        } catch is CancellationError { }
        catch { if accepts(ticket) { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
    }
    func select(_ id: UUID) async {
        guard visible, isCurrent(), !restoring else { return }
        generation = UUID(); let ticket = generation
        loading = true; comparison = nil; errorText = nil
        defer { if generation == ticket { loading = false } }
        do {
            let result = try await service.comparison(itemID: itemID, revisionID: id)
            if accepts(ticket) { comparison = result }
        } catch is CancellationError { }
        catch { if accepts(ticket) { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
    }
    func restore(_ frozen: KnowledgeRevisionComparison) async -> Bool {
        guard visible, isCurrent(), !restoring, comparison?.id == frozen.id else { return false }
        let ticket = generation; restoring = true; errorText = nil
        defer { restoring = false }
        do {
            try await service.restore(frozen)
            return accepts(ticket)
        } catch is CancellationError { return false }
        catch {
            if accepts(ticket) {
                errorText = error as? KnowledgeImportError == .conflict ? L.string("knowledge.history.changed")
                    : L.actionableError(error, fallbackKey: "knowledge.error.operation")
            }
            return false
        }
    }
    func close() { visible = false; generation = UUID(); loading = false }
}

enum KnowledgeHistoryLabels {
    @MainActor static func origin(_ origin: String) -> String {
        L.string("knowledge.source.origin." + (["manual", "import", "restore"].contains(origin) ? origin : "unknown"))
    }
}

struct KnowledgeRevisionSheet: View {
    @State var model: KnowledgeHistoryModel
    let summary: KnowledgeRevisionSummary
    var onRestored: @MainActor () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode = "diff"
    @State private var confirmation: KnowledgeRevisionComparison?
    @State private var restoreTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L.string("knowledge.history.title")).font(.title2)
                Spacer()
                Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.restoring)
            }
            Text(summary.createdAt, format: .dateTime.year().month().day().hour().minute().second()).font(.caption)
            Text(L.string("knowledge.history.restore.help")).font(.callout).foregroundStyle(.secondary)
            if let comparison = model.comparison {
                Picker(L.string("knowledge.history.title"), selection: $mode) {
                    Text(L.string("knowledge.history.diff")).tag("diff")
                    Text(L.string("knowledge.history.version")).tag("version")
                    Text(L.string("product.knowledge.current")).tag("current")
                }.pickerStyle(.segmented).labelsHidden()
                if mode == "diff" {
                    ArtifactDiffView(comparison: comparison.difference, height: nil, heading: L.string("knowledge.history.diff"))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L.string("knowledge.history.media.help")).font(.caption).foregroundStyle(.secondary)
                        ScrollView {
                            MarkdownView(text: mode == "version" ? comparison.revision.item.content : comparison.current.content,
                                documentID: comparison.id.uuidString + mode,
                                sourceContext: .knowledgeHistory(service: model.service, itemID: model.itemID))
                        }
                    }
                }
                HStack {
                    Button(L.string("knowledge.history.compareAgain")) { Task { await model.select(summary.id) } }.disabled(model.restoring)
                    Spacer()
                    Button(L.string("knowledge.history.restore")) { confirmation = comparison }
                        .buttonStyle(.borderedProminent).disabled(model.restoring || comparison.current.content == comparison.revision.item.content)
                }
            } else if model.loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            if let error = model.errorText { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(20).resizableSheet(minWidth: 640, idealWidth: 840, minHeight: 480, idealHeight: 660)
        .task { model.activate(); await model.select(summary.id) }
        .interactiveDismissDisabled(model.restoring)
        .confirmationDialog(L.string("knowledge.history.restore"), isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), titleVisibility: .visible) {
            if let frozen = confirmation {
                Button(L.string("knowledge.history.restore.confirm")) {
                    confirmation = nil
                    restoreTask = Task {
                        if await model.restore(frozen) { onRestored(); dismiss() }
                        restoreTask = nil
                    }
                }
            }
            Button(L.string("common.cancel"), role: .cancel) { confirmation = nil }
        } message: { Text(L.string("knowledge.history.restore.help")) }
        .onDisappear { restoreTask?.cancel(); restoreTask = nil; model.close() }
    }
}
