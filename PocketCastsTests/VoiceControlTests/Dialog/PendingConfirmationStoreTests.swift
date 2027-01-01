import XCTest
@testable import podcasts

final class PendingAnswerPhrasesTests: XCTestCase {
    func test_everyTableEntry_normalisesToItself() {
        for phrase in PendingAnswerPhrases.affirmation
            .union(PendingAnswerPhrases.refusal)
            .union(PendingAnswerPhrases.cancellation) {
            XCTAssertTrue(
                PendingAnswerPhrases.isPendingAnswerPhrase(phrase),
                "table entry \(phrase) must be a pending answer phrase"
            )
        }
    }

    func test_caseAndPunctuationAndWhitespace_areNormalisedAway() {
        XCTAssertEqual(PendingAnswerPhrases.normalize("  Don't. "), "dont")
        XCTAssertEqual(PendingAnswerPhrases.normalize("Go  ahead!"), "go ahead")
        XCTAssertTrue(PendingAnswerPhrases.isPendingAnswerPhrase("Don't."))
        XCTAssertTrue(PendingAnswerPhrases.isPendingAnswerPhrase("don’t"))
        XCTAssertTrue(PendingAnswerPhrases.isPendingAnswerPhrase("OKAY!"))
        XCTAssertTrue(PendingAnswerPhrases.isPendingAnswerPhrase("  start   over "))
        XCTAssertTrue(PendingAnswerPhrases.isPendingAnswerPhrase("Never mind."))
    }

    func test_wholeUtteranceOnly_noPartialMatch() {
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("yes please"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("no thanks"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("okay next"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("do it now"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase(""))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("   "))
    }

    func test_ordinaryCommands_areNotAnswerPhrases() {
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("pause"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("next episode"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("skip 30 seconds"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("tell the team the player stops"))
        XCTAssertFalse(PendingAnswerPhrases.isPendingAnswerPhrase("continue playing"))
    }
}

final class PendingConfirmationStoreTests: XCTestCase {
    func test_begin_mintsDistinctIds_andCurrentReturnsTheLiveRecord() {
        let store = PendingConfirmationStore()
        XCTAssertNil(store.current())
        let first = store.begin(
            tool: "feedback", action: "send",
            arguments: ["message": .string("the player stops after a while")],
            question: "I'll send this feedback: the player stops after a while. Send it?",
            languageTag: "en"
        )
        XCTAssertEqual(store.current()?.pendingId, first.pendingId)
        XCTAssertEqual(store.current()?.tool, "feedback")
        XCTAssertEqual(store.current()?.action, "send")
        XCTAssertEqual(store.current()?.arguments["message"]?.stringValue, "the player stops after a while")
        XCTAssertEqual(store.current()?.question, first.question)
        XCTAssertEqual(store.current()?.languageTag, "en")

        let second = store.begin(
            tool: "feedback", action: "send",
            arguments: ["message": .string("another")], question: "read back", languageTag: "en"
        )
        XCTAssertNotEqual(first.pendingId, second.pendingId)
        XCTAssertEqual(store.current()?.pendingId, second.pendingId)
    }

    func test_takeMatching_onlyTakesTheMatchingLiveRecord_andLeavesOthersAlone() {
        let store = PendingConfirmationStore()
        let live = store.begin(tool: "feedback", action: "send", arguments: [:], question: "q", languageTag: "en")
        XCTAssertNil(store.takeMatching("someone-elses-id"))
        XCTAssertEqual(store.current()?.pendingId, live.pendingId)
        XCTAssertEqual(store.takeMatching(live.pendingId)?.pendingId, live.pendingId)
        XCTAssertNil(store.current())
        XCTAssertNil(store.takeMatching(live.pendingId))
    }

    func test_cancelIfMatching_doesNotCancelASuccessor() {
        let store = PendingConfirmationStore()
        let first = store.begin(tool: "feedback", action: "send", arguments: [:], question: "q", languageTag: "en")
        let second = store.begin(tool: "feedback", action: "send", arguments: [:], question: "q2", languageTag: "en")
        XCTAssertNil(store.cancelIfMatching(first.pendingId))
        XCTAssertEqual(store.current()?.pendingId, second.pendingId)
        XCTAssertEqual(store.cancelIfMatching(second.pendingId)?.pendingId, second.pendingId)
        XCTAssertNil(store.current())
    }

    func test_cancel_clearsWhateverIsLive() {
        let store = PendingConfirmationStore()
        XCTAssertNil(store.cancel())
        store.begin(tool: "feedback", action: "send", arguments: [:], question: "q", languageTag: "en")
        XCTAssertNotNil(store.cancel())
        XCTAssertNil(store.current())
    }
}
