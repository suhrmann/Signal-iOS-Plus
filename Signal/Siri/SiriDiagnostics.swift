//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation
import Intents
import SignalServiceKit

/// Status and debug information for the Siri / CarPlay integration.
///
/// Siri requests are handled by the SignalSiri extension, whose console is
/// rarely attached; its events go to `SiriEventLog`, shared via the App Group.
enum SiriDiagnostics {

    // MARK: - Event log

    /// Logs to the console and to the event log shared with the SignalSiri extension.
    static func log(_ message: String) {
        SiriEventLog.log(message)
    }

    /// Newest first; includes events from the SignalSiri extension.
    static var events: [String] { SiriEventLog.events }

    static func clearEvents() {
        SiriEventLog.clear()
    }

    // MARK: - Siri authorization

    static var authorizationStatus: INSiriAuthorizationStatus {
        INPreferences.siriAuthorizationStatus()
    }

    /// Asks for Siri access once. Must run while the app is in the foreground.
    @MainActor
    static func requestSiriAuthorizationIfNeeded() {
        guard INPreferences.siriAuthorizationStatus() == .notDetermined else {
            return
        }
        log("requesting authorization")
        INPreferences.requestSiriAuthorization { status in
            SiriDiagnostics.log("authorization prompt answered: \(status.rawValue)")
        }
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

    /// Intents declared by the embedded SignalSiri extension.
    static var supportedIntents: [String] {
        guard
            let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("SignalSiri.appex/Info.plist"),
            let plist = NSDictionary(contentsOf: url) as? [String: Any],
            let ext = plist["NSExtension"] as? [String: Any],
            let attributes = ext["NSExtensionAttributes"] as? [String: Any]
        else {
            return []
        }
        return attributes["IntentsSupported"] as? [String] ?? []
    }

    static var isSiriExtensionEmbedded: Bool {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("SignalSiri.appex") else { return false }
        return FileManager.default.fileExists(atPath: url.path)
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
