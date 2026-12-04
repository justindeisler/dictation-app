# DictationApp

A lightweight macOS menu bar app that turns speech into text using Groq's Whisper API. Press a hotkey, speak, and the transcription is automatically pasted into whatever app you're working in.
Works great with groq's free tier ai speech-to-text model for a single person. 

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue) ![Swift 6](https://img.shields.io/badge/Swift-6.0-orange) ![License: MIT](https://img.shields.io/badge/License-MIT-green)

## Features

- **Global hotkey** (Option+Space by default, customizable) to start/stop recording
- **Instant paste** — transcription is automatically pasted into the frontmost app
- **Menu bar only** — no Dock icon, stays out of your way
- **Groq Whisper API** — accurate transcription powered by `whisper-large-v3` (switch to the faster `whisper-large-v3-turbo` in Settings)
- **Multiple languages** — select your preferred transcription language in settings
- **Secure** — API key stored in macOS Keychain, never written to disk
- **Launch at login** — optional, configurable in settings

## Requirements

- macOS 14.0 (Sonoma) or later
- A free [Groq API key](https://console.groq.com/keys)

## Quick Start

### Download (no Xcode needed)

1. Download **DictationApp-macOS.dmg** from the [latest release](https://github.com/justindeisler/dictation-app/releases/latest)
2. Open the DMG and drag **DictationApp** onto the **Applications** folder in the window
3. Allow it once past Gatekeeper (the app is not notarized). In Terminal run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/DictationApp.app
   ```
   Or open the app, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
4. Click the menu bar icon, open **Settings**, and paste your [Groq API key](https://console.groq.com/keys) (free)
5. Allow microphone access when asked, and enable DictationApp under **System Settings → Privacy & Security → Accessibility** (needed for auto-paste)
6. Press **Option+Space** to start recording, press it again to stop. The text is pasted where your cursor is.

### Build from Source

Requires Xcode 15.4+ with Swift 6.0.

```bash
git clone https://github.com/justindeisler/dictation-app.git
cd dictation-app
./install.sh
```

The script builds the app with ad-hoc signing and copies it to `/Applications`.

> **New to the command line?** See [SETUP.md](SETUP.md) for a detailed beginner-friendly guide with troubleshooting.

## Getting a Groq API Key

1. Go to [console.groq.com/keys](https://console.groq.com/keys)
2. Sign up or log in (free)
3. Create a new API key
4. Paste it into DictationApp's Settings window

Groq offers a generous free tier — more than enough for personal dictation use.

## Usage

1. **Press Option+Space** (or your custom hotkey) to start recording
2. **Speak** — a menu bar indicator shows recording is active
3. **Press the hotkey again** to stop recording
4. The transcription is **automatically pasted** into the frontmost text field

### Settings

Click the menu bar icon → Settings to configure:
- **API Keys** — one or more Groq API keys (stored in Keychain). They are used one after another: when one hits its Groq limit, the next takes over automatically. Each key shows its status and the audio minutes used in the last hour and 24 hours
- **Language** — transcription language
- **Keyboard Shortcut** — change the global hotkey
- **Launch at Login** — start DictationApp when you log in

### Permissions

DictationApp needs two macOS permissions:
- **Microphone** — to record audio for transcription
- **Accessibility** — to paste transcription into other apps via simulated keystrokes

You'll be prompted to grant these on first use. They can be managed in System Settings → Privacy & Security.

### Updates

DictationApp checks for a new release once a day. When one is out, a card in the top-right corner lists what's new: click **Update** to install it (the app restarts and shows what changed), or **Later**. Nothing is installed without your click. **Check for Updates...** in the menu checks right away.

## Architecture

```
DictationApp/
├── Sources/
│   ├── App/
│   │   ├── AppDelegate.swift        # Menu bar setup, app lifecycle
│   │   └── DictationAppApp.swift    # SwiftUI app entry point
│   ├── Models/
│   │   └── TranscriptionResult.swift # API response model
│   ├── Services/
│   │   ├── APIClient.swift          # Groq Whisper API communication
│   │   ├── AudioRecorder.swift      # Microphone recording (AVFoundation)
│   │   ├── ErrorNotifier.swift      # User-facing error alerts
│   │   ├── HotkeyManager.swift      # Global keyboard shortcut
│   │   ├── KeychainManager.swift    # Secure API key storage
│   │   ├── LoginItemManager.swift   # Launch at login via ServiceManagement
│   │   ├── NotificationThrottler.swift # Rate-limited notifications
│   │   ├── PasteManager.swift       # Clipboard + simulated Cmd+V paste
│   │   ├── PermissionManager.swift  # Microphone & accessibility checks
│   │   ├── TranscriptionManager.swift # Orchestrates record → transcribe → paste
│   │   └── UpdateManager.swift      # Update check and install via Sparkle
│   └── Views/
│       ├── SettingsView.swift       # SwiftUI settings window
│       └── UpdatePopup.swift        # Glass card for updates and "What's new"
├── DictationApp.entitlements        # audio-input + apple-events
└── Info.plist                       # App configuration
```

The app follows a **services architecture**: `AppDelegate` sets up the menu bar and wires together independent service objects. `TranscriptionManager` orchestrates the core flow: record audio → send to Groq API → paste result.

## Dependencies

All dependencies are managed via Swift Package Manager and resolve automatically when you open the project in Xcode.

| Package | Version | Purpose |
|---------|---------|---------|
| [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) | 2.4.0 | Global hotkey registration |
| [KeychainAccess](https://github.com/kishikawakatsumi/KeychainAccess) | 4.2.2 | Secure API key storage |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.10.1 | In-app updates (download, signature check, install) |

## Note on Team ID

The project file (`project.pbxproj`) contains a Team ID (`YR4WG4W3YG`). This is the original developer's Apple signing identity — it's standard for Xcode projects and not a security concern. The install script signs the app itself (with the maintainer's certificate if present, otherwise ad-hoc), so you don't need to change it. If you build manually in Xcode, replace it with your own Team ID.

## License

[MIT](LICENSE)
