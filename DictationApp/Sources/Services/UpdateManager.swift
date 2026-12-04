import AppKit
import Sparkle
import os

private let logger = Logger(subsystem: "com.dictationapp.DictationApp", category: "UpdateManager")

/// Checks for new releases once a day (Info.plist `SUFeedURL`: the appcast.xml of the latest GitHub
/// release) and asks in a glass card before installing. Sparkle downloads, verifies the EdDSA
/// signature, installs and relaunches; this class is only its user interface.
@MainActor
final class UpdateManager: NSObject, SPUUserDriver {
    static let shared = UpdateManager()

    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: nil)
    private let popup = UpdatePopupController.shared
    /// `["version": String, "notes": [String]]` of the update the user chose to install.
    private let whatsNewKey = "pendingWhatsNew"
    /// Sparkle ends every update session with `dismissUpdateInstallation`, silent background checks
    /// included; that must not close the "What's new" card.
    private var showingWhatsNew = false
    private var expectedBytes: UInt64 = 0
    private var receivedBytes: UInt64 = 0

    private override init() {
        super.init()
    }

    func start() {
        showWhatsNewIfUpdated()
        do {
            try updater.start()
        } catch {
            logger.error("Updater did not start: \(error.localizedDescription, privacy: .public)")
        }
    }

    func checkForUpdates() {
        updater.checkForUpdates()
    }

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    // MARK: - Cards

    private func present(_ card: UpdateCard) {
        showingWhatsNew = false
        popup.present(card)
    }

    private func showMessage(_ title: String, _ text: String, acknowledgement: @escaping () -> Void) {
        present(UpdateCard(title: title, subtitle: text, primary: .init(title: "OK") { [popup] in
            popup.hide()
            acknowledgement()
        }))
    }

    /// The first launch after an update installed from the card shows that update's notes once.
    private func showWhatsNewIfUpdated() {
        guard let pending = UserDefaults.standard.dictionary(forKey: whatsNewKey),
              pending["version"] as? String == currentVersion else { return }
        UserDefaults.standard.removeObject(forKey: whatsNewKey)
        present(UpdateCard(title: "Updated to \(currentVersion)", subtitle: "What's new",
                           notes: pending["notes"] as? [String] ?? [],
                           primary: .init(title: "OK") { [popup] in popup.hide() }))
        showingWhatsNew = true
    }

    /// The appcast description holds one change per line (written by the release workflow).
    private static func notes(of item: SUAppcastItem) -> [String] {
        (item.itemDescription ?? "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: - SPUUserDriver

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        // Not asked in practice: Info.plist turns on SUEnableAutomaticChecks.
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: true, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        present(UpdateCard(title: "Checking for updates…", subtitle: "DictationApp \(currentVersion)",
                           secondary: .init(title: "Cancel") { [popup] in
                               popup.hide()
                               cancellation()
                           }))
    }

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let version = appcastItem.displayVersionString
        let notes = Self.notes(of: appcastItem)
        present(UpdateCard(
            title: "Update available",
            subtitle: "DictationApp \(version) · you have \(currentVersion)",
            notes: notes,
            primary: .init(title: "Update") { [self] in
                UserDefaults.standard.set(["version": version, "notes": notes], forKey: whatsNewKey)
                present(UpdateCard(title: "Downloading update…", subtitle: "DictationApp \(version)", progress: 0))
                reply(.install)
            },
            secondary: .init(title: "Later") { [popup] in
                popup.hide()
                reply(.dismiss)
            }))
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: any Error) {}

    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        showMessage("You're up to date", "DictationApp \(currentVersion) is the newest version.",
                    acknowledgement: acknowledgement)
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        logger.error("Update failed: \(error.localizedDescription, privacy: .public)")
        showMessage("Update failed", error.localizedDescription, acknowledgement: acknowledgement)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        expectedBytes = 0
        receivedBytes = 0
    }

    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {
        expectedBytes = expectedContentLength
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        receivedBytes += length
        if expectedBytes > 0 {
            popup.setProgress(min(1, Double(receivedBytes) / Double(expectedBytes)))
        }
    }

    func showDownloadDidStartExtractingUpdate() {
        present(UpdateCard(title: "Installing update…", subtitle: "DictationApp restarts in a moment.", progress: 0))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        popup.setProgress(progress)
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        reply(.install)  // the user already chose Update on the card
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool,
                              retryTerminatingApplication: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        if !showingWhatsNew { popup.hide() }
    }
}
