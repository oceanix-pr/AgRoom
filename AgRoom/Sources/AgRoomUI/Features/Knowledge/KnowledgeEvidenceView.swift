import AppKit
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import AgRoomCore

enum KnowledgeLocationLabel {
    @MainActor static func text(_ location: KnowledgeLocation) -> String {
        var fields: [String] = []
        if let page = location.page { fields.append(L.format("knowledge.evidence.page", page)) }
        if let slide = location.slide { fields.append(L.format("knowledge.evidence.slide", slide)) }
        if let sheet = location.sheet { fields.append(sheet) }
        if let cells = location.cellRange { fields.append(cells) }
        if let chapter = location.chapter { fields.append(chapter) }
        if let seconds = location.startTime, seconds.isFinite, seconds >= 0 {
            fields.append(String(format: "%02d:%02d", Int(min(seconds, 359_999)) / 60, Int(min(seconds, 359_999)) % 60))
        }
        if location.rectangle != nil { fields.append(L.string("knowledge.evidence.region")) }
        return fields.isEmpty ? L.string("knowledge.evidence.position") : fields.joined(separator: " · ")
    }
}

struct KnowledgeEvidenceView: View {
    let citation: KnowledgeCitation
    let service: KnowledgeHistoryService
    let isCurrentSpace: @MainActor () -> Bool
    @State private var version: KnowledgeRevision?
    @State private var errorText: String?
    @State private var operation: Task<Void, Never>?
    @State private var visible = true
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let evidence = citation.evidence, evidence.isValid {
                let labels = evidence.anchors.reduce(into: [String]()) { result, anchor in
                    let label = KnowledgeLocationLabel.text(anchor.location)
                    if !result.contains(label) { result.append(label) }
                }
                Text(labels.joined(separator: " / ")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if evidence.truncated { Text(L.string("knowledge.evidence.morePositions")).font(.caption).foregroundStyle(.secondary) }
                Button(L.string("knowledge.evidence.open")) {
                    guard operation == nil, isCurrentSpace() else { return }
                    operation = Task {
                        defer { operation = nil }
                        do {
                            let value = try await service.evidenceRevision(for: citation)
                            if visible, isCurrentSpace(), !Task.isCancelled { version = value; errorText = nil }
                        } catch is CancellationError { }
                        catch { if visible, isCurrentSpace() { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
                    }
                }.buttonStyle(.link).disabled(operation != nil)
            }
            if let error = errorText { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .sheet(item: $version) { version in
            KnowledgeEvidenceSheet(citation: citation, version: version, service: service, isCurrentSpace: isCurrentSpace)
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; operation?.cancel(); operation = nil }
    }
}

struct KnowledgeEvidenceSheet: View {
    let citation: KnowledgeCitation
    let version: KnowledgeRevision
    let service: KnowledgeHistoryService
    let isCurrentSpace: @MainActor () -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var image: CGImage?
    @State private var pdf: KnowledgeOriginalPreview?
    @State private var errorText: String?
    @State private var panel: NSOpenPanel?
    @State private var operation: Task<Void, Never>?
    @State private var visible = true
    private var anchors: [KnowledgeEvidenceAnchor] { citation.evidence?.anchors ?? [] }
    private var preferredAnchor: KnowledgeEvidenceAnchor? { anchors.first { $0.location.rectangle != nil || $0.location.cellRange != nil } ?? anchors.first }
    private var anchor: KnowledgeEvidenceAnchor? { anchors.first { $0.blockID == selectedID } ?? preferredAnchor }
    private var block: KnowledgeBlock? { version.blocks.first { $0.id == anchor?.blockID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(version.item.title).font(.title2)
                Spacer()
                Button(L.string("common.close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(version.createdAt, format: .dateTime.year().month().day().hour().minute().second()).font(.caption).foregroundStyle(.secondary)
            Text(L.string("knowledge.history.media.help")).font(.caption).foregroundStyle(.secondary)
            if anchors.count > 1 {
                Picker(L.string("knowledge.evidence.position"), selection: $selectedID) {
                    ForEach(anchors) { anchor in Text(KnowledgeLocationLabel.text(anchor.location)).tag(Optional(anchor.blockID)) }
                }
            } else if let anchor { Text(KnowledgeLocationLabel.text(anchor.location)).font(.callout) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let image { KnowledgeEvidenceImage(image: image, rectangle: anchor?.location.rectangle).frame(height: 260) }
                    if version.parser.hasPrefix("pdf-"), version.assetHash != nil {
                        HStack {
                            Button(L.string("knowledge.evidence.choosePDF")) { choosePDF() }.disabled(panel != nil || operation != nil)
                            Text(L.string("knowledge.evidence.choosePDF.help")).font(.caption).foregroundStyle(.secondary)
                        }
                        if let pdf { KnowledgeEvidencePDF(preview: pdf, page: anchor?.location.page ?? 1).frame(height: 360) }
                    }
                    if let block, let cells = block.cells, !cells.isEmpty {
                        ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                            HStack(alignment: .top) {
                                Text(cell.reference).font(.system(.callout, design: .monospaced)).frame(width: 70, alignment: .leading)
                                Text(cell.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(6).background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
                        }
                    } else {
                        KnowledgeImportText(text: block?.kind == "image" ? (citation.excerpt ?? "") : (block?.text ?? citation.excerpt ?? ""),
                            identity: version.id.uuidString + (anchor?.blockID.uuidString ?? "")).frame(height: 170)
                    }
                    DisclosureGroup(L.string("knowledge.evidence.fullVersion")) {
                        MarkdownView(text: version.item.content, documentID: version.id.uuidString,
                            sourceContext: .knowledgeHistory(service: service, itemID: citation.itemID))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = errorText { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }.padding(20).resizableSheet(minWidth: 640, idealWidth: 840, minHeight: 480, idealHeight: 700)
        .onAppear { visible = true; selectedID = preferredAnchor?.blockID }
        .task(id: citation.evidence?.imageAssetID) { await loadImage() }
        .onDisappear { visible = false; operation?.cancel(); operation = nil; panel?.cancel(nil); panel = nil }
    }

    private func loadImage() async {
        guard let id = citation.evidence?.imageAssetID, isCurrentSpace() else { return }
        do {
            let data = try await service.assetReader(itemID: citation.itemID).read("knowledge-asset://" + id)
            let thumbnail = try await Task.detached {
                try Task.checkCancellation()
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2048,
                        kCGImageSourceCreateThumbnailWithTransform: true
                      ] as CFDictionary) else { throw KnowledgeImportError.corrupt }
                return image
            }.value
            if visible, isCurrentSpace(), !Task.isCancelled { image = thumbnail }
        } catch is CancellationError { }
        catch { if visible, isCurrentSpace() { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
    }
    private func choosePDF() {
        guard panel == nil, operation == nil, visible, isCurrentSpace() else { return }
        let picker = NSOpenPanel(); picker.allowedContentTypes = [.pdf]; picker.canChooseDirectories = false
        panel = picker
        picker.begin { response in
            guard panel === picker else { return }; panel = nil
            guard response == .OK, let url = picker.url, visible, isCurrentSpace() else { return }
            operation = Task {
                defer { operation = nil }
                do {
                    let value = try await service.original(itemID: citation.itemID, revisionID: version.id, selectedURL: url)
                    if visible, isCurrentSpace(), !Task.isCancelled { pdf = value; errorText = nil }
                } catch is CancellationError { }
                catch { if visible, isCurrentSpace() { errorText = L.actionableError(error, fallbackKey: "knowledge.error.operation") } }
            }
        }
    }
}

struct KnowledgeEvidenceImage: View {
    let image: CGImage
    let rectangle: [Double]?
    static func highlight(_ rectangle: [Double], in size: CGSize) -> CGRect? {
        guard KnowledgeLocation(rectangle: rectangle).isValid else { return nil }
        return CGRect(x: rectangle[0] * size.width, y: (1 - rectangle[1] - rectangle[3]) * size.height,
                      width: rectangle[2] * size.width, height: rectangle[3] * size.height)
    }
    var body: some View {
        GeometryReader { geometry in
            let scale = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1).resizable().frame(width: size.width, height: size.height)
                if let rectangle, let bounds = Self.highlight(rectangle, in: size) {
                    Rectangle().fill(Color.yellow.opacity(0.2)).overlay(Rectangle().stroke(Color.orange, lineWidth: 2))
                        .frame(width: bounds.width, height: bounds.height).offset(x: bounds.minX, y: bounds.minY)
                        .accessibilityLabel(L.string("knowledge.evidence.region"))
                }
            }.frame(width: size.width, height: size.height).position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }
}

private struct KnowledgeEvidencePDF: NSViewRepresentable {
    let preview: KnowledgeOriginalPreview
    let page: Int
    final class Coordinator { var hash: String?; var page: Int? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> PDFView { let view = PDFView(); view.autoScales = true; return view }
    func updateNSView(_ view: PDFView, context: Context) {
        if context.coordinator.hash != preview.hash {
            view.document = PDFDocument(data: preview.data); context.coordinator.hash = preview.hash; context.coordinator.page = nil
        }
        if context.coordinator.page != page, let target = view.document?.page(at: max(0, page - 1)) {
            view.go(to: target); context.coordinator.page = page
        }
    }
}
