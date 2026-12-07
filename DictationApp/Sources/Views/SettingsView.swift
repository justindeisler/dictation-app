import SwiftUI

struct SettingsView: View {
    @State private var apiKeys: [String] = [""]
    @State private var originalAPIKeys: [String] = []
    /// The key transcriptions currently go to (first one not used up), fixed when the window opens.
    @State private var activeKey: String?
    @State private var isValidating = false
    @State private var showValidationError = false
    @State private var validationError: String = ""

    @AppStorage("transcriptionLanguage") private var languagePreference: String = "auto"
    @State private var originalLanguagePreference: String = "auto"

    @AppStorage("transcriptionModel") private var modelPreference: String = "whisper-large-v3"
    @State private var originalModelPreference: String = "whisper-large-v3"

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // Content area - single view layout per user decision
            Form {
                Section {
                    ForEach(apiKeys.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                SecureField("Groq API key \(index + 1)", text: keyBinding(index))
                                    .textFieldStyle(.roundedBorder)
                                    .help("Your API key from console.groq.com")
                                Button {
                                    apiKeys.remove(at: index)
                                } label: {
                                    Label("Remove key \(index + 1)", systemImage: "minus.circle")
                                        .labelStyle(.iconOnly)
                                }
                                .buttonStyle(.borderless)
                                .disabled(apiKeys.count == 1)
                            }
                            Text(keyStatus(at: index))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        apiKeys.append("")
                    } label: {
                        Label("Add Key", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)

                    Text("Keys are used one after another. When one is used up, the next takes over automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Link("Get your API key from console.groq.com",
                         destination: URL(string: "https://console.groq.com/keys")!)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("API Keys")
                        .font(.headline)
                }

                Section {
                    Picker("Language", selection: $languagePreference) {
                        Text("Auto-detect").tag("auto")
                        Text("English").tag("en")
                        Text("German").tag("de")
                    }
                    .pickerStyle(.segmented)

                    Text("Pick your language for the best accuracy. Auto-detect cannot correct names like Claude.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("Model", selection: $modelPreference) {
                        Text("Accurate (large-v3)").tag("whisper-large-v3")
                        Text("Fast (turbo)").tag("whisper-large-v3-turbo")
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Transcription")
                        .font(.headline)
                }
            }
            .formStyle(.grouped)
            .padding()

            Divider()

            // Button bar - explicit save behavior per user decision
            HStack(spacing: 12) {
                Button("Cancel") {
                    apiKeys = originalAPIKeys.isEmpty ? [""] : originalAPIKeys  // Discard API key changes
                    languagePreference = originalLanguagePreference  // Discard language changes
                    modelPreference = originalModelPreference
                    closeWindow()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                if isValidating {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                    Text("Validating...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("Save") {
                    Task {
                        await validateAndSave()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isValidating || !hasChanges)
            }
            .padding()
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 500, height: 500)
        .onAppear {
            loadCurrentSettings()
        }
        .alert("API Key Validation Failed", isPresented: $showValidationError) {
            Button("OK") { }
        } message: {
            Text(validationError)
        }
    }

    /// Entered keys without blanks; at least one is needed to save.
    private var cleanedKeys: [String] {
        apiKeys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private var apiKeysChanged: Bool {
        !cleanedKeys.isEmpty && cleanedKeys != originalAPIKeys
    }

    /// Check if any settings have changed from their original values
    private var hasChanges: Bool {
        let languageChanged = languagePreference != originalLanguagePreference
        let modelChanged = modelPreference != originalModelPreference
        return apiKeysChanged || languageChanged || modelChanged
    }

    /// Binding that tolerates a row index SwiftUI still renders after the row was removed.
    private func keyBinding(_ index: Int) -> Binding<String> {
        Binding(
            get: { apiKeys.indices.contains(index) ? apiKeys[index] : "" },
            set: { if apiKeys.indices.contains(index) { apiKeys[index] = $0 } }
        )
    }

    /// "Active · 12 min last hour · 47 min last 24 h", "Used up until 14:32 · …", "Not used yet".
    private func keyStatus(at index: Int) -> String {
        guard apiKeys.indices.contains(index) else { return "" }
        let key = apiKeys[index].trimmingCharacters(in: .whitespacesAndNewlines)
        guard originalAPIKeys.contains(key) else { return "Not used yet" }

        let keychain = KeychainManager.shared
        let state: String
        if let until = keychain.blockedUntil(for: key) {
            state = "Used up until \(until.formatted(date: .omitted, time: .shortened))"
        } else {
            state = key == activeKey ? "Active" : "Ready"
        }
        let usage = keychain.usage(for: key)
        return "\(state) · \(minutes(usage.lastHour)) last hour · \(minutes(usage.last24h)) last 24 h"
    }

    private func minutes(_ seconds: TimeInterval) -> String {
        seconds > 0 && seconds < 60 ? "<1 min" : "\(Int((seconds / 60).rounded())) min"
    }

    private func loadCurrentSettings() {
        let savedKeys = KeychainManager.shared.loadAPIKeys()
        apiKeys = savedKeys.isEmpty ? [""] : savedKeys
        originalAPIKeys = savedKeys
        activeKey = KeychainManager.shared.usableAPIKeys().first
        originalLanguagePreference = languagePreference
        originalModelPreference = modelPreference
    }

    private func validateAndSave() async {
        isValidating = true
        var failingKeyNumber: Int?

        do {
            // Only validate and save API keys if they changed
            if apiKeysChanged {
                let keys = cleanedKeys
                // User decision: auto-validate on save (only keys that are new)
                for (index, key) in keys.enumerated() where !originalAPIKeys.contains(key) {
                    failingKeyNumber = index + 1
                    try await APIClient.shared.validateAPIKey(key)
                }
                failingKeyNumber = nil

                // Save to Keychain
                try KeychainManager.shared.saveAPIKeys(keys)
                originalAPIKeys = keys
                apiKeys = keys
            }

            // Update originals to prevent re-save prompt
            // (Language is already saved via @AppStorage)
            originalLanguagePreference = languagePreference
            originalModelPreference = modelPreference

            // Close window on success
            await MainActor.run {
                closeWindow()
            }
        } catch let error as APIError {
            // User decision: alert dialog on validation failure
            validationError = failingKeyNumber.map { "Key \($0): \(error.userMessage)" } ?? error.userMessage
            showValidationError = true
        } catch {
            validationError = "Unable to save API key. Please try again."
            showValidationError = true
        }

        isValidating = false
    }

    private func closeWindow() {
        NSApp.keyWindow?.close()
    }
}

#Preview {
    SettingsView()
}
