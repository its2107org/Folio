import Foundation
import Security
import SwiftUI

/// A small shared space the app and its widgets can both read, kept in the keychain group only Folio's parts can see.
enum SharedVault {
    static let accessGroup: String? = {
        let value = Bundle.main.object(forInfoDictionaryKey: "FolioKeychainGroup") as? String
        // In unsigned simulator builds the team prefix is missing; fall back to the app's own keychain.
        guard let value, !value.hasPrefix("."), !value.contains("$(") else { return nil }
        return value
    }()

    private static func baseQuery(service: String, account: String, useGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true
        ]
        if useGroup, let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    @discardableResult
    static func write(_ data: Data, service: String, account: String) -> Bool {
        for useGroup in [true, false] {
            // Replace in place, so a failed write leaves the earlier copy rather than nothing.
            let query = baseQuery(service: service, account: account, useGroup: useGroup)
            var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                status = SecItemAdd(add as CFDictionary, nil)
            }
            if status == errSecSuccess { return true }
            if status != errSecMissingEntitlement { return false }
        }
        return false
    }

    static func read(service: String, account: String) -> Data? {
        for useGroup in [true, false] {
            var query = baseQuery(service: service, account: account, useGroup: useGroup)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess { return result as? Data }
            if status != errSecMissingEntitlement { return nil }
        }
        return nil
    }
}

/// What the widgets show: the book you're reading and a few others.
struct WidgetBook: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var author: String
    var progress: Double
    var minutesLeft: Double?
    var chapterTitle: String?
    var minutesLeftInChapter: Double?
    var isAudio: Bool
    /// A small cover picture (JPEG), if the book has one.
    var cover: Data?
}

struct WidgetSnapshot: Codable, Equatable {
    var current: WidgetBook?
    var others: [WidgetBook] = []
    var minutesReadToday: Double = 0

    static let service = "folio.widget"
    static let account = "snapshot"

    static func load() -> WidgetSnapshot? {
        guard let data = SharedVault.read(service: service, account: account) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    static let sample = WidgetSnapshot(
        current: WidgetBook(id: "sample", title: "Middlemarch", author: "George Eliot", progress: 0.38, minutesLeft: 612,
                            chapterTitle: "Chapter XXI", minutesLeftInChapter: 14, isAudio: false, cover: nil),
        others: [
            WidgetBook(id: "s2", title: "The Odyssey", author: "Homer", progress: 0.72, minutesLeft: 140, isAudio: false),
            WidgetBook(id: "s3", title: "Meditations", author: "Marcus Aurelius", progress: 0.1, minutesLeft: 220, isAudio: false)
        ],
        minutesReadToday: 24)
}

/// Format helpers both the app and widgets use.
enum TimeText {
    static func short(_ minutes: Double) -> String {
        let m = Int(minutes.rounded())
        if m < 1 { return "<1 min" }
        if m < 60 { return "\(m) min" }
        let h = m / 60, rem = m % 60
        return rem == 0 ? "\(h) hr" : "\(h) hr \(rem) min"
    }
}

/// Colours for generated covers, picked from the title so each book keeps its own.
enum CoverPalette {
    static let pairs: [(UInt32, UInt32)] = [
        (0x1F3A5F, 0xE9DCC3), (0x5B2333, 0xF2E3D5), (0x2F4F3A, 0xEDE6D6), (0x3B3355, 0xE8E1F0),
        (0x7A4A21, 0xF6EBDD), (0x23395B, 0xD9E4F2), (0x4A3F35, 0xEFE7DA), (0x6B2D2D, 0xF4E4DE),
        (0x24423F, 0xDDEDE9), (0x2E2E2E, 0xEAE6DF)
    ]

    static func pair(for title: String) -> (UInt32, UInt32) {
        var h: UInt64 = 1469598103934665603
        for b in title.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return pairs[Int(h % UInt64(pairs.count))]
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}
