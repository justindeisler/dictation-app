import Foundation
import os

private let logger = Logger(subsystem: "com.dictationapp.DictationApp", category: "TranscriptionManager")

// MARK: - Transcription Notifications

/// Notification for transcription completion (ready for Phase 4 paste)
extension Notification.Name {
    static let transcriptionWillStart = Notification.Name("transcriptionWillStart")
    static let transcriptionDidComplete = Notification.Name("transcriptionDidComplete")
    static let transcriptionDidFail = Notification.Name("transcriptionDidFail")
}

// MARK: - Transcription Manager

/// Manages transcription workflow: audio file -> Groq API -> text result
/// Bridges recording completion to API transcription with language preference support
@MainActor
final class TranscriptionManager {
    static let shared = TranscriptionManager()

    private init() {}

    /// Minimum valid m4a file size: AAC container has overhead, so minimum meaningful recording
    /// is larger than the old WAV minimum. ~8KB ≈ 2s of audio at 32kbps + container overhead;
    /// anything smaller is either an accidental tap or a header-only stub that Whisper rejects.
    private let minimumFileSize: Int64 = 8_000

    /// Process a recorded audio file and transcribe it
    /// - Parameter audioURL: URL to the recorded m4a file
    /// - Returns: Transcribed text on success, nil on failure
    @discardableResult
    func handleRecordingCompletion(audioURL: URL) async -> String? {
        // Get language preference from UserDefaults
        // Stored by SettingsView @AppStorage("transcriptionLanguage")
        let languagePreference = UserDefaults.standard.string(forKey: "transcriptionLanguage") ?? "auto"
        let language: String? = languagePreference == "auto" ? nil : languagePreference
        // Stored by SettingsView @AppStorage("transcriptionModel")
        let model = UserDefaults.standard.string(forKey: "transcriptionModel") ?? "whisper-large-v3"

        // Validate recording file before sending to API
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: audioURL.path) else {
            logger.error("Recording file missing: \(audioURL.lastPathComponent, privacy: .public)")
            NotificationCenter.default.post(
                name: .transcriptionDidFail,
                object: nil,
                userInfo: ["error": APIError.invalidResponse]
            )
            return nil
        }

        // Every exit path either deletes the temp file (success, too short) or keeps it for
        // retry (API failure). Otherwise /var/folders/.../T/ accumulates recording-*.m4a files
        // indefinitely and eventually starves new recordings.
        var durationEstimate: TimeInterval = 0
        if let attrs = try? fileManager.attributesOfItem(atPath: audioURL.path),
           let fileSize = attrs[.size] as? Int64 {
            // AAC at 32kbps = 4000 bytes/s for duration estimate (was 32000 for PCM WAV)
            durationEstimate = Double(fileSize) / 4000.0
            logger.info("Recording file: \(audioURL.lastPathComponent, privacy: .public), size=\(fileSize) bytes, ~\(String(format: "%.1f", durationEstimate), privacy: .public)s")

            if fileSize < minimumFileSize {
                logger.warning("Recording too short (\(fileSize) bytes < \(self.minimumFileSize) minimum)")
                removeRecording(audioURL)
                NotificationCenter.default.post(
                    name: .transcriptionDidFail,
                    object: nil,
                    userInfo: ["error": APIError.serverError(0, message: "Recording too short. Hold the hotkey longer.")]
                )
                return nil
            }
        }

        // Post notification that transcription is starting (for menu bar icon - ERR-04)
        NotificationCenter.default.post(
            name: .transcriptionWillStart,
            object: nil
        )

