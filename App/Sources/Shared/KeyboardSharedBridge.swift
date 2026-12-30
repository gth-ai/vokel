import Foundation
import Security

enum KeyboardBridgeStatus: String, Codable, Equatable, Sendable {
    case armed
    case recording
    case transcribing
}

/// Configurable idle standby duration for VokelKeyboard background audio sessions.
/// Resets automatically after every completed keyboard dictation.
enum KeyboardStandbyDuration: Int, CaseIterable, Identifiable, Sendable {
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case sixtyMinutes = 3600

    static let defaultDuration: KeyboardStandbyDuration = .fifteenMinutes
    static let defaultsKey = "vokel.keyboardStandbyDurationSeconds"

    var id: Int { rawValue }
    var minutes: Int { rawValue / 60 }

    static func load(from defaults: UserDefaults = .standard) -> KeyboardStandbyDuration {
        let saved = defaults.integer(forKey: defaultsKey)
        return KeyboardStandbyDuration(rawValue: saved) ?? defaultDuration
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

struct KeyboardBridgeState: Codable, Equatable, Sendable {
    let stateRevision: UInt64
    let dictationID: String?
    let status: KeyboardBridgeStatus
    let committedText: String
    let partialText: String
    let liveText: String
    let finalText: String?
    let finalDictationID: String?
    let finalTextUpdatedAt: Double
    let finalSequence: UInt64
    let clearedLastTextRevision: UInt64
    let levels: [Float]
    let detectedLanguage: String?
    let languageCode: String
    let translationTargetCode: String
    let recordingElapsedSeconds: Int
    let remainingStandbySeconds: Int
    let noticeMessage: String?
    let errorMessage: String?
}

struct KeyboardStartRequest: Codable, Equatable, Sendable {
    let dictationID: String?
    let languageCode: String?
    let translationTargetCode: String?
}

struct KeyboardDictationCommandRequest: Codable, Equatable, Sendable {
    let dictationID: String?
}

struct KeyboardConfigRequest: Codable, Equatable, Sendable {
    let languageCode: String?
    let translationTargetCode: String?
}

/// One-time short-lived activation ticket written by `VokelKeyboard` right before opening `vokel://keyboard-arm`.
/// Prevents external apps or links from silently arming the microphone via the public URL scheme.
struct KeyboardArmTicket: Codable, Equatable, Sendable {
    let nonce: String
    let createdAt: Double

    static let ttlSeconds: TimeInterval = 20
}

/// Host-owned session coordinates & recent text (written solely by `Vokel` to prevent cross-process races).
struct KeyboardSharedSession: Codable, Equatable, Sendable {
    var port: UInt16
    var token: String
    var armedUntilEpoch: Double
    var lastText: String
    var lastTextUpdatedAt: Double
    var themeMode: String

    static let empty = KeyboardSharedSession(
        port: 0,
        token: "",
        armedUntilEpoch: 0,
        lastText: "",
        lastTextUpdatedAt: 0,
        themeMode: "dark"
    )

    static let lastTextTTLSeconds: TimeInterval = 15 * 60 // 15 min retention cap

    var isLikelyArmed: Bool {
        port > 0 && !token.isEmpty && armedUntilEpoch > Date().timeIntervalSince1970
    }

    var freshLastText: String {
        guard !lastText.isEmpty, lastTextUpdatedAt > 0 else { return "" }
        guard (Date().timeIntervalSince1970 - lastTextUpdatedAt) <= Self.lastTextTTLSeconds else {
            return ""
        }
        return lastText
    }
}

/// Separate Keychain record for keyboard language/translation preferences (can be updated while cold without clobbering session state).
struct KeyboardSharedPreferences: Codable, Equatable, Sendable {
    var languageCode: String
    var translationTargetCode: String
    var updatedAt: Double

    static let defaultPrefs = KeyboardSharedPreferences(
        languageCode: "auto",
        translationTargetCode: "off",
        updatedAt: 0
    )
}

/// Shared Keychain IPC store between Vokel and VokelKeyboard.
/// Uses the team's wildcard keychain-access-groups (`$(AppIdentifierPrefix)ca.gth.vokel.shared`)
/// so it works seamlessly on free Personal Apple Developer Teams with zero App Groups entitlement.
enum VokelSharedKeychain {
    private static let service = "ca.gth.vokel.keyboard.bridge"
    private static let sessionAccount = "session"
    private static let prefsAccount = "prefs"
    private static let armTicketAccount = "arm_ticket"

    static var configuredAccessGroup: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "VokelKeychainAccessGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        // On unsigned Simulator test builds, $(AppIdentifierPrefix) expands to "", leaving bare "ca.gth.vokel.shared".
        // Require a real Team ID prefix before treating it as an active shared Keychain access group.
        let suffix = ".ca.gth.vokel.shared"
        guard trimmed.hasSuffix(suffix), trimmed.count > suffix.count else { return nil }
        return trimmed
    }

    /// Strictly read-only Keychain read (never mutates the host-owned session record; safe for extensions).
    static func peekSessionReadOnly() -> KeyboardSharedSession {
        if let data = readRaw(account: sessionAccount, accessGroup: configuredAccessGroup),
           let decoded = try? JSONDecoder().decode(KeyboardSharedSession.self, from: data) {
            return decoded
        }
        return .empty
    }

    static func loadSession() -> KeyboardSharedSession {
        var decoded = peekSessionReadOnly()
        if !decoded.lastText.isEmpty && decoded.freshLastText.isEmpty {
            decoded.lastText = ""
            decoded.lastTextUpdatedAt = 0
            _ = saveSession(decoded)
        }
        return decoded
    }

    @discardableResult
    static func saveSession(_ session: KeyboardSharedSession) -> OSStatus {
        guard let data = try? JSONEncoder().encode(session) else { return errSecParam }
        return writeRaw(data, account: sessionAccount, accessGroup: configuredAccessGroup)
    }

    @discardableResult
    static func updateSession(_ mutate: (inout KeyboardSharedSession) -> Void) -> OSStatus {
        var current = loadSession()
        mutate(&current)
        return saveSession(current)
    }

    static func clearLastText() {
        _ = updateSession { snap in
            snap.lastText = ""
            snap.lastTextUpdatedAt = 0
        }
    }

    static func purgeExpiredLastTextIfNeeded() {
        _ = loadSession()
    }

    /// Writes a fresh one-time deep-link activation nonce valid for 20 seconds and returns it.
    static func issueArmNonce() -> String {
        let nonce = KeyboardBridgeAuth.generateToken()
        let ticket = KeyboardArmTicket(nonce: nonce, createdAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(ticket) {
            _ = writeRaw(data, account: armTicketAccount, accessGroup: configuredAccessGroup)
        }
        return nonce
    }

    /// Atomically verifies and consumes a one-time deep-link activation nonce.
    static func consumeValidArmNonce(_ providedNonce: String?) -> Bool {
        guard let providedNonce, !providedNonce.isEmpty else { return false }
        let group = configuredAccessGroup
        guard let data = readRaw(account: armTicketAccount, accessGroup: group),
              let ticket = try? JSONDecoder().decode(KeyboardArmTicket.self, from: data) else {
            return false
        }
        // Always burn the ticket on read attempt so it can never be replayed.
        deleteRaw(account: armTicketAccount, accessGroup: group)
        let age = Date().timeIntervalSince1970 - ticket.createdAt
        guard age >= -2, age <= KeyboardArmTicket.ttlSeconds else { return false }
        return KeyboardBridgeAuth.matches(expected: ticket.nonce, provided: providedNonce)
    }

    static func loadPreferences() -> KeyboardSharedPreferences {
        let group = configuredAccessGroup
        if let data = readRaw(account: prefsAccount, accessGroup: group),
           let decoded = try? JSONDecoder().decode(KeyboardSharedPreferences.self, from: data) {
            return decoded
        }
        return .defaultPrefs
    }

    @discardableResult
    static func savePreferences(_ prefs: KeyboardSharedPreferences) -> OSStatus {
        guard let data = try? JSONEncoder().encode(prefs) else { return errSecParam }
        return writeRaw(data, account: prefsAccount, accessGroup: configuredAccessGroup)
    }

    private static func deleteRaw(account: String, accessGroup: String?) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(query as CFDictionary)
    }

    private static func readRaw(account: String, accessGroup: String?) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func writeRaw(_ data: Data, account: String, accessGroup: String?) -> OSStatus {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return errSecSuccess
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }
}

/// Cursor-aware inline spacing, capitalization, and language normalization helpers for VokelKeyboard.
enum KeyboardTextFormatter {
    /// Flattens paragraph breaks (`\n\n`) into clean single spaces for inline chat/keyboard preview & insertion.
    static func inline(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Prevents bogus same-language translation states such as `FR -> FR`.
    static func normalizedTranslationTarget(sourceCode: String, targetCode: String) -> String {
        let src = sourceCode.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = targetCode.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dst.isEmpty, dst != "off" else { return "off" }
        if src != "auto" && src == dst {
            return "off"
        }
        return dst
    }

    static func formatForInsertion(beforeCursor: String?, text: String) -> String {
        let cleaned = inline(text)
        guard !cleaned.isEmpty else { return "" }

        guard let before = beforeCursor, !before.isEmpty else {
            return capitalizeLeadingLetter(cleaned)
        }

        // Empty prefix or fresh line after newline -> start capitalized with no leading space.
        let lineTail = before.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if lineTail.trimmingCharacters(in: .whitespaces).isEmpty {
            return capitalizeLeadingLetter(cleaned)
        }

        // French/English elision apostrophe right before cursor (e.g. "j'", "l'", "d'") -> attach without space.
        if let last = before.last, last == "'" || last == "’" {
            return cleaned
        }

        return Continuation.join(before, cleaned)
    }

    private static func capitalizeLeadingLetter(_ text: String) -> String {
        guard let idx = text.firstIndex(where: \.isLetter) else { return text }
        let ch = text[idx]
        guard ch.isLowercase else { return text }
        var out = text
        out.replaceSubrange(idx...idx, with: String(ch).uppercased())
        return out
    }
}

/// Constant-time token comparison to protect the local 127.0.0.1 keyboard bridge against unauthorized local requests.
enum KeyboardBridgeAuth {
    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    static func matches(expected: String, provided: String?) -> Bool {
        guard let provided, !expected.isEmpty else { return false }
        let a = Array(expected.utf8)
        let b = Array(provided.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}
