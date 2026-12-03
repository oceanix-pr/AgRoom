import SwiftUI
import AgRoomCore

struct NoteEntryLanguagePicker: View {
    @Binding var languages: NoteEntryLanguages
    let systemSpeech: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L.string("notes.language"), selection: Binding(
                get: { systemSpeech && languages.spoken == "" ? nil : languages.spoken },
                set: { languages.spoken = $0 }
            )) {
                Text(L.string("notes.entry.inherit")).tag(nil as String?)
                if !systemSpeech {
                    Text(L.string("notes.language.auto")).tag(Optional(""))
                }
                languageOptions(NoteEntryLanguages.spokenCodes)
            }
            Picker(L.string("notes.normalize"), selection: $languages.script) {
                Text(L.string("notes.entry.inherit")).tag(nil as String?)
                Text(L.string("notes.normalize.none")).tag(Optional("original"))
                ForEach(["simplified", "traditional"], id: \.self) { code in
                    Text(L.string("notes.normalize." + code)).tag(Optional(code))
                }
            }
            Picker(L.string("notes.entry.output"), selection: $languages.output) {
                Text(L.string("notes.entry.output.default")).tag(nil as String?)
                Text(L.string("notes.entry.output.source")).tag(Optional(""))
                languageOptions(NoteEntryLanguages.outputCodes)
            }
        }
    }

    private func languageOptions(_ codes: [String]) -> some View {
        ForEach(codes, id: \.self) { code in Text(name(code)).tag(Optional(code)) }
    }

    private func name(_ code: String) -> String {
        let locale = Locale(identifier: LanguageManager.shared.activeLanguageCode)
        return locale.localizedString(forIdentifier: code == "zh-Yue" ? "yue" : code) ?? code
    }
}
