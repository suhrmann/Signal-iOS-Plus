//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Intents
import SignalServiceKit

/// Status and debug information for the Siri / CarPlay integration.
///
/// The event log is a small ring buffer in `UserDefaults`, because Siri
/// launches the app in the background and the console is often not attached.
/// It never stores message content or names, only what happened.
enum SiriDiagnostics {

    // MARK: - Event log

    private static let eventsKey = "SiriDiagnostics.events"
    private static let maxEvents = 100
    private static let lock = NSLock()

    /// Logs to the console and appends to the in-app event log.
    static func log(_ message: String) {
        Logger.info("Siri: \(message)")
        let entry = "\(timestampFormatter.string(from: Date()))  \(message)"
        lock.lock()
        defer { lock.unlock() }
        var events = UserDefaults.standard.stringArray(forKey: eventsKey) ?? []
        events.append(entry)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        UserDefaults.standard.set(events, forKey: eventsKey)
    }

    /// Newest first.
    static var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return (UserDefaults.standard.stringArray(forKey: eventsKey) ?? []).reversed()
    }

    static func clearEvents() {
        lock.lock()
        defer { lock.unlock() }
        UserDefaults.standard.removeObject(forKey: eventsKey)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "dd.MM. HH:mm:ss"
        return formatter
    }()

    // MARK: - Siri authorization

    static var authorizationStatus: INSiriAuthorizationStatus {
        INPreferences.siriAuthorizationStatus()
    }

    static func displayName(for status: INSiriAuthorizationStatus) -> String {
        switch status {
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .restricted: "Restricted"
        case .notDetermined: "Not asked yet"
        @unknown default: "Unknown (\(status.rawValue))"
        }
    }

    // MARK: - Info.plist

    static var supportedIntents: [String] {
        Bundle.main.object(forInfoDictionaryKey: "INIntentsSupported") as? [String] ?? []
    }

    /// Display name, spoken name and alternative names Siri listens for.
    static var siriAppNames: [String] {
        var names = [String]()
        if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String {
            names.append(name)
        }
        if let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleSpokenName") as? String {
            names.append(name)
        }
        let alternatives = Bundle.main.object(forInfoDictionaryKey: "INAlternativeAppNames") as? [[String: Any]] ?? []
        names += alternatives.compactMap { $0["INAlternativeAppName"] as? String }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    // MARK: - Provisioning profile

    struct ProvisioningInfo {
        let name: String
        let teamName: String
        let expirationDate: Date?
        let entitlements: [String: Any]

        func hasEntitlement(_ key: String) -> Bool {
            switch entitlements[key] {
            case let value as Bool: value
            case let value as [Any]: !value.isEmpty
            case let value as String: !value.isEmpty
            case .some: true
            case .none: false
            }
        }
    }

    static let siriEntitlement = "com.apple.developer.siri"
    static let carPlayCommunicationEntitlement = "com.apple.developer.carplay-communication"

    /// Parsed from `embedded.mobileprovision`. `nil` in the simulator and for
    /// builds without a profile.
    static let provisioningInfo: ProvisioningInfo? = {
        guard
            let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            let data = try? Data(contentsOf: url),
            let start = data.range(of: Data("<?xml".utf8)),
            let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
            let plist = try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound),
                format: nil,
            ) as? [String: Any]
        else {
            return nil
        }
        return ProvisioningInfo(
            name: plist["Name"] as? String ?? "?",
            teamName: plist["TeamName"] as? String ?? "?",
            expirationDate: plist["ExpirationDate"] as? Date,
            entitlements: plist["Entitlements"] as? [String: Any] ?? [:],
        )
    }()

    /// `true`/`false` from the profile, `nil` if there is no profile to check.
    static func profileHasEntitlement(_ key: String) -> Bool? {
        provisioningInfo.map { $0.hasEntitlement(key) }
    }
}
