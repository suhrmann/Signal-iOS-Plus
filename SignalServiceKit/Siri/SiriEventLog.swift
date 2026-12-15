//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Small ring buffer of Siri events, shared between the app and the SignalSiri
/// extension through the App Group's user defaults. Shown under
/// Settings → Internal → Siri & CarPlay. Never stores message content or names.
public enum SiriEventLog {

    private static let key = "SiriEventLog.events"
    private static let maxEvents = 100
    private static let lock = NSLock()

    private static var defaults: UserDefaults {
        CurrentAppContext().appUserDefaults()
    }

    /// Logs to the console and appends to the shared event log.
    public static func log(_ message: String) {
        let process = CurrentAppContext().isMainApp ? "app" : "ext"
        Logger.info("Siri[\(process)]: \(message)")
        let entry = "\(timestampFormatter.string(from: Date())) [\(process)] \(message)"
        lock.lock()
        defer { lock.unlock() }
        var events = defaults.stringArray(forKey: key) ?? []
        events.append(entry)
        if events.count > maxEvents {
            events.removeFirst(events.count - maxEvents)
        }
        defaults.set(events, forKey: key)
    }

    /// Newest first.
    public static var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return (defaults.stringArray(forKey: key) ?? []).reversed()
    }

    public static func clear() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "dd.MM. HH:mm:ss"
        return formatter
    }()
}