        do {
            let prompt = transcriptionPrompt(for: language)
            logger.info("Starting transcription for: \(audioURL.lastPathComponent, privacy: .public)")
            let result = try await transcribeWithKeyFailover(
                audioURL: audioURL, language: language, model: model, prompt: prompt, audioSeconds: durationEstimate
            )
            logger.info("Transcription complete: \(result.text.prefix(80), privacy: .public)")
            removeRecording(audioURL)

            // Post notification for Phase 4 paste integration
            NotificationCenter.default.post(
                name: .transcriptionDidComplete,
                object: result.text
            )

            return result.text
        } catch {
            // Keep the audio before reporting, so the error notification can point to the retry.
            keepFailedRecording(audioURL)

            // Map URLError to APIError for better network error messages (ERR-04)
            let reported: Error
            if let urlError = error as? URLError {
                reported = urlError.code == .timedOut ? APIError.timeout : APIError.networkError(urlError)
            } else {
                reported = error
            }
            logger.error("Transcription failed: \((reported as? APIError)?.userMessage ?? reported.localizedDescription, privacy: .public)")

            // Post error with full context for ErrorNotifier (ERR-01, ERR-02, ERR-04)
            NotificationCenter.default.post(
                name: .transcriptionDidFail,
                object: nil,
                userInfo: ["error": reported]
            )
            return nil
        }
    }

    // MARK: - API Key Failover

    /// Sends the recording with the first usable key. When Groq says that key is used up (429)
    /// or rejects it (401), marks it and sends the same file with the next key in the list.
    private func transcribeWithKeyFailover(
        audioURL: URL, language: String?, model: String, prompt: String, audioSeconds: TimeInterval
    ) async throws -> TranscriptionResult {
        let keychain = KeychainManager.shared
        let keys = keychain.usableAPIKeys()
        var lastError: APIError = keychain.hasAPIKey()
            ? .rateLimitExceeded(retryAfter: keychain.secondsUntilNextKey())
            : .invalidAPIKey

        for (index, key) in keys.enumerated() {
            do {
                let result = try await APIClient.shared.transcribe(
                    audioURL: audioURL, language: language, model: model, prompt: prompt, apiKey: key
                )
                // Groq bills at least 10 s of audio per request.
                keychain.recordUsage(key, seconds: max(10, audioSeconds))
                return result
            } catch APIError.rateLimitExceeded(let retryAfter) {
                keychain.markUnavailable(key, for: retryAfter)
                lastError = .rateLimitExceeded(retryAfter: keychain.secondsUntilNextKey())
                logger.info("Usable API key \(index + 1)/\(keys.count) is used up, switching to the next one")
            } catch APIError.invalidAPIKey {
                keychain.markUnavailable(key, for: 3600)
                lastError = .invalidAPIKey
                logger.warning("Usable API key \(index + 1)/\(keys.count) was rejected (401), switching to the next one")
            }
        }
        throw lastError
    }

    // MARK: - Failed Recording

    /// Where a recording whose transcription failed is kept, so it can be sent again.
    /// Application Support instead of the temp dir so it survives restarts.
    private let failedRecordingURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DictationApp/last-failed-recording.m4a")

    var hasFailedRecording: Bool {
        FileManager.default.fileExists(atPath: failedRecordingURL.path)
    }

    /// Sends the kept recording through the normal pipeline again (pill, paste, history).
    /// If it fails again, it is kept again.
    func retryFailedRecording() async {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("recording-retry-\(UUID().uuidString).m4a")
        do {
            try FileManager.default.moveItem(at: failedRecordingURL, to: tempURL)
        } catch {
            logger.error("Could not load failed recording for retry: \(error.localizedDescription, privacy: .public)")
            return
        }
        await handleRecordingCompletion(audioURL: tempURL)
    }

    /// Moves `audioURL` to `failedRecordingURL`, replacing an older failed recording.
    private func keepFailedRecording(_ audioURL: URL) {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(
                at: failedRecordingURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: failedRecordingURL)
            try fileManager.moveItem(at: audioURL, to: failedRecordingURL)
            logger.info("Kept failed recording for retry: \(self.failedRecordingURL.path, privacy: .public)")
        } catch {
            // Leave it in the temp dir rather than delete the only copy.
            logger.error("Could not keep failed recording: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func removeRecording(_ audioURL: URL) {
        do {
            try FileManager.default.removeItem(at: audioURL)
            logger.info("Cleaned up temp audio: \(audioURL.lastPathComponent, privacy: .public)")
        } catch {
            logger.warning("Failed to clean up temp audio \(audioURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Whisper Prompt

    /// Build the `prompt` sent to Groq Whisper so names like "Claude" aren't heard as "Cloud".
    ///
    /// Kept short on purpose: long vocabulary prompts make Whisper insert words that were never
    /// spoken, and an English term list pushed German dictation toward English ("Thank you.").
    /// `auto` gets bare names only (no sentence structure → no language bias).
    private func transcriptionPrompt(for language: String?) -> String {
        switch language {
        case "en": return "I'm working with Claude Code and the Anthropic API."
        case "de": return "Ich arbeite mit Claude Code und der Anthropic-API."
        default: return "Claude, Claude Code, Anthropic"
        }
    }
}
