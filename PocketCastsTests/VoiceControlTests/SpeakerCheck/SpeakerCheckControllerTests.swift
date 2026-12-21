import XCTest
@testable import podcasts

/// The controller wires the reference rules to the engine. Tests inject the
/// scoring and embedding closures, so the rules are pinned without the model.
final class SpeakerCheckControllerTests: XCTestCase {
    private func samples(_ seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(16_000 * seconds))
    }

    func test_withNoModel_everyFollowUpIsAnError_andProceeds() {
        // A failed model load is an ERROR: the utterance proceeds — a failed
        // check must not cost the wearer a command.
        let controller = SpeakerCheckController(engineProvider: { nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3), .error)
    }

    func test_aFollowUpAgainstTheFrozenReference_isScoredAgainstTheThreshold() {
        // The reference embedding is the opener's; the utterance embedding is
        // the follow-up's; the score is the closure's answer.
        var scoredAgainst: [Float] = []
        let controller = SpeakerCheckController(
            engineProvider: { SpeakerEmbeddingEngine(modelPath: "/nonexistent.onnx") },
            score: { _, reference, utterance in
                scoredAgainst = reference
                return utterance == reference ? 0.5 : 0.05
            },
            embed: { _, audio in [Float](audio.prefix(Int(audio.count / 8_000))) })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3), .sameSpeaker)
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 2.0, audio: samples(1.5), threshold: 0.3), .differentSpeaker)
        XCTAssertEqual(scoredAgainst, [0.1, 0.1, 0.1, 0.1], "the reference is the opener's embedding")
    }

    func test_aPendingReference_acceptsFollowUps_andFreezesFromTheJoinedAudio() {
        var embeddedJoined: [Float] = []
        let controller = SpeakerCheckController(
            engineProvider: { nil },
            score: { _, _, _ in 0.9 },
            embed: { _, joined in
                embeddedJoined = joined
                return [0.7, 0.7]
            })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 0.6, audio: samples(0.6))
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 0.8, audio: samples(0.8), threshold: 0.3), .sameSpeaker,
                       "accepted WITHOUT a check while pending")
        XCTAssertTrue(controller.referenceIsFrozen, "the joined audio now holds 1.4 s — one embedding over it")
        XCTAssertEqual(embeddedJoined.count, samples(0.6).count + samples(0.8).count,
                       "the joined audio is embedded in ONE pass")
        // The next follow-up is checked against the frozen joined-audio reference.
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3), .sameSpeaker)
    }

    func test_aBareWakePositiveDuringGrace_makesTheReferencePendingAgain() {
        let controller = SpeakerCheckController(engineProvider: { nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        XCTAssertTrue(controller.referenceIsFrozen)
        controller.wakePositiveDuringGraceClosed(speechSeconds: 0.5, audio: samples(0.5))
        XCTAssertTrue(controller.referenceIsPending)
    }

    func test_graceEnded_dropsEverything_andLaterChecksAreErrors() {
        let controller = SpeakerCheckController(engineProvider: { nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        controller.graceEnded()
        XCTAssertFalse(controller.referenceIsFrozen)
        XCTAssertEqual(controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3), .error,
                       "no reference — the check cannot run, so it is an error (proceeds)")
    }
}
