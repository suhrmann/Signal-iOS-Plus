//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import Foundation

/// Matches a name Siri heard ("Max") against chat names, and decides what Siri
/// does with the result: send, confirm, offer a list or ask again.
///
/// Pure logic without database or Intents types, so it is unit-testable.
public enum SiriRecipientMatcher {

    // MARK: - Matching

    /// How well a chat name matches what Siri heard. Higher is better.
    public enum Quality: Int, Comparable, Sendable {
        /// Every spoken word is within one typo of a word of the name
        /// ("Maks" → "Max Mustermann"). Siri sometimes mishears names.
        case fuzzy = 1
        /// Every spoken word starts a word of the name ("Max" → "Max Mustermann").
        case wordPrefix = 2
        /// The whole name, ignoring case and diacritics ("max mustermann").
        case exact = 3

        public static func < (lhs: Quality, rhs: Quality) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Match<ID: Hashable>: Equatable {
        public let id: ID
        public let quality: Quality
    }

    /// Words shorter than this are never matched fuzzily: "Al" vs "Ali" is a
    /// different person more often than a typo.
    private static let minimumFuzzyWordLength = 4

    public static func normalize(_ string: String) -> String {
        string
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(.whitespaces).inverted)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Quality of the best match between any of the spoken `queries` and any of
    /// the chat's `names`, or `nil` if none matches.
    public static func quality(queries: [String], names: [String]) -> Quality? {
        var best: Quality?
        for query in queries {
            let query = normalize(query)
            guard !query.isEmpty else { continue }
            for name in names {
                guard let match = quality(normalizedQuery: query, normalizedName: normalize(name)) else { continue }
                if match == .exact { return .exact }
                best = max(best ?? match, match)
            }
        }
        return best
    }

    private static func quality(normalizedQuery query: String, normalizedName name: String) -> Quality? {
        guard !name.isEmpty else { return nil }
        if query == name {
            return .exact
        }
        let queryWords = query.split(separator: " ")
        let nameWords = name.split(separator: " ")
        if queryWords.allSatisfy({ word in nameWords.contains { $0.hasPrefix(word) } }) {
            return .wordPrefix
        }
        let fuzzy = queryWords.allSatisfy { word in
            nameWords.contains { $0.hasPrefix(word) || isWithinOneEdit(String(word), of: String($0)) }
        }
        return fuzzy ? .fuzzy : nil
    }

    /// `word` is within one edit (insert, delete, substitute) of `name` or of
    /// one of its prefixes of about the same length ("Mustr" → "Mustermann").
    static func isWithinOneEdit(_ word: String, of name: String) -> Bool {
        let word = Array(word)
        guard word.count >= minimumFuzzyWordLength else { return false }
        let name = Array(name)
        for length in [word.count - 1, word.count, word.count + 1] where length > 0 && length <= name.count {
            if editDistance(word, Array(name[..<length]), limit: 1) <= 1 {
                return true
            }
        }
        return false
    }

    /// Levenshtein distance, giving up (returning `limit + 1`) once it exceeds `limit`.
    private static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            var rowMinimum = i
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = min(previous[j] + 1, current[j - 1] + 1, substitution)
                rowMinimum = min(rowMinimum, current[j])
            }
            if rowMinimum > limit { return limit + 1 }
            previous = current
        }
        return previous[b.count]
    }

    /// The best-matching candidates. Candidates must come most recent chat
    /// first; that order is kept among equally good matches. Only the best
    /// quality tier is returned: one exact "Max" beats any number of "Max …".
    public static func bestMatches<ID: Hashable>(
        queries: [String],
        candidates: [(id: ID, names: [String])],
    ) -> [Match<ID>] {
        var matches = [Match<ID>]()
        var seen = Set<ID>()
        for candidate in candidates where !seen.contains(candidate.id) {
            if let quality = quality(queries: queries, names: candidate.names) {
                matches.append(Match(id: candidate.id, quality: quality))
                seen.insert(candidate.id)
            }
        }
        guard let best = matches.map(\.quality).max() else { return [] }
        return matches.filter { $0.quality == best }
    }

    // MARK: - Deciding

    /// What Siri should do when a name fits several chats.
    public enum AmbiguityPolicy: String, CaseIterable, Sendable {
        /// Siri lists the matching chats and asks which one.
        case askWhichOne
        /// Siri suggests the most recent chat and asks for a yes/no.
        case confirmMostRecent
        /// Siri uses the most recent chat without asking.
        case useMostRecent

        public static let `default`: AmbiguityPolicy = .confirmMostRecent
    }

    public enum Decision<ID: Hashable>: Equatable {
        /// Use this chat.
        case resolved(ID)
        /// Ask "<name>, right?".
        case confirm(ID)
        /// Offer a list to choose from.
        case choose([ID])
        /// Ask for the recipient again.
        case askAgain
        /// Give up: no chat fits.
        case notFound
    }

    /// Siri reads the list aloud; more than a handful helps nobody.
    public static let maxChoices = 5

    /// - Parameters:
    ///   - matches: Result of `bestMatches`, most recent chat first.
    ///   - declined: Chats the user already said "no" to for this name.
    ///   - alreadyAskedAgain: The user was already asked again for this name
    ///     and repeated it; asking a third time would loop.
    public static func decide<ID: Hashable>(
        matches: [Match<ID>],
        policy: AmbiguityPolicy,
        declined: Set<ID> = [],
        alreadyAskedAgain: Bool = false,
    ) -> Decision<ID> {
        let remaining = matches.filter { !declined.contains($0.id) }
        guard let first = remaining.first else {
            return alreadyAskedAgain ? .notFound : .askAgain
        }

        // After a "no", never guess again: list what is left.
        if !declined.isEmpty {
            return remaining.count == 1 ? .confirm(first.id) : .choose(Array(remaining.prefix(maxChoices).map(\.id)))
        }

        if remaining.count == 1 {
            // A misheard name might be someone else entirely: check first.
            return first.quality == .fuzzy ? .confirm(first.id) : .resolved(first.id)
        }

        switch policy {
        case .askWhichOne:
            return .choose(Array(remaining.prefix(maxChoices).map(\.id)))
        case .confirmMostRecent:
            return .confirm(first.id)
        case .useMostRecent:
            return first.quality == .fuzzy ? .confirm(first.id) : .resolved(first.id)
        }
    }
}

