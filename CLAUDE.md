# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run

```bash
# Full build + install to /Applications. Version = last git tag (APP_VERSION overrides).
# Signed with the self-signed "DictationApp Signing" certificate if it is in the keychain, else ad-hoc.
./install.sh

# Build only (Release, unsigned)
xcodebuild -project DictationApp/DictationApp.xcodeproj -scheme DictationApp \
  -configuration Release CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO \
  -derivedDataPath build -quiet

# Sign: Sparkle's helpers first, then the app with entitlements (microphone + accessibility).
# The fixed identity keeps users' Accessibility and Keychain permissions across updates ("-" = ad-hoc).
xattr -cr build/Build/Products/Release/DictationApp.app
codesign --force --deep --sign "DictationApp Signing" \
  build/Build/Products/Release/DictationApp.app/Contents/Frameworks/Sparkle.framework
codesign --force --sign "DictationApp Signing" --entitlements DictationApp/DictationApp.entitlements \
  build/Build/Products/Release/DictationApp.app

# Resolve SPM dependencies separately
xcodebuild -resolvePackageDependencies \
  -project DictationApp/DictationApp.xcodeproj -scheme DictationApp
```

There is no test target. `./tests/test_splitter.sh` checks `AudioSplitter` with the Swift compiler alone. Xcode 15.4+ with Swift 6.0 is required. Deployment target is macOS 14.0+.

## Architecture

Menu bar-only macOS app (`LSUIElement=true`) that records speech, sends it to Groq's Whisper API, and pastes the transcription into the frontmost app.

### Core Flow

**Hotkey (Option+Space)** → `HotkeyManager` → `AudioRecorder.startRecording()` (16kHz mono AAC/m4a to temp file, from the system input; from the Mac's built-in microphone when the system input is a Bluetooth headset, because macOS gives a recording only silence from AirPods that are playing another device's audio) → **Hotkey again** → `AudioRecorder.stopRecording()` → posts `recordingDidStop` notification → `TranscriptionManager` picks it up → `AudioSplitter.pieces()` leaves out long silences and cuts the speech into FLAC pieces of at most 28 s, because Whisper loses speech in files longer than its 30 s window → `APIClient.transcribe()` per piece, 4 at a time, with the first usable key from Settings (on 429/401 `TranscriptionManager` resends the same piece with the next key; if every key fails, the recording is kept in Application Support for the "Retry Last Recording" menu item) (multipart POST to `api.groq.com/openai/v1/audio/transcriptions`, model `whisper-large-v3` by default, `whisper-large-v3-turbo` selectable in Settings via `@AppStorage("transcriptionModel")`) → `PasteManager.pasteText()` (writes to clipboard, simulates Cmd+V via Accessibility API)

### Wiring

- **AppDelegate** (`Sources/App/AppDelegate.swift`) is the orchestrator — sets up the menu bar, registers NotificationCenter observers, and updates the menu bar icon state machine (idle/recording/processing/error)
- **Services are singletons** (`ServiceName.shared`), all `@MainActor`, communicate via `NotificationCenter` (not direct references)
- **Notification names** follow `verbDidNoun` pattern: `.recordingDidStart`, `.transcriptionDidComplete`, `.transcriptionDidFail`
- **DictationAppApp.swift** is the SwiftUI `@main` entry point — it only creates the `AppDelegate` via `@NSApplicationDelegateAdaptor`

### Key Services

| Service | Purpose |
|---------|---------|
| `TranscriptionManager` | Orchestrates record → API → paste pipeline |
| `AudioSplitter` | Leaves out long silences and cuts a recording into FLAC pieces of at most 28 s, one Whisper window each |
| `APIClient` | Groq API client with error classification, separate URLSessions (10s validation, 60s transcription) |
| `PasteManager` | Clipboard write + Cmd+V simulation via `CGEventCreateKeyboardEvent` / Accessibility API |
| `ErrorNotifier` | User-facing error notifications, uses `NotificationThrottler` (5s minimum interval per category) |
| `KeychainManager` | Ordered list of API keys in macOS Keychain (service: `com.dictationapp.DictationApp`, key: `groq_api_keys`, legacy `groq_api_key` read as fallback); per-key block times after 429 (in memory) and audio-seconds usage (UserDefaults `apiKeyUsage`, by SHA-256 fingerprint) |
| `UpdateManager` | Sparkle `SPUUserDriver`: checks the latest release's `appcast.xml` daily (Info.plist `SUFeedURL`), asks in a glass card (`Views/UpdatePopup.swift`) before installing, never installs on its own; shows "What's new" after an update (UserDefaults `pendingWhatsNew`) |

### Entitlements

- `com.apple.security.device.audio-input` — microphone access
- `com.apple.security.automation.apple-events` — paste simulation into other apps

## Conventions

- Swift 6 strict concurrency: all UI-touching classes are `@MainActor`, `APIClient` conforms to `Sendable`
- Error enums have a `userMessage` property for display text (see `APIError` in `APIClient.swift`)
- `// MARK: - Section` for code organization
- Three SPM dependencies only: `KeyboardShortcuts` (global hotkey), `KeychainAccess` (keychain wrapper) and `Sparkle` (in-app updates)
- User preferences via `@AppStorage` / `UserDefaults` (e.g., `transcriptionLanguage`)
- `@preconcurrency import UserNotifications` needed for Xcode 16.4+ compatibility

## CI/CD

GitHub Actions workflow (`.github/workflows/release.yml`) triggers on `v*` tags. It builds with the tag as version, signs with the "DictationApp Signing" certificate (secrets `SIGNING_CERT_P12`, `SIGNING_CERT_PASSWORD`), creates the DMG, signs it for Sparkle (secret `SPARKLE_PRIVATE_KEY`; public key in Info.plist `SUPublicEDKey`) and publishes the DMG plus `appcast.xml`. Installed apps read `releases/latest/download/appcast.xml`. The update card lists the `feat:`/`fix:` commit titles since the previous tag, so write those for users.

The certificate and the Sparkle key (generate_keys account `dictationapp`) also live in the maintainer's login keychain; GitHub secrets can't be read back. Losing the Sparkle key means every user reinstalls by hand once. To release:

```bash
git tag v1.x.x && git push origin v1.x.x
```

## Repo Layout

The Xcode project lives in `DictationApp/` (subdirectory). The repo root has `install.sh`, `README.md`, `SETUP.md`, and the `.github/` workflows. The `.planning/` directory contains architecture analysis docs from initial development.
