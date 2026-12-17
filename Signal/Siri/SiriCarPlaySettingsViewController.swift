//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Intents
import SignalServiceKit
import SignalUI
import UIKit

/// Settings → Siri & CarPlay.
///
/// Strings live in the fork's own table `SignalPlus.strings`, so Signal's
/// translation updates never conflict with them. Languages without a
/// translation fall back to the English `value`.
final class SiriCarPlaySettingsViewController: OWSTableViewController2 {

    static var title: String {
        localized("SIRI_CARPLAY_TITLE", "Siri & CarPlay")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Self.title
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(didBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )
        updateTableContents()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateTableContents()
    }

    /// Refresh after returning from the iOS Settings app.
    @objc
    private func didBecomeActive() {
        updateTableContents()
    }

    private func updateTableContents() {
        let contents = OWSTableContents()
        contents.add(buildSiriSection())
        contents.add(buildUnclearNamesSection())
        contents.add(buildReadingSection())
        contents.add(buildCarPlaySection())
        self.contents = contents
    }

    // MARK: - Sections

    private func buildSiriSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "Siri"

        let status = SiriDiagnostics.authorizationStatus
        section.add(.label(
            withText: Self.localized("SIRI_ACCESS", "Siri Access"),
            accessoryText: Self.displayName(for: status),
            accessoryType: .none,
        ))

        switch status {
        case .notDetermined:
            section.add(.actionItem(withText: Self.localized("SIRI_ALLOW_ACCESS", "Allow Siri Access")) { [weak self] in
                INPreferences.requestSiriAuthorization { newStatus in
                    SiriDiagnostics.log("authorization requested from settings: \(newStatus.rawValue)")
                    DispatchQueue.main.async { self?.updateTableContents() }
                }
            })
        case .denied, .restricted:
            section.add(.actionItem(withText: Self.localized("SIRI_OPEN_IOS_SETTINGS", "Open iOS Settings")) {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            })
        case .authorized:
            break
        @unknown default:
            break
        }