// MARK: - Dialog state

/// Remembers, for a short while, what Siri was told for a spoken name, so a
/// repeated resolve for the same name can be read as the user's "no".
///
/// SiriKit does not report a declined confirmation. It resolves the recipient
/// again; when the user said "yes", the value carries our own
/// `customIdentifier` and is handled before any name lookup, so a repeat of
/// the same bare name within `timeout` means "not that one".
///
/// Lives in memory: the extension process stays alive for a Siri dialog. If
/// iOS ends it in between, the worst case is the same question again.
public final class SiriRecipientDialogState: @unchecked Sendable {

    public static let shared = SiriRecipientDialogState()

    private struct Entry {
        var declined: Set<String> = []
        var pendingConfirmation: String?
        var askedAgain = false
        var updated: Date
    }

    private let lock = NSLock()
    private var entries = [String: Entry]()
    private let timeout: TimeInterval
    private let now: () -> Date

    public init(timeout: TimeInterval = 120, now: @escaping () -> Date = Date.init) {
        self.timeout = timeout
        self.now = now
    }

    private static func key(_ query: String) -> String {
        SiriRecipientMatcher.normalize(query)
    }

    /// Chats declined and whether we already asked again for this name. A
    /// pending confirmation for this name counts as declined from now on.
    public func priorAnswers(for query: String) -> (declined: Set<String>, alreadyAskedAgain: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(query)
        guard var entry = entries[key], now().timeIntervalSince(entry.updated) < timeout else {
            entries[key] = nil
            return ([], false)
        }
        if let pending = entry.pendingConfirmation {
            entry.declined.insert(pending)
            entry.pendingConfirmation = nil
            entries[key] = entry
        }
        return (entry.declined, entry.askedAgain)
    }

    public func record(_ decision: SiriRecipientMatcher.Decision<String>, for query: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(query)
        let date = now()
        var entry = entries[key].flatMap { date.timeIntervalSince($0.updated) < timeout ? $0 : nil } ?? Entry(updated: date)
        entry.updated = date
        switch decision {
        case .confirm(let id):
            entry.pendingConfirmation = id
        case .askAgain:
            entry.askedAgain = true
        case .resolved, .notFound:
            entries[key] = nil
            return
        case .choose:
            break
        }
        entries[key] = entry
    }

    /// The user picked or confirmed a chat: the dialog is settled. Siri then
    /// hands back the chosen chat, not the spoken name, so forget everything.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }
}

// MARK: - Preference

/// Siri preferences shared by the app and the SignalSiri extension (App Group defaults).
public enum SiriPreferences {

    private static let ambiguityPolicyKey = "SiriPreferences.ambiguityPolicy"

    private static var defaults: UserDefaults {
        CurrentAppContext().appUserDefaults()
    }

    public static var ambiguityPolicy: SiriRecipientMatcher.AmbiguityPolicy {
        get {
            defaults.string(forKey: ambiguityPolicyKey).flatMap(SiriRecipientMatcher.AmbiguityPolicy.init(rawValue:))
                ?? .default
        }
        set {
            defaults.set(newValue.rawValue, forKey: ambiguityPolicyKey)
        }
    }
}
