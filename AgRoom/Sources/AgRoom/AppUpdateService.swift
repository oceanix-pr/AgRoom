import AgRoomCore
import AgRoomUI
import AppKit
import Observation
import Sparkle
import SwiftUI

/// Owned by the main application only. Sparkle owns scheduling and the user's preference.
@MainActor @Observable
final class AppUpdateService: NSObject, SPUUpdaterDelegate {
    private(set) var installationRequested = false
    private var controller: SPUStandardUpdaterController?
    private var canCheck = false
    private var automaticChecks = false
    @ObservationIgnored private var observation: NSKeyValueObservation?

    func start() {
        #if arch(arm64)
        guard controller == nil, Bundle.main.bundleIdentifier == "com.agroom.app",
              NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1",
              let info = Bundle.main.infoDictionary,
              let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32,
              let feed = info["SUFeedURL"] as? String, let url = URL(string: feed),
              url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUSignedFeedFailureExpirationInterval"] as? Int == 0,
              info["SUAllowsAutomaticUpdates"] as? Bool == false,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
        )
        do {
            try controller.updater.start()
            self.controller = controller
            automaticChecks = controller.updater.automaticallyChecksForUpdates
            canCheck = controller.updater.canCheckForUpdates
            observation = controller.updater.observe(\.canCheckForUpdates) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    canCheck = self.controller?.updater.canCheckForUpdates == true
                }
            }
        } catch {
            HubLogger.shared.error("Updater startup failed: \(HubLogger.safeErrorSummary(error))")
        }
        #endif
    }

    // Prefer the validated bundle URL to any legacy SUFeedURL in user defaults.
    func feedURLString(for updater: SPUUpdater) -> String? {
        Bundle.main.infoDictionary?["SUFeedURL"] as? String
    }

    var actions: AppUpdateActions? {
        guard let controller else { return nil }
        return AppUpdateActions(
            canCheck: canCheck && !installationRequested,
            automaticChecks: Binding(
                get: { self.automaticChecks },
                set: { enabled in
                    controller.updater.automaticallyChecksForUpdates = enabled
                    self.automaticChecks = controller.updater.automaticallyChecksForUpdates
                }
            ),
            check: {
                guard controller.updater.canCheckForUpdates, !self.installationRequested else { return }
                controller.checkForUpdates(nil)
            }
        )
    }

    /// Recheck at termination, as work may start while the installer is downloading.
    func canInstall() -> Bool {
        let chats = ChatRunRegistry.shared
        guard !MailComposeLifecycle.hasInFlightSends, !NotesLifecycle.hasWorkPreventingUpdate,
              !chats.hasActiveRuns, !chats.hasUnhandoffableRunningRuns, !chats.hasUncertainHandoffClaims,
              !chats.menuBarActivity.isWorking, !ScheduledTaskCenter.shared.hasWorkPreventingUpdate,
              !JobCenter.shared.snapshot().contains(where: { $0.isActive || $0.state == .awaitingSave }),
              !DaemonSupervisor.shared.isRunning, !DaemonHandoffStore.standard.hasActionableRecords,
              !NoteBackgroundHandoff.hasRequests else {
            let alert = NSAlert()
            alert.messageText = L.string("updates.busy.title")
            alert.informativeText = L.string("updates.busy.detail")
            alert.addButton(withTitle: L.string("common.ok"))
            alert.runModal()
            return false
        }
        return true
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { canInstall() }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installationRequested = true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
                 error: (any Error)?) {
        installationRequested = false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        installationRequested = false
    }
}
