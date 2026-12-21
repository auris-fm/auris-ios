import XCTest
@testable import podcasts

/// Pinned tests for the same-speaker check during the follow-up window
/// (recognition-pipeline.md "Same-speaker check during grace", core PR 382).
/// These pin the REFERENCE and DECISION rules; the embedding engine is behind
/// a seam so the rules are testable without the model.
final class SpeakerCheckReferenceTests: XCTestCase {
    private let opener = [Float](repeating: 0.1, count: 16_000 * 2) // 2 s
    private let followUp = [Float](repeating: 0.2, count: 16_000 * 2)

    // MARK: Reference from the opener

    func test_anOpenerWithEnoughSpeech_freezesItsEmbeddingAsTheReference() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        XCTAssertTrue(reference.isFrozen, "a 2 s opener is one embedding over its complete segment")
    }

    func test_aBareAuris_startsAPendingReference() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 0.6, audio: opener, embedding: [0.5, 0.5])
        XCTAssertTrue(reference.isPending, "under 1.2 s of speech, the reference is pending")
        XCTAssertNil(reference.frozenEmbedding)
    }

    // MARK: Pending reference: follow-ups accepted unchecked and appended

    func test_aPendingReference_acceptsFollowUpsUnchecked_andAppendsTheirAudio() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 0.6, audio: opener, embedding: [])
        var counted = 0
        reference.followUpAppendedWhilePending(speechSeconds: 0.8, audio: followUp) { _ in
            counted += 1 // still pending: accepted WITHOUT a check
        }
        _ = counted
        XCTAssertEqual(counted, 1, "follow-ups are accepted without a check while pending")
        XCTAssertTrue(reference.isPending)
        XCTAssertEqual(reference.pendingSpeechSeconds ?? 0, 1.4, accuracy: 0.001,
                       "the joined audio holds the opener's and the follow-up's speech")
    }

    func test_theJoinedAudio_freezesOneEmbeddingOnceItHoldsEnoughSpeech() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 0.6, audio: opener, embedding: [])
        reference.followUpAppendedWhilePending(speechSeconds: 0.8, audio: followUp) { _ in }
        // The caller embeds the JOINED audio in ONE pass when it crosses the line.
        XCTAssertTrue(reference.isReadyForJoinedEmbedding, "the joined audio is now enough")
        let joined = reference.joinedAudioForEmbedding() ?? []
        reference.freezeFromJoinedAudio(joined, embedding: [0.9, 0.1])
        XCTAssertTrue(reference.isFrozen)
        XCTAssertNil(reference.joinedAudioForEmbedding(), "the joined audio is released once embedded")
    }

    // MARK: Frozen reference

    func test_aFrozenReference_doesNotChange_whenAFollowUpIsAccepted() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        reference.followUpAcceptedWhileFrozen()
        XCTAssertEqual(reference.frozenEmbedding, [0.5, 0.5],
                       "a stranger who passes once must not pull the reference toward their voice")
    }

    func test_aWakePositiveUtteranceDuringGrace_replacesTheReference() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        reference.wakePositiveDuringGrace(speechSeconds: 0.5, audio: followUp, embedding: [0.1, 0.9])
        XCTAssertTrue(reference.isPending, "a bare wake-positive makes it pending again")
        reference.openerOpened(speechSeconds: 2.0, audio: followUp, embedding: [0.1, 0.9])
        XCTAssertEqual(reference.frozenEmbedding, [0.1, 0.9])
    }

    // MARK: Grace end

    func test_graceEnd_dropsTheReference() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        reference.graceEnded()
        XCTAssertFalse(reference.isFrozen)
        XCTAssertFalse(reference.isPending)
        XCTAssertNil(reference.frozenEmbedding)
    }

    func test_aNewGracePeriod_neverSeesThePreviousReference() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        reference.graceEnded()
        reference.openerOpened(speechSeconds: 2.0, audio: followUp, embedding: [0.1, 0.9])
        XCTAssertEqual(reference.frozenEmbedding, [0.1, 0.9])
    }

    // MARK: Decisions

    func test_decisions_pinTheThresholdRules() {
        XCTAssertEqual(SpeakerCheckDecision.forScore(0.5, threshold: 0.3, speechSeconds: 2.0), .sameSpeaker)
        XCTAssertEqual(SpeakerCheckDecision.forScore(0.1, threshold: 0.3, speechSeconds: 2.0), .differentSpeaker)
        XCTAssertEqual(SpeakerCheckDecision.forScore(nil, threshold: 0.3, speechSeconds: 2.0), .error,
                       "no score (engine failure or missed deadline) proceeds as an error")
        XCTAssertEqual(SpeakerCheckDecision.forScore(0.9, threshold: 0.3, speechSeconds: 1.0), .tooShort,
                       "under 1.2 s of speech is not checked")
    }

    func test_aDifferentSpeaker_doesNotResetTheGraceDeadline() {
        var reference = SpeakerCheckReference()
        reference.openerOpened(speechSeconds: 2.0, audio: opener, embedding: [0.5, 0.5])
        let decision = SpeakerCheckDecision.forScore(0.05, threshold: 0.3, speechSeconds: 2.0)
        XCTAssertEqual(decision, .differentSpeaker)
        XCTAssertFalse(decision.resetsGraceDeadline, "a drop leaves the earlier deadline in place")
        XCTAssertTrue(SpeakerCheckDecision.sameSpeaker.resetsGraceDeadline)
        XCTAssertTrue(SpeakerCheckDecision.tooShort.resetsGraceDeadline)
        XCTAssertTrue(SpeakerCheckDecision.error.resetsGraceDeadline)
    }
}
