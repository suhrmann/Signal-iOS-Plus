//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Intents
import SignalServiceKit

// One environment per process, like `globalEnvironment` in the NSE: the app
// context, logging and database are set up once and reused across requests.
private let environment = SiriExtensionEnvironment()

/// Entry point of the SignalSiri Intents extension (NSExtensionPrincipalClass).
/// Siri, Announce Notifications and CarPlay send the messaging intents here.
final class IntentHandler: INExtension {

    override func handler(for intent: INIntent) -> Any {
        // Touch the environment first: it sets the app context that logging needs.
        let processEnvironment = environment
        SiriEventLog.log("handler requested for \(type(of: intent))")
        return SiriMessagingIntentHandler(prepare: { await processEnvironment.prepare() })
    }
}
