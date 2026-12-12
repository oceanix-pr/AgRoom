import Foundation

public enum GlobalHotkeyPreferences {
    public static let didChange = Notification.Name("agroom.hotkeys.changed")
    public static let toggleKey = "agroom.hotkey.toggle.key"
    public static let toggleModifiers = "agroom.hotkey.toggle.modifiers"
    public static let captureKey = "agroom.hotkey.capture.key"
    public static let captureModifiers = "agroom.hotkey.capture.modifiers"
    public static let statusKey = "agroom.hotkey.registrationStatus"
    // Carbon modifier bit masks; Core does not import platform UI.
    public static let commandOption = 2304
    public static let commandControlOption = 6400
    public static let commandShift = 768
    public static let commandControl = 4352
    public static func key(_ name: String, fallback: Int) -> Int { UserDefaults.standard.object(forKey: name) as? Int ?? fallback }

    public static func formattedToggleShortcut() -> String {
        let keyCode = key(toggleKey, fallback: 49)
        let mods = key(toggleModifiers, fallback: commandOption)
        return formattedShortcut(keyCode: keyCode, modifiers: mods)
    }

    public static func formattedShortcut(keyCode: Int, modifiers: Int) -> String {
        let modString: String
        switch modifiers {
        case commandControlOption: modString = "⌃⌥⌘"
        case commandShift: modString = "⇧⌘"
        case commandControl: modString = "⌃⌘"
        default: modString = "⌥⌘"
        }
        let keyNames: [Int: String] = [
            49: "Space", 0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G",
            4: "H", 34: "I", 38: "J", 40: "K", 37: "L", 46: "M", 45: "N", 31: "O",
            35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W",
            7: "X", 16: "Y", 6: "Z"
        ]
        return modString + (keyNames[keyCode] ?? "Space")
    }
}
