import AgRoomCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum NativeAppImageError: Error {
    case unreadable, previewCapacity

    var localizationKey: String {
        switch self {
        case .unreadable: "apps.image.unreadable"
        case .previewCapacity: "apps.image.previewCapacity"
        }
    }
}

/// Decode one bounded, orientation-correct display image at a time. The original bytes go to the import command.
actor NativeAppImageDecoder {
    static let shared = NativeAppImageDecoder()

    func readSelection(_ url: URL, space: AppSpace? = nil) async throws -> (Data, CGImage) {
        let data: Data
        do { data = try await NativeAppWorkspace.readSelectedFile(url, space: space) }
        catch { throw NativeAppImageError.unreadable }
        return (data, try thumbnail(data))
    }

    func thumbnail(_ data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard data.count <= NativeAppWorkspace.maximumFileBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), UTType(type as String)?.conforms(to: .image) == true,
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw NativeAppImageError.unreadable }
        try Task.checkCancellation()
        return image
    }
}

@MainActor
struct NativeAppInputImage {
    let name: String
    let image: NSImage
    let byteCount: Int

    init(name: String, thumbnail: CGImage) {
        self.name = name
        image = NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
        byteCount = thumbnail.bytesPerRow * thumbnail.height
    }
}

struct NativeAppImagePicker: View {
    let label: String
    let stateKey: String
    let model: NativeAppRuntime
    var node: NativeAppDefinition.Node?
    @State private var choosing = false

    var body: some View {
        let selection = node.flatMap { model.inputValue($0)?.string } ?? model.values[stateKey]?.string ?? ""
        let fileID = UUID(uuidString: selection)
        let sample = fileID.flatMap { model.previewImages[$0] }
        let file = model.availableFiles.first { $0.id == fileID }
        VStack(alignment: .leading, spacing: 8) {
            Text(label).font(.headline)
            if selection.isEmpty {
                Button { choosing = true } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.plus").font(.largeTitle)
                        Text(L.string("apps.image.choose"))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 132)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.5),
                        style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label + ", " + L.string("apps.image.choose"))
            } else {
                Group {
                    if let sample {
                        ZoomableImagePreview(image: sample.image)
                    } else if let file, let workspace = model.workspace, model.isActive {
                        NativeAppFileImage(file: file, workspace: workspace)
                    } else {
                        Label(L.string("apps.image.unavailable"), systemImage: "photo.badge.exclamationmark")
                            .foregroundStyle(.secondary)
                    }
                }
                .id(selection)
                .padding(8)
                .frame(maxWidth: .infinity, minHeight: 240, maxHeight: 240)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))

                HStack {
                    if let name = sample?.name ?? file?.name {
                        Text(name).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(name)
                    }
                    Spacer(minLength: 0)
                    Button(L.string("apps.image.replace")) { choosing = true }
                    Button(L.string("apps.image.clear")) {
                        model.error = nil
                        if let node { model.userSetValue(.string(""), node: node) }
                        else { model.setValue(.string(""), key: stateKey) }
                    }
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.image]) { [generation = model.generation] result in
            guard model.isActive, model.generation == generation else { return }
            switch result {
            case .success(let url): model.selectImage(from: url, stateKey: stateKey, node: node)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { model.error = L.string("apps.image.unreadable") }
            }
        }
    }
}

private struct NativeAppFileImage: View {
    let file: NativeAppFile
    let workspace: NativeAppWorkspace
    @State private var photo: NativeAppInputImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let photo {
                ZoomableImagePreview(image: photo.image)
            } else if failed {
                Label(L.string("apps.image.unavailable"), systemImage: "photo.badge.exclamationmark")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: file) {
            do {
                let data = try await workspace.fileData(id: file.id)
                let image = try await NativeAppImageDecoder.shared.thumbnail(data)
                try Task.checkCancellation()
                photo = NativeAppInputImage(name: file.name, thumbnail: image)
            } catch {
                if !Task.isCancelled { photo = nil; failed = true }
            }
        }
    }
}
