import Foundation
import Security

enum KeyboardBridgeStatus: String, Codable, Equatable, Sendable {
    case armed
    case recording
    case transcribing
}

struct KeyboardBridgeState: Codable, Equatable, Sendable {
    let status: KeyboardBridgeStatus
    let liveText: String
    let finalText: String?
    let finalSequence: UInt64
    let levels: [Float]
    let detectedLanguage: String?
    let languageCode: String
    let translationTargetCode: String
    let remainingStandbySeconds: Int
    let errorMessage: String?
}

struct KeyboardStartRequest: Codable, Equatable, Sendable {
    let beforeCursor: String?
    let languageCode: String?
    let translationTargetCode: String?
}

struct KeyboardConfigRequest: Codable, Equatable, Sendable {
    let languageCode: String?
    let translationTargetCode: String?
}

struct KeyboardSharedSnapshot: Codable, Equatable, Sendable {
    var port: UInt16
    var token: String
    var armedUntilEpoch: Double
    var languageCode: String
    var translationTargetCode: String
    var lastText: String
    var lastTextUpdatedAt: Double

    static let empty = KeyboardSharedSnapshot(
        port: 0,
        token: "",
        armedUntilEpoch: 0,
        languageCode: "auto",
        translationTargetCode: "off",
        lastText: "",
        lastTextUpdatedAt: 0
    )

    var isLikelyArmed: Bool {
        port > 0 && !token.isEmpty && armedUntilEpoch > Date().timeIntervalSince1970
    }
}

/// Shared Keychain IPC store between Vokel and VokelKeyboard.
/// Works on both paid and free Personal Apple Developer Teams via the team's wildcard keychain-access-groups
/// (`$(AppIdentifierPrefix)ca.gth.vokel.shared`), requiring zero App Groups entitlement.
enum VokelSharedKeychain {
    private static let service = "ca.gth.vokel.keyboard.bridge"
    private static let account = "snapshot"

    private static var configuredAccessGroup: String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "VokelKeychainAccessGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else { return nil }
        return trimmed
    }

    static func load() -> KeyboardSharedSnapshot {
        if let group = configuredAccessGroup, let data = readRaw(accessGroup: group),
           let decoded = try? JSONDecoder().decode(KeyboardSharedSnapshot.self, from: data) {
            return decoded
        }
        if let data = readRaw(accessGroup: nil),
           let decoded = try? JSONDecoder().decode(KeyboardSharedSnapshot.self, from: data) {
            return decoded
        }
        return .empty
    }

    @discardableResult
    static func save(_ snapshot: KeyboardSharedSnapshot) -> Bool {
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        if let group = configuredAccessGroup, writeRaw(data, accessGroup: group) {
            return true
        }
        return writeRaw(data, accessGroup: nil)
    }

    static func update(_ mutate: (inout KeyboardSharedSnapshot) -> Void) {
        var current = load()
        mutate(&current)
        _ = save(current)
    }

    private static func readRaw(accessGroup: String?) -> Data? {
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

    private static func writeRaw(_ data: Data, accessGroup: String?) -> Bool {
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
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }
}

/// Cursor-aware spacing and capitalization formatter for inserting dictated text into any third-party app field.
enum KeyboardTextFormatter {
    static func formatForInsertion(beforeCursor: String?, text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        guard let before = beforeCursor, !before.isEmpty else {
            return capitalizeLeadingLetter(trimmed)
        }

        // Empty prefix or fresh line after newline -> start capitalized with no leading space.
        let lineTail = before.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last.map(String.init) ?? ""
        if lineTail.trimmingCharacters(in: .whitespaces).isEmpty {
            return capitalizeLeadingLetter(trimmed)
        }

        // French/English elision apostrophe right before cursor (e.g. "j'", "l'", "d'") -> attach without space.
        if let last = before.last, last == "'" || last == "’" {
            return trimmed
        }

        return Continuation.join(before, trimmed)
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
