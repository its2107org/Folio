import Foundation
import Security

/// The Claude key. Folio keeps its own copy in iCloud Keychain (so the iPad gets it too), and can borrow
/// the one already saved in the wine app on this phone, so there's nothing to paste.
enum KeyStore {
    private static let service = "folio.claude"
    private static let account = "api-key"
    private static var group: String? { Bundle.main.object(forInfoDictionaryKey: "FolioKeychainGroup") as? String }
    private static var decantGroup: String? { Bundle.main.object(forInfoDictionaryKey: "FolioDecantGroup") as? String }

    static var claudeKey: String? {
        if let own = read(service: service, group: group, synchronizable: true), !own.isEmpty { return own }
        return nil
    }

    static var hasKey: Bool { claudeKey != nil }

    /// Copy the wine app's key into Folio's own (once, when you tap the button in Settings).
    static func borrowWineAppKey() {
        guard let borrowed = read(service: "decant.claude", group: decantGroup, synchronizable: false), !borrowed.isEmpty else { return }
        useWineAppKey = true
        save(borrowed)
    }

    /// Whether the key in use was borrowed from the wine app (for the label in Settings).
    static var useWineAppKey: Bool {
        get { UserDefaults.standard.bool(forKey: "useWineAppKey") }
        set { UserDefaults.standard.set(newValue, forKey: "useWineAppKey") }
    }

    /// Is there a key in the wine app on this phone that could be borrowed?
    static var wineAppHasKey: Bool {
        guard let k = read(service: "decant.claude", group: decantGroup, synchronizable: false) else { return false }
        return !k.isEmpty
    }

    static var keyCameFromWineApp: Bool {
        guard useWineAppKey, let own = read(service: service, group: group, synchronizable: true) else { return false }
        return own == read(service: "decant.claude", group: decantGroup, synchronizable: false)
    }

    static func save(_ key: String?) {
        var query = base(service: service, group: group, synchronizable: true)
        SecItemDelete(query as CFDictionary)
        guard let key, !key.isEmpty else { return }
        query[kSecValueData as String] = Data(key.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        var status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess {
            // Unsigned test builds have no shared group; fall back to the app's own keychain.
            query[kSecAttrAccessGroup as String] = nil
            status = SecItemAdd(query as CFDictionary, nil)
        }
    }

    private static func read(service: String, group: String?, synchronizable: Bool) -> String? {
        for useGroup in [true, false] {
            var query = base(service: service, group: useGroup ? group : nil, synchronizable: synchronizable)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
               let s = String(data: data, encoding: .utf8) {
                return s.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func base(service: String, group: String?, synchronizable: Bool) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kSecAttrSynchronizableAny
        ]
        if let group, !group.contains("$(") { q[kSecAttrAccessGroup as String] = group }
        return q
    }
}
