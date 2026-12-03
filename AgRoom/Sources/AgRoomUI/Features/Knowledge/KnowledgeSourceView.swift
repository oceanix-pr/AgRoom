import SwiftUI
import AgRoomCore

struct KnowledgeImportContext: Identifiable {
    let id = UUID()
    let baseID: UUID?
    let folderID: UUID?
    var sourceID: UUID? = nil
}

struct KnowledgeSourceMaintenanceView: View {
    let item: KnowledgeItem
    let service: KnowledgeImportService
    var isCurrentSpace: @MainActor () -> Bool = { true }
    var onChanged: @MainActor () -> Void = {}
    let onUpdate: (UUID) -> Void
    @State private var sources: [KnowledgeSource] = []
    @State private var history: KnowledgeHistoryModel?
    @State private var hasRevisions = false
    @State private var statuses: [UUID: KnowledgeSourceStatus] = [:]
    @State private var selected: KnowledgeRevisionSummary?
    @State private var busy = false
    @State private var errorText: String?
    @State private var visible = false
    @State private var generation = UUID()
    @State private var expanded = false
    @State private var checkTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !sources.isEmpty || hasRevisions {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(sources) { source in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(URL(fileURLWithPath: source.path).lastPathComponent).font(.subheadline.bold()).help(source.path)
                                if let status = statuses[source.id] {
                                    Text(L.string("knowledge.source.state.\(status.state.rawValue)"))
                                        .font(.callout).foregroundStyle(status.state == .current ? Color.secondary : .orange)
                                        .textSelection(.enabled)
                                    if status.edited { Text(L.string("knowledge.source.edited")).font(.caption).foregroundStyle(.orange) }
                                } else if source.missing {
                                    Text(L.string("knowledge.source.state.missing"))
                                        .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                                }
                                HStack {
                                    Button(L.string("knowledge.source.check")) { check(source.id) }.disabled(busy)
                                    Button(L.string("knowledge.source.update")) { onUpdate(source.id) }.disabled(busy)
                                    Text(source.updatedAt, format: .dateTime.year().month().day().hour().minute()).foregroundStyle(.secondary)
                                }.font(.caption).controlSize(.small)
                            }
                        }
                        Text(L.string("knowledge.import.retention")).font(.caption).foregroundStyle(.secondary)
                        if let history, !history.items.isEmpty {
                            Text(L.string("knowledge.source.versions")).font(.caption.bold())
                            ForEach(history.items) { revision in
                                Button {
                                    selected = revision
                                } label: {
                                    HStack {
                                        Text(revision.createdAt, format: .dateTime.year().month().day().hour().minute().second())
                                        Text(KnowledgeHistoryLabels.origin(revision.origin))
                                    }
                                }.buttonStyle(.link).font(.caption)
                            }
                            if history.next != nil {
                                Button(L.string("knowledge.history.more")) { Task { await history.load(reset: false) } }.disabled(history.loading)
                            }
                            if let error = history.errorText { Text(error).font(.caption).foregroundStyle(.red) }
                        }
                        if busy { ProgressView().controlSize(.small) }
                        if let errorText { Text(errorText).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                } label: {
                    Button { expanded.toggle() } label: {
                        Text(L.string("knowledge.source.title")).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.padding(10).background(Color.accentColor.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            } else if let errorText { Text(errorText).font(.caption).foregroundStyle(.red) }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; generation = UUID(); checkTask?.cancel(); checkTask = nil; history?.close() }
        .task(id: "\(item.updatedAt.timeIntervalSinceReferenceDate):\(expanded)") { await load() }
        .sheet(item: $selected) { revision in
            KnowledgeRevisionSheet(model: KnowledgeHistoryModel(service: service.historyService(), itemID: item.id, isCurrent: isCurrentSpace), summary: revision, onRestored: onChanged)
        }
    }

    private func load() async {
        let ticket = UUID(); generation = ticket
        checkTask?.cancel(); checkTask = nil
        busy = false
        do {
            let values = try await service.sources(itemID: item.id)
            let hasHistory = try await service.hasRevisions(itemID: item.id)
            guard visible, isCurrentSpace(), generation == ticket, !Task.isCancelled else { return }
            sources = values; hasRevisions = hasHistory; statuses = [:]
            if history == nil { history = KnowledgeHistoryModel(service: service.historyService(), itemID: item.id, isCurrent: isCurrentSpace) }
            if expanded { history?.activate(); await history?.load(reset: true) }
        } catch { if visible, isCurrentSpace(), generation == ticket { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
    }
    private func check(_ sourceID: UUID) {
        guard !busy else { return }
        busy = true; errorText = nil
        let ticket = generation
        checkTask = Task {
            defer { if generation == ticket { busy = false; checkTask = nil } }
            do {
                let status = try await service.checkSource(sourceID)
                guard visible, isCurrentSpace(), generation == ticket, !Task.isCancelled else { return }
                statuses[sourceID] = status
            } catch { if visible, isCurrentSpace(), generation == ticket { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
        }
    }
}
