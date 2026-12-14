import AppKit
import SwiftUI
@preconcurrency import UserNotifications

// MARK: - Menu Bar Icon State

/// Visual states for the menu bar icon
enum MenuBarIconState {
    case idle
    case recording
    case processing    // Transcribing in progress (ERR-04)
    case error         // Transient error indicator (ERR-04)

    var symbolName: String {
        switch self {
        case .idle: return "waveform"
        case .recording: return "waveform.circle.fill"
        case .processing: return "waveform.badge.ellipsis"
        case .error: return "waveform.badge.exclamationmark"
        }
    }

    var tintColor: NSColor? {
        switch self {
        case .idle: return nil  // Uses template mode (adapts to light/dark)
        case .recording: return .systemRed
        case .processing: return .systemBlue
        case .error: return .systemYellow
        }
    }

    var isTemplate: Bool {
        self == .idle  // Only idle uses template mode
    }
}

// MARK: - App Delegate

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var statusItem: NSStatusItem?
    var settingsWindowController: NSWindowController?
    private var historyWindowController: NSWindowController?
    private var recentMenu: NSMenu!
    private var currentIconState: MenuBarIconState = .idle

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        setupRecordingStateObservers()
        setupNotifications()              // NEW: Notification infrastructure
        setupTranscriptionObservers()     // NEW: Wire transcription to paste
        setupPermissions()                // Request permissions at launch
        HotkeyManager.shared.setupHotkey()
        UpdateManager.shared.start()      // Daily update check, "What's new" after an update
    }

    // MARK: - Permission Setup

    /// Check microphone status and request accessibility at launch.
    /// Microphone: only CHECK status here — HotkeyManager is the sole requester (no race condition).
    /// Accessibility: request once at launch for Cmd+V paste simulation.
    private func setupPermissions() {
        // Microphone: only CHECK status, never request here.
        // HotkeyManager.handleHotkeyPressed() is the sole requester (no race condition).
        let micStatus = PermissionManager.shared.checkMicrophonePermission()
        if micStatus == .granted {
            HotkeyManager.shared.microphonePermissionGranted = true
        }

        // Accessibility: request once at launch for Cmd+V paste simulation.
        if !PermissionManager.shared.checkAccessibilityPermission() {
            PermissionManager.shared.requestAccessibilityPermission()
        }
    }

    // MARK: - Recording State Observers

    private func setupRecordingStateObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRecordingStarted),
            name: .recordingDidStart,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRecordingStopped),
            name: .recordingDidStop,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRecordingAutoStopped),
            name: .recordingDidAutoStop,
            object: nil
        )
    }

    @objc func handleRecordingStarted() {
        statusItem?.button?.toolTip = "Recording..."
        updateMenuBarIcon(state: .recording)
    }

    @objc func handleRecordingStopped(_ notification: Notification) {
        // Don't reset to idle here - let transcription lifecycle handle icon state
        // Recording stopped means we're transitioning to processing state
        // The transcriptionWillStart notification will set processing
        // The transcriptionDidComplete/transcriptionDidFail will reset to idle/error
    }

    @objc func handleRecordingAutoStopped(_ notification: Notification) {
        // Recording hit the 10-minute safety limit
        updateMenuBarIcon(state: .processing)
        statusItem?.button?.toolTip = "Recording stopped at 10-minute limit. Transcribing..."
    }

    // MARK: - Notification Setup

    private func setupNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        // Define "Copy to Clipboard" action for transcription notifications
        let copyAction = UNNotificationAction(
            identifier: "COPY_ACTION",
            title: "Copy to Clipboard",
            options: .foreground
        )

        let category = UNNotificationCategory(
            identifier: "TRANSCRIPTION_READY",
            actions: [copyAction],
            intentIdentifiers: [],
            options: []
        )

        center.setNotificationCategories([category])

        // Register error notification categories (ERR-01, ERR-02)
        ErrorNotifier.shared.setupNotificationCategories()

        // Check notification authorization status — only request if not yet determined.
        // Avoids showing a notification permission modal on every launch when already granted/denied.
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    if let error = error {
                        print("Notification authorization error: \(error)")
                    } else if granted {
                        print("Notification permission granted")
                    }
                }
            }
        }
    }

    // MARK: - Transcription Observers

    private func setupTranscriptionObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTranscriptionWillStart),
            name: .transcriptionWillStart,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTranscriptionComplete),
            name: .transcriptionDidComplete,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTranscriptionFailed),
            name: .transcriptionDidFail,
            object: nil
        )
    }

    @objc func handleTranscriptionWillStart() {
        updateMenuBarIcon(state: .processing)
    }

    @objc func handleTranscriptionComplete(_ notification: Notification) {
        // Reset icon to idle on successful transcription (ERR-04)
        statusItem?.button?.toolTip = "DictationApp"
        // The pill's check mark only when there is text to paste.
        let hasText = (notification.object as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        updateMenuBarIcon(state: .idle, succeeded: hasText)

        guard let text = notification.object as? String else {
            print("Transcription notification missing text")
            return
        }

        // Save to recent transcriptions history
        RecentTranscriptionsManager.shared.save(text)

        // Trigger automatic paste (OUT-03)
        Task {
            await PasteManager.shared.pasteText(text)
        }
    }

    @objc func handleTranscriptionFailed(_ notification: Notification) {
        // Show error state in menu bar (transient, auto-resets - ERR-04); the pill also names the reason.
        updateMenuBarIcon(state: .error, failure: (notification.userInfo?["error"] as? APIError)?.pillHint)

        // TranscriptionManager posts error.userMessage as notification.object (string)
        // Support both: Error in userInfo (preferred) or legacy string as object
        let error: Error

        if let apiError = notification.userInfo?["error"] as? Error {
            error = apiError
        } else if let errorMessage = notification.object as? String {
            // Legacy support: TranscriptionManager posts error.userMessage as object
            error = NSError(
                domain: "TranscriptionError",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: errorMessage]
            )
        } else {
            error = NSError(
                domain: "TranscriptionError",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Unknown transcription error"]
            )
        }

        // Set tooltip so error message is visible on hover
        statusItem?.button?.toolTip = "Error: \(error.localizedDescription)"

        // Route to ErrorNotifier for user notification with throttling
        Task {
            await ErrorNotifier.shared.showTranscriptionError(error)
        }
    }

    // MARK: - Menu Bar Icon

    func updateMenuBarIcon(state: MenuBarIconState, succeeded: Bool = false,
                           failure: (symbol: String, text: String)? = nil) {
        // An earlier dictation that finishes or fails must not hide the pill of one already recording.
        if state != .recording, AudioRecorder.shared.isRecording { return }
        RecordingPillController.shared.update(for: state, succeeded: succeeded, failure: failure)
        guard let button = statusItem?.button else { return }
        currentIconState = state

        let accessibilityDesc: String
        switch state {
        case .idle:
            accessibilityDesc = "Dictation"
        case .recording:
            accessibilityDesc = "Recording"
        case .processing:
            accessibilityDesc = "Transcribing"
        case .error:
            accessibilityDesc = "Error"
        }

        if state == .idle {
            // Template mode for idle (adapts to light/dark)
            let image = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: accessibilityDesc)
            image?.isTemplate = true
            button.image = image
        } else {
            // Explicit color for non-idle states
            let config = NSImage.SymbolConfiguration(paletteColors: [state.tintColor ?? .controlAccentColor])
            if let image = NSImage(systemSymbolName: state.symbolName, accessibilityDescription: accessibilityDesc)?
                .withSymbolConfiguration(config) {
                image.isTemplate = false
                button.image = image
            }
        }

        // Auto-reset error state to idle after 5 seconds (ERR-04)
        if state == .error {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                // Only reset if still showing error (user might have started new recording)
                if self.currentIconState == .error {
                    self.statusItem?.button?.toolTip = "DictationApp"
                    self.updateMenuBarIcon(state: .idle)
                }
            }
        }

        // Watchdog: if the icon is still in .processing after 90s, the transcription
        // pipeline silently failed to post a complete/fail notification (e.g. Task
        // cancellation, programmer error in a future change). Reset to .idle so the
        // user isn't stuck looking at a fake "Transcribing..." indicator forever.
        if state == .processing {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 90_000_000_000)
                if self.currentIconState == .processing {
                    print("WARN: Processing state stuck >90s — forcing reset to idle")
                    self.statusItem?.button?.toolTip = "DictationApp"
                    self.updateMenuBarIcon(state: .idle)
                }
            }
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            // User decision: SF Symbol for icon (waveform per research)
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Dictation")
            button.image?.isTemplate = true  // Adapts to light/dark mode
        }

        let menu = NSMenu()

        // Settings (Cmd+,)
        menu.addItem(NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())

        // About
        menu.addItem(NSMenuItem(title: "About DictationApp", action: #selector(showAbout), keyEquivalent: ""))

        // Check for Updates (placeholder per user's Claude discretion)
        menu.addItem(NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        // Recent transcriptions submenu (dynamically populated in menuWillOpen)
        recentMenu = NSMenu()
        recentMenu.addItem(NSMenuItem(title: "No recent transcriptions", action: nil, keyEquivalent: ""))
        let recentItem = NSMenuItem(title: "Recent Transcriptions", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        menu.addItem(recentItem)
        // Visible only while a failed recording is kept (see TranscriptionManager)
        menu.addItem(NSMenuItem(title: "Retry Last Recording", action: #selector(retryLastRecording), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        // Shortcuts info
        menu.addItem(NSMenuItem(title: "Keyboard Shortcuts", action: #selector(showShortcuts), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        // Launch at login toggle
        let launchToggle = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin(_:)), keyEquivalent: "")
        // User decision: reflect actual system state
        launchToggle.state = LoginItemManager.shared.isEnabled() ? .on : .off
        menu.addItem(launchToggle)
        menu.addItem(NSMenuItem.separator())

        // Quit (Cmd+Q)
        menu.addItem(NSMenuItem(title: "Quit DictationApp", action: #selector(quit), keyEquivalent: "q"))

        menu.delegate = self
        statusItem?.menu = menu
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        // Update Launch at Login state each time menu opens
        if let launchItem = menu.item(withTitle: "Launch at Login") {
            launchItem.state = LoginItemManager.shared.isEnabled() ? .on : .off
        }

        if let retryItem = menu.item(withTitle: "Retry Last Recording") {
            retryItem.isHidden = !TranscriptionManager.shared.hasFailedRecording || AudioRecorder.shared.isRecording
        }

        // Dynamically populate Recent Transcriptions submenu
        recentMenu.removeAllItems()
        if let recent = RecentTranscriptionsManager.shared.getMostRecent() {
            // Show truncated preview of most recent transcription (disabled)
            let preview = String(recent.text.prefix(60)) + (recent.text.count > 60 ? "..." : "")
            let previewItem = NSMenuItem(title: preview, action: nil, keyEquivalent: "")
            previewItem.isEnabled = false
            recentMenu.addItem(previewItem)
            recentMenu.addItem(NSMenuItem.separator())
            recentMenu.addItem(NSMenuItem(title: "Show All...", action: #selector(showTranscriptionHistory), keyEquivalent: ""))
        } else {
            recentMenu.addItem(NSMenuItem(title: "No recent transcriptions", action: nil, keyEquivalent: ""))
        }
    }

    @objc func retryLastRecording() {
        Task { await TranscriptionManager.shared.retryFailedRecording() }
    }

    @objc func openSettings() {
        if settingsWindowController == nil {
            let settingsView = SettingsView()
            let hostingController = NSHostingController(rootView: settingsView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = "DictationApp Settings"
            window.styleMask = [.titled, .closable]  // No resize - fixed layout
            window.setContentSize(NSSize(width: 500, height: 500))
            window.center()

            // User decision: separate floating window
            window.level = .floating
            window.isMovableByWindowBackground = true

            settingsWindowController = NSWindowController(window: window)
        }

        settingsWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showTranscriptionHistory() {
        if historyWindowController == nil {
            let historyView = TranscriptionHistoryView()
            let hostingController = NSHostingController(rootView: historyView)

            let window = NSWindow(contentViewController: hostingController)
            window.title = "Transcription History"
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 500, height: 400))
            window.center()

            window.level = .floating
            window.isMovableByWindowBackground = true

            historyWindowController = NSWindowController(window: window)
        }

        historyWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func checkForUpdates() {
        UpdateManager.shared.checkForUpdates()
    }

    @objc func showShortcuts() {
        let alert = NSAlert()
        alert.messageText = "Keyboard Shortcuts"
        alert.informativeText = "Option + Space: Toggle recording\n\nStart dictating and your words will appear in the active text field."
        alert.runModal()
    }

    /// Show blocking alert when API key is missing (ERR-03)
    func showMissingAPIKeyAlert() {
        let alert = NSAlert()
        alert.messageText = "API Key Required"
        alert.informativeText = """
        DictationApp needs a Groq API key to transcribe your recordings.

        You can get a free API key from console.groq.com
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Get API Key")
        alert.addButton(withTitle: "Later")

        let response = alert.runModal()

        switch response {
        case .alertFirstButtonReturn:  // Open Settings
            openSettings()

        case .alertSecondButtonReturn: // Get API Key
            if let url = URL(string: "https://console.groq.com/keys") {
                NSWorkspace.shared.open(url)
            }

        default:
            break  // Later - do nothing
        }
    }

    @objc func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        let manager = LoginItemManager.shared
        let currentState = manager.isEnabled()

        do {
            try manager.setEnabled(!currentState)
            // User decision: reflect actual system state after change
            sender.state = manager.isEnabled() ? .on : .off
        } catch {
            // Show error but don't change toggle state
            let alert = NSAlert()
            alert.messageText = "Unable to Change Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()

            // Ensure toggle reflects actual state
            sender.state = manager.isEnabled() ? .on : .off
        }
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        // Handle "Copy to Clipboard" action
        if response.actionIdentifier == "COPY_ACTION" {
            let text = response.notification.request.content.body
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            print("Transcription copied to clipboard from notification action")
        }

        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show notification even when app is in foreground
        completionHandler([.banner, .sound])
    }
}
