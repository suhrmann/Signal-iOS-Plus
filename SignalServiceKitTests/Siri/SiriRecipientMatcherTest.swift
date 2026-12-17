//
// Fork addition (not part of upstream Signal-iOS).
// SPDX-License-Identifier: AGPL-3.0-only
//

import XCTest
@testable import SignalServiceKit

final class SiriRecipientMatcherTest: XCTestCase {

    typealias Matcher = SiriRecipientMatcher

    // Most recent chat first, like the inbox.
    private let chats: [(id: String, names: [String])] = [
        ("mm", ["Max Mustermann"]),
        ("family", ["Familie"]),
        ("mueller", ["Max Müller"]),
        ("erika", ["Erika Mustermann"]),
        ("maxi", ["Maximilian Huber"]),
    ]

    private func ids(_ matches: [Matcher.Match<String>]) -> [String] {
        matches.map(\.id)
    }

    // MARK: - Matching

    func testExactNameWins() {
        let matches = Matcher.bestMatches(queries: ["max müller"], candidates: chats)
        XCTAssertEqual(ids(matches), ["mueller"])
        XCTAssertEqual(matches.first?.quality, .exact)
    }

    func testDiacriticsAndCaseAreIgnored() {
        XCTAssertEqual(ids(Matcher.bestMatches(queries: ["MAX MULLER"], candidates: chats)), ["mueller"])
    }

    func testFirstNameMatchesAllChatsInRecencyOrder() {
        let matches = Matcher.bestMatches(queries: ["Max"], candidates: chats)
        XCTAssertEqual(ids(matches), ["mm", "mueller", "maxi"])
        XCTAssertTrue(matches.allSatisfy { $0.quality == .wordPrefix })
    }

    func testEveryWordMustMatch() {
        XCTAssertEqual(ids(Matcher.bestMatches(queries: ["Max Must"], candidates: chats)), ["mm"])
        XCTAssertEqual(ids(Matcher.bestMatches(queries: ["Mustermann"], candidates: chats)), ["mm", "erika"])
    }

    func testMisheardNameMatchesFuzzily() {
        let matches = Matcher.bestMatches(queries: ["Erica Mustermann"], candidates: chats)
        XCTAssertEqual(ids(matches), ["erika"])
        XCTAssertEqual(matches.first?.quality, .fuzzy)
    }

    func testShortWordsAreNotMatchedFuzzily() {
        XCTAssertTrue(Matcher.bestMatches(queries: ["Mux"], candidates: chats).isEmpty)
        XCTAssertFalse(Matcher.isWithinOneEdit("Mux", of: "max"))
        XCTAssertTrue(Matcher.isWithinOneEdit("famlie", of: "familie"))
    }

    func testBestOfSeveralQueries() {
        // Siri's candidates: the spoken name plus a contact's full name.
        let matches = Matcher.bestMatches(queries: ["Max", "Max Müller"], candidates: chats)
        XCTAssertEqual(ids(matches), ["mueller"])
    }

    func testNoMatch() {
        XCTAssertTrue(Matcher.bestMatches(queries: ["Zoe"], candidates: chats).isEmpty)
        XCTAssertTrue(Matcher.bestMatches(queries: ["  "], candidates: chats).isEmpty)
    }

    // MARK: - Deciding

    private func matches(_ ids: [String], quality: Matcher.Quality = .wordPrefix) -> [Matcher.Match<String>] {
        ids.map { Matcher.Match(id: $0, quality: quality) }
    }

    func testSingleMatchIsUsed() {
        XCTAssertEqual(Matcher.decide(matches: matches(["mm"]), policy: .askWhichOne), .resolved("mm"))
    }

    func testSingleFuzzyMatchIsConfirmed() {
        XCTAssertEqual(Matcher.decide(matches: matches(["erika"], quality: .fuzzy), policy: .useMostRecent), .confirm("erika"))
    }

    func testPolicies() {
        let several = matches(["mm", "mueller", "maxi"])
        XCTAssertEqual(Matcher.decide(matches: several, policy: .askWhichOne), .choose(["mm", "mueller", "maxi"]))
        XCTAssertEqual(Matcher.decide(matches: several, policy: .confirmMostRecent), .confirm("mm"))
        XCTAssertEqual(Matcher.decide(matches: several, policy: .useMostRecent), .resolved("mm"))
        XCTAssertEqual(
            Matcher.decide(matches: matches(["mm", "mueller"], quality: .fuzzy), policy: .useMostRecent),
            .confirm("mm"),
        )
    }

    func testChoicesAreCapped() {
        let many = matches((1...9).map { "chat\($0)" })
        XCTAssertEqual(Matcher.decide(matches: many, policy: .askWhichOne), .choose((1...5).map { "chat\($0)" }))
    }

    func testAfterDeclineTheRestIsListed() {
        let several = matches(["mm", "mueller", "maxi"])
        XCTAssertEqual(
            Matcher.decide(matches: several, policy: .confirmMostRecent, declined: ["mm"]),
            .choose(["mueller", "maxi"]),
        )
        XCTAssertEqual(
            Matcher.decide(matches: several, policy: .useMostRecent, declined: ["mm", "mueller"]),
            .confirm("maxi"),
        )
        XCTAssertEqual(
            Matcher.decide(matches: several, policy: .confirmMostRecent, declined: ["mm", "mueller", "maxi"]),
            .askAgain,
        )
    }

    func testNoMatchAsksAgainOnce() {
        XCTAssertEqual(Matcher.decide(matches: [Matcher.Match<String>](), policy: .askWhichOne), .askAgain)
        XCTAssertEqual(
            Matcher.decide(matches: [Matcher.Match<String>](), policy: .askWhichOne, alreadyAskedAgain: true),
            .notFound,
        )
    }

    // MARK: - Dialog state

    func testRepeatedNameAfterConfirmationCountsAsNo() {
        let state = SiriRecipientDialogState()
        XCTAssertEqual(state.priorAnswers(for: "Max").declined, [])
        state.record(.confirm("mm"), for: "Max")
        XCTAssertEqual(state.priorAnswers(for: "max").declined, ["mm"])
        state.record(.confirm("mueller"), for: "Max")
        XCTAssertEqual(state.priorAnswers(for: "Max").declined, ["mm", "mueller"])
    }

    func testAskedAgainIsRemembered() {
        let state = SiriRecipientDialogState()
        state.record(.askAgain, for: "Zoe")
        XCTAssertTrue(state.priorAnswers(for: "Zoe").alreadyAskedAgain)
        XCTAssertFalse(state.priorAnswers(for: "Max").alreadyAskedAgain)
    }

    func testStateExpiresAndResets() {
        var now = Date(timeIntervalSince1970: 0)
        let state = SiriRecipientDialogState(timeout: 60, now: { now })
        state.record(.confirm("mm"), for: "Max")
        now.addTimeInterval(61)
        XCTAssertEqual(state.priorAnswers(for: "Max").declined, [])

        state.record(.confirm("mm"), for: "Max")
        state.record(.resolved("mueller"), for: "Max")
        XCTAssertEqual(state.priorAnswers(for: "Max").declined, [])

        // "Yes" to a suggestion: Siri returns with the chosen chat, which resets.
        state.record(.confirm("mm"), for: "Max")
        state.reset()
        XCTAssertEqual(state.priorAnswers(for: "Max").declined, [])
    }
}
