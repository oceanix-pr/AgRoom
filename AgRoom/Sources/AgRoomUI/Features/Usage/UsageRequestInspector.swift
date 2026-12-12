import SwiftUI
import AppKit
import AgRoomCore

/// The scope is fixed when opened; asynchronous reads and explicit exports recheck it.
struct UsageRequestInspector: View {
    let record: ProviderUsageRecord
    let scope: SpaceScope
    var pasteboard: NSPasteboard = .general
    @Environment(\.dismiss) private var dismiss
    @State private var revision = UUID()
    @State private var generation = UUID()
    @State private var text: String?
    @State private var loading = true
    @State private var acting = false
    @State private var error: String?
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MeetSpacing.md) {
            HStack {
                Text(L.string("usage.request.inspect")).font(MeetTypography.pageTitle)
                SpaceIdentityTag(space: scope.space, compact: true)
                Spacer()
                Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(record.requestedModel).font(MeetTypography.listTitle).textSelection(.enabled)
            Text(L.string("usage.request.retention_help"))
                .font(MeetTypography.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if loading {
                ProgressView(L.string("usage.loading")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text {
                RequestJSONTextView(text: text)
                    .accessibilityIdentifier("usage.request.content")
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.25)))
            } else {
                ContentUnavailableView(L.string("usage.request.unavailable"), systemImage: "doc.questionmark",
                    description: Text(L.string("usage.request.unavailable_help")))
            }
            if let error {
                HStack {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button(L.string("common.retry")) { revision = UUID() }
                }
            }
            HStack {
                if let feedback { Text(feedback).font(MeetTypography.secondary).foregroundStyle(.secondary) }
                Spacer()
                Button { Task { await copy() } } label: {
                    Label(L.string("usage.request.copy"), systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("usage.request.copy")
                .accessibilityLabel(L.string("usage.request.copy"))
                Button { Task { await export() } } label: {
                    Label(L.string("usage.request.export"), systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("usage.request.export")
                .accessibilityLabel(L.string("usage.request.export"))
            }
            .buttonStyle(.bordered)
            .disabled(text == nil || loading || acting || !scope.isCurrent)
        }
        .padding(MeetSpacing.xl)
        .frame(minWidth: 640, idealWidth: 900, minHeight: 480, idealHeight: 680)
        .task(id: revision) { await load() }
        .onReceive(NotificationCenter.default.publisher(for: UsageService.requestBodiesRemoved)) { _ in revision = UUID() }
        .onChange(of: scope.isCurrent) { _, current in if !current { text = nil; dismiss() } }
        .onDisappear { generation = UUID(); text = nil }
    }

    private func readExport() async throws -> Data? {
        guard scope.isCurrent, let service = scope.makeUsageService() else { throw LLMError.requestRecordingFailed }
        let selection = scope.selectionGeneration, ticket = generation
        guard let snapshot = try await service.requestSnapshot(id: record.id) else { return nil }
        let data = try await Task.detached { try snapshot.exportJSON() }.value
        try Task.checkCancellation()
        guard scope.isCurrent, selection == scope.selectionGeneration, ticket == generation else { throw CancellationError() }
        return data
    }

    private func load() async {
        let ticket = UUID(); generation = ticket
        loading = true; text = nil; error = nil; feedback = nil
        do {
            let data = try await readExport()
            guard !Task.isCancelled, generation == ticket, scope.isCurrent else { return }
            text = data.map { String(decoding: $0, as: UTF8.self) }
            loading = false
        } catch {
            guard !Task.isCancelled, generation == ticket, scope.isCurrent else { return }
            self.error = L.string("usage.request.read_failed"); loading = false
        }
    }

    private func copy() async {
        guard !acting, scope.isCurrent else { return }
        acting = true; error = nil; feedback = nil
        defer { acting = false }
        do {
            // Read again so deletion cannot leave a previously loaded body available to copy.
            guard let data = try await readExport() else { text = nil; return }
            guard scope.isCurrent else { return }
            pasteboard.clearContents()
            guard pasteboard.setString(String(decoding: data, as: UTF8.self), forType: .string) else {
                self.error = L.string("usage.request.copy_failed"); return
            }
            feedback = L.string("usage.request.copied")
        } catch {
            guard scope.isCurrent else { return }
            self.error = L.string("usage.request.copy_failed")
        }
    }

    private func export() async {
        guard !acting, scope.isCurrent else { return }
        acting = true; error = nil; feedback = nil
        defer { acting = false }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "agroom-request-\(record.id).json"
        guard panel.runModal() == .OK, let url = panel.url, scope.isCurrent else { return }
        do {
            guard let data = try await readExport() else { text = nil; return }
            try await Task.detached { try data.write(to: url, options: [.atomic]) }.value
            guard scope.isCurrent else { return }
            feedback = L.string("usage.request.exported")
        } catch {
            guard scope.isCurrent else { return }
            self.error = L.string("usage.request.export_failed")
        }
    }
}

/// A selectable, read-only native text view handles large inputs without SwiftUI text layout.
private struct RequestJSONTextView: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let view = NSTextView()
        view.isEditable = false; view.isSelectable = true; view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}