        // "Signal+" can't be spoken; show the names Siri actually hears.
        let names = SiriDiagnostics.siriAppNames.filter { !$0.contains("+") }
        let appName = names.first(where: { $0.contains(" ") }) ?? names.first ?? "Signal Plus"
        let commands = [
            Self.format("SIRI_COMMAND_READ", "“Read my new messages in %@”", appName),
            Self.format("SIRI_COMMAND_SEND", "“Send a message to <Name> with %@: …”", appName),
            Self.localized("SIRI_COMMAND_REPLY", "“Reply” right after Siri has read a message"),
        ]
        section.footerTitle = [
            Self.format("SIRI_FOOTER_NAMES", "Siri listens for: %@.", names.joined(separator: ", ")),
            Self.localized("SIRI_FOOTER_EXAMPLES", "For example:"),
            commands.map { "• \($0)" }.joined(separator: "\n"),
            Self.localized(
                "SIRI_FOOTER_EXISTING_CHATS",
                "Siri only finds people and groups you already have a chat with.",
            ),
        ].joined(separator: "\n")
        return section
    }

    private func buildUnclearNamesSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = Self.localized("SIRI_UNCLEAR_NAMES_HEADER", "When a Name Fits Several Chats")

        let current = SiriPreferences.ambiguityPolicy
        for policy in SiriRecipientMatcher.AmbiguityPolicy.allCases {
            section.add(OWSTableItem(
                text: Self.displayName(for: policy),
                actionBlock: { [weak self] in
                    SiriPreferences.ambiguityPolicy = policy
                    SiriDiagnostics.log("unclear names policy set to \(policy.rawValue)")
                    self?.updateTableContents()
                },
                accessoryType: policy == current ? .checkmark : .none,
            ))
        }

        section.footerTitle = Self.localized(
            "SIRI_UNCLEAR_NAMES_FOOTER",
            "For example “Max” when you have chats with Max Mustermann and Max Müller. "
                + "“Most recent” is the chat with the latest message. If you say no, Siri lists the other chats. "
                + "Siri always checks back when it may have misheard a name.",
        )
        return section
    }

    private func buildReadingSection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = Self.localized("SIRI_READING_HEADER", "Reading Aloud")

        let previewType = SSKEnvironment.shared.databaseStorageRef.read { tx in
            DependenciesBridge.shared.notificationPreferencesManager.previewType(tx: tx)
        }
        section.add(.disclosureItem(
            withText: Self.localized("SIRI_READING_NOTIFICATION_CONTENT", "Notification Content"),
            accessoryText: previewType.displayName,
        ) { [weak self] in
            self?.navigationController?.pushViewController(NotificationSettingsViewController(), animated: true)
        })
        section.footerTitle = Self.localized(
            "SIRI_READING_FOOTER",
            "Siri follows this setting: it reads sender and message only when notifications show them. "
                + "Signal's screen lock does not apply to Siri; your iPhone's lock does.",
        )
        return section
    }

    private func buildCarPlaySection() -> OWSTableSection {
        let section = OWSTableSection()
        section.headerTitle = "CarPlay"

        let accessoryText: String
        switch SiriDiagnostics.profileHasEntitlement(SiriDiagnostics.carPlayCommunicationEntitlement) {
        case .some(true): accessoryText = Self.localized("CARPLAY_ENTITLEMENT_GRANTED", "Granted")
        case .some(false): accessoryText = Self.localized("CARPLAY_ENTITLEMENT_NOT_GRANTED", "Not Granted")
        case .none: accessoryText = Self.localized("SIRI_CARPLAY_UNKNOWN", "Unknown")
        }
        section.add(.label(
            withText: Self.localized("CARPLAY_ENTITLEMENT", "CarPlay Entitlement"),
            accessoryText: accessoryText,
            accessoryType: .none,
        ))

        section.footerTitle = Self.localized(
            "CARPLAY_FOOTER",
            "In the car, Signal+ works through Siri. Showing Signal+ in CarPlay requires the "
                + "CarPlay Communication entitlement, which Apple grants on request.\n"
                + "New messages are not announced automatically: this build receives no push notifications, "
                + "so Siri fetches new messages when you ask.",
        )
        return section
    }

    // MARK: - Strings

    private static func displayName(for status: INSiriAuthorizationStatus) -> String {
        switch status {
        case .authorized: localized("SIRI_STATUS_ALLOWED", "Allowed")
        case .denied: localized("SIRI_STATUS_DENIED", "Denied")
        case .restricted: localized("SIRI_STATUS_RESTRICTED", "Restricted")
        case .notDetermined: localized("SIRI_STATUS_NOT_DETERMINED", "Not Asked Yet")
        @unknown default: localized("SIRI_CARPLAY_UNKNOWN", "Unknown")
        }
    }

    private static func displayName(for policy: SiriRecipientMatcher.AmbiguityPolicy) -> String {
        switch policy {
        case .askWhichOne: localized("SIRI_UNCLEAR_NAMES_ASK", "Ask Which Chat")
        case .confirmMostRecent: localized("SIRI_UNCLEAR_NAMES_CONFIRM_RECENT", "Suggest Most Recent Chat")
        case .useMostRecent: localized("SIRI_UNCLEAR_NAMES_USE_RECENT", "Use Most Recent Chat")
        }
    }

    private static func localized(_ key: String, _ english: String) -> String {
        OWSLocalizedString(
            "SIGNALPLUS_" + key,
            tableName: "SignalPlus",
            value: english,
            comment: "Signal+ fork: Siri & CarPlay settings.",
        )
    }

    private static func format(_ key: String, _ english: String, _ argument: String) -> String {
        String.nonPluralLocalizedStringWithFormat(localized(key, english), argument)
    }
}
