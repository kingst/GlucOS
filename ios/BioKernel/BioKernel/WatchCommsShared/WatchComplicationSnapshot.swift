//
//  WatchComplicationSnapshot.swift
//  BioKernel
//
//  What the glucose complication on the watch face shows, and where the watch
//  app leaves it for the widget extension to read
//  (dev/backlog/direct-g7-watch.md sections 4.6 and 9). The two are separate
//  processes with separate containers, so the hand-off is one small keychain
//  item in an access group they share.
//
//  A keychain group and not an app group, because a keychain group needs
//  nothing registered with Apple: every provisioning profile the team has
//  already allows `<team>.*`, the wildcard one the widget extension signs
//  with included. An app group has to be registered and attached to both app
//  identifiers, and the registration is what failed.
//
//  Compiled into the watch app, which writes it, and the widget extension,
//  which reads it; and into the phone only so its unit tests cover the rules.
//

import Foundation
import Security

struct WatchComplicationSnapshot: Codable, Equatable {
    /// The reading the watch app's glucose page was showing.
    let reading: StateGlucoseReadings
    /// Whose it is: the watch's own session with the sensor, or the phone's.
    let source: WatchGlucoseSource

    /// Past this age the complication shows no number. An old value on a
    /// watch face reads as a current one, and nothing redraws it if the app
    /// has stopped: three missed readings is where it stops being shown.
    static let staleAfter: TimeInterval = 15 * 60

    func isStale(at date: Date) -> Bool {
        return date.timeIntervalSince(reading.at) >= Self.staleAfter
    }

    /// The moments the complication changes without a new reading: now, and
    /// when the reading goes stale. The timeline is one entry per date.
    static func timelineDates(for snapshot: WatchComplicationSnapshot?, now: Date) -> [Date] {
        guard let snapshot, !snapshot.isStale(at: now) else { return [now] }
        return [now, snapshot.reading.at.addingTimeInterval(staleAfter)]
    }
}

enum WatchComplicationStore {
    static let widgetKind = "GlucoseComplication"

    /// The Info.plist key under which the watch app and the widget extension
    /// each name the keychain access group they share. The value is written
    /// there as `$(AppIdentifierPrefix)…` so the build fills in the team, and
    /// the same string is in both targets' `keychain-access-groups`
    /// entitlement.
    static let accessGroupInfoKey = "ComplicationKeychainGroup"
    private static let service = "com.getgrowthmetrics.BioKernel.watchkitapp.complication"
    private static let account = "snapshot"

    /// nil in a target that does not name the group (the phone), which makes
    /// every save a no-op and every load come back empty.
    static var accessGroup: String? {
        let group = Bundle.main.object(forInfoDictionaryKey: accessGroupInfoKey) as? String
        return group?.isEmpty == false ? group : nil
    }

    /// The one keychain item the snapshot lives in. Named with its access
    /// group, so it never lands in the watch app's own group by default, and
    /// the app's own items never land in the shared one.
    private static func item(in accessGroup: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    static func load() -> WatchComplicationSnapshot? {
        guard let accessGroup else { return nil }
        var query = item(in: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(WatchComplicationSnapshot.self, from: data)
    }

    /// nil clears it. Returns whether the keychain now says what was asked.
    @discardableResult
    static func save(_ snapshot: WatchComplicationSnapshot?) -> Bool {
        guard let accessGroup else { return false }
        let item = item(in: accessGroup)
        guard let snapshot else {
            let status = SecItemDelete(item as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(snapshot) else { return false }

        let updated = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return true }
        guard updated == errSecItemNotFound else { return false }

        var newItem = item
        newItem[kSecValueData as String] = data
        // Readable with the watch locked on the charger, where the face still
        // draws; and never copied to another device, like every reading the
        // watch takes itself.
        newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(newItem as CFDictionary, nil) == errSecSuccess
    }
}
