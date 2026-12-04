import Foundation
import CryptoKit
import KeychainAccess

/// Stores the Groq API keys in the macOS Keychain and tracks per-key rate-limit and usage state.
/// Keys are used one after another in list order: a key that hits its limit is skipped until
/// Groq's retry-after time has passed, then it is first in line again.
@MainActor
final class KeychainManager {
    static let shared = KeychainManager()

    private let keychain = Keychain(service: "com.dictationapp.DictationApp")
    private let apiKeysKey = "groq_api_keys"
    /// Single-key entry from before multi-key support; read as fallback so it becomes key 1.
    private let legacyAPIKeyKey = "groq_api_key"
    private let usageDefaultsKey = "apiKeyUsage"

    // shortcut: blocked times live in memory only, so after an app restart a used-up key costs one 429 round trip; persist them if that becomes annoying.
    private var blockedUntilByKey: [String: Date] = [:]

    private init() {}

    // MARK: - Keys

    /// All configured keys in the order they are used.
    func loadAPIKeys() -> [String] {
        guard let stored = (try? keychain.get(apiKeysKey)) ?? (try? keychain.get(legacyAPIKeyKey)) else {
            return []
        }
        return stored.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func saveAPIKeys(_ keys: [String]) throws {
        try keychain.set(keys.joined(separator: "\n"), key: apiKeysKey)
        try? keychain.remove(legacyAPIKeyKey)

        // Drop usage history of keys that were removed.
        let kept = Set(keys.map(fingerprint))
        let usage = UserDefaults.standard.dictionary(forKey: usageDefaultsKey) ?? [:]
        UserDefaults.standard.set(usage.filter { kept.contains($0.key) }, forKey: usageDefaultsKey)
    }

    func hasAPIKey() -> Bool {
        !loadAPIKeys().isEmpty
    }

    // MARK: - Rate Limits

    /// Skip `key` for `seconds` (Groq's retry-after); 10 minutes when Groq sent none.
    func markUnavailable(_ key: String, for seconds: TimeInterval?) {
        blockedUntilByKey[key] = Date().addingTimeInterval(seconds ?? 600)
    }

    /// When `key` is usable again, or nil if it is usable now.
    func blockedUntil(for key: String) -> Date? {
        guard let date = blockedUntilByKey[key], date > Date() else { return nil }
        return date
    }

    /// Keys that are not used up, in list order. The first one is the active key.
    func usableAPIKeys() -> [String] {
        loadAPIKeys().filter { blockedUntil(for: $0) == nil }
    }

    /// Seconds until the first used-up key becomes usable again.
    func secondsUntilNextKey() -> TimeInterval? {
        loadAPIKeys().compactMap { blockedUntil(for: $0) }.min()?.timeIntervalSinceNow
    }

    // MARK: - Usage

    /// Counts audio seconds sent with `key`, kept for 24 h. Stored under a SHA-256
    /// fingerprint so the key itself never lands in UserDefaults.
    func recordUsage(_ key: String, seconds: TimeInterval) {
        let now = Date().timeIntervalSince1970
        var all = storedUsage()
        let recent = (all[fingerprint(key)] ?? []).filter { now - $0[0] < 86_400 }
        all[fingerprint(key)] = recent + [[now, seconds]]
        UserDefaults.standard.set(all, forKey: usageDefaultsKey)
    }

    /// Audio seconds sent with `key` in the last hour and the last 24 hours.
    func usage(for key: String) -> (lastHour: TimeInterval, last24h: TimeInterval) {
        let now = Date().timeIntervalSince1970
        let entries = storedUsage()[fingerprint(key)] ?? []
        func total(within window: TimeInterval) -> TimeInterval {
            entries.filter { now - $0[0] < window }.reduce(0) { $0 + $1[1] }
        }
        return (total(within: 3_600), total(within: 86_400))
    }

    /// `[fingerprint: [[timestamp, seconds]]]`, malformed entries dropped.
    private func storedUsage() -> [String: [[Double]]] {
        let raw = UserDefaults.standard.dictionary(forKey: usageDefaultsKey) as? [String: [[Double]]] ?? [:]
        return raw.mapValues { $0.filter { $0.count == 2 } }
    }

    private func fingerprint(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
