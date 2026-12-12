import AgRoomCore
import Foundation

@MainActor
enum BrowserLegacyModeStore {
    private static func key(_ space: AppSpace) -> String { "agroom.browser.legacyHosts.\(space.rawValue)" }

    static func hosts(for space: AppSpace) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key(space)) ?? [])
    }

    static func setHosts(_ hosts: Set<String>, for space: AppSpace) {
        UserDefaults.standard.set(hosts.sorted(), forKey: key(space))
    }

    static func set(_ enabled: Bool, host: String, space: AppSpace) {
        var saved = hosts(for: space)
        if enabled { saved.insert(host) } else { saved.remove(host) }
        setHosts(saved, for: space)
    }
}
