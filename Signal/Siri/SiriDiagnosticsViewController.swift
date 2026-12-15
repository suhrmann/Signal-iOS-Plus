//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI
import UIKit

/// Settings → Internal → Siri & CarPlay. Debug information for the fork's
/// Siri integration. Tap any row to copy it.
final class SiriDiagnosticsViewController: OWSTableViewController2 {

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Siri & CarPlay"
        updateTableContents()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateTableContents()
    }

    private func updateTableContents() {
        let contents = OWSTableContents()

        let status = SiriDiagnostics.authorizationStatus
        let statusSection = OWSTableSection(title: "Status")
        statusSection.add(.copyableItem(
            label: "Siri authorization",
            value: "\(SiriDiagnostics.displayName(for: status)) (\(status.rawValue))",
        ))
        statusSection.add(.copyableItem(label: "Registered", value: SiriMessagingStore.isRegistered() ? "Yes" : "No"))
        statusSection.add(.copyableItem(label: "SignalSiri extension", value: SiriDiagnostics.isSiriExtensionEmbedded ? "Embedded" : "Missing"))
        statusSection.add(.copyableItem(
            label: "Supported intents",
            value: SiriDiagnostics.supportedIntents.joined(separator: ", ").nilIfEmpty ?? "none",
        ))
        statusSection.add(.copyableItem(label: "Siri app names", value: SiriDiagnostics.siriAppNames.joined(separator: ", ")))
        statusSection.add(.copyableItem(label: "Bundle ID", value: Bundle.main.bundleIdentifier))
        contents.add(statusSection)

        let profileSection = OWSTableSection(title: "Provisioning profile")
        if let profile = SiriDiagnostics.provisioningInfo {
            profileSection.add(.copyableItem(label: "Name", value: profile.name))
            profileSection.add(.copyableItem(label: "Team", value: profile.teamName))
            profileSection.add(.copyableItem(label: "Expires", value: profile.expirationDate.map { "\($0)" } ?? "?"))
            for key in [
                SiriDiagnostics.siriEntitlement,
                SiriDiagnostics.carPlayCommunicationEntitlement,
                "aps-environment",
                "com.apple.developer.usernotifications.communication",
                "com.apple.security.application-groups",
            ] {
                profileSection.add(.copyableItem(
                    label: key.replacingOccurrences(of: "com.apple.developer.", with: ""),
                    value: profile.hasEntitlement(key) ? "Yes" : "No",
                ))
            }
        } else {
            profileSection.add(.label(withText: "No embedded profile (simulator?)", accessoryType: .none))
        }
        contents.add(profileSection)

        let events = SiriDiagnostics.events
        let logSection = OWSTableSection(title: "Event log (\(events.count), newest first)")
        if events.isEmpty {
            logSection.add(.label(withText: "No Siri events yet", accessoryType: .none))
        } else {
            logSection.add(.actionItem(withText: "Copy log") {
                UIPasteboard.general.string = SiriDiagnostics.events.joined(separator: "\n")
            })
            for event in events {
                logSection.add(.copyableItem(label: event, value: nil))
            }
            logSection.add(.actionItem(withText: "Clear log", textColor: .Signal.red) { [weak self] in
                SiriDiagnostics.clearEvents()
                self?.updateTableContents()
            })
        }
        logSection.footerTitle = "Entries are written when Siri calls Signal+, even while the app runs in the background. No message content or names are stored."
        contents.add(logSection)

        self.contents = contents
    }
}
