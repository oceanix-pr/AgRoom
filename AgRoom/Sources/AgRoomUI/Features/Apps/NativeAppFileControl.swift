import SwiftUI
import UniformTypeIdentifiers
import AgRoomCore

struct NativeAppFileControl: View {
    let node: NativeAppDefinition.Node
    @Bindable var model: NativeAppRuntime
    private var multiple: Bool { node.type == .filesPicker }
    private var selection: [String] {
        let value = model.inputValue(node) ?? .string("")
        return multiple ? (value.array ?? []).map(\.string) : [value.string].filter { !$0.isEmpty }
    }
    private var files: [(id: String, name: String)] {
        (model.availableFiles.map { ($0.id.uuidString, $0.name) } + model.previewFiles.map { ($0.id.uuidString, $0.name) })
            .filter { accepts($0.1) }
    }
    private func accepts(_ name: String) -> Bool {
        guard let allowed = node.configuration?.contentTypes else { return true }
        guard let type = UTType(filenameExtension: (name as NSString).pathExtension) else { return false }
        return allowed.compactMap(UTType.init).contains { type.conforms(to: $0) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(node.textKey.map(model.text) ?? "").font(.headline)
                Spacer()
                Button(L.string("apps.files.import")) { model.chooseFiles(node) }
                    .disabled(node.configuration?.allowsImport == false)
                Button(L.string("apps.image.clear")) {
                    model.userSetValue(multiple ? .array([]) : .string(""), node: node)
                }.disabled(selection.isEmpty)
            }
            if multiple {
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(files, id: \.id) { file in
                            Toggle(file.name, isOn: Binding(get: { selection.contains(file.id) }, set: { selected in
                                var ids = selection.filter { $0 != file.id }
                                if selected { ids.append(file.id) }
                                model.userSetValue(.array(ids.map(NativeAppValue.string)), node: node)
                            }))
                        }
                    }
                }.frame(maxHeight: 180)
            } else {
                Picker("", selection: Binding(get: { selection.first ?? "" }, set: { model.userSetValue(.string($0), node: node) })) {
                    Text(L.string("apps.control.choose")).tag("")
                    if let current = selection.first, !files.contains(where: { $0.id == current }) {
                        Text(L.string("apps.script.fileUnavailable")).tag(current)
                    }
                    ForEach(files, id: \.id) { file in Text(file.name).tag(file.id) }
                }.labelsHidden()
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .dropDestination(for: URL.self) { urls, _ in
            guard node.configuration?.allowsImport != false, multiple || urls.count == 1, urls.allSatisfy({ $0.isFileURL && accepts($0.lastPathComponent) }) else { return false }
            model.importURLs(urls, stateKey: node.stateKey ?? "", multiple: multiple, node: node)
            return true
        }
    }
}
