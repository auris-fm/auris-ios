import XCTest
@testable import podcasts

/// Merlin's decision (#core:#152): the different-speaker drop keeps its
/// similarity score in the app log, so accuracy can be assessed. The drop's
/// decision carries the score the check used, and the log line prints it —
/// Android logs `score=…` on its drop line, iOS matches.
final class SpeakerCheckScoreLogTests: XCTestCase {
    /// A checked follow-up scored below the threshold answers
    /// `.differentSpeaker`, and the kickoff keeps the score for the log line.
    func test_aDifferentSpeakerDrop_carriesTheScoreTheCheckUsed() async throws {
        let controller = await makeController(score: { 0.05 })
        let kickoff = try XCTUnwrap(SpeakerCheckKickoff.start(
            enabled: true,
            speechSeconds: 2.0,
            audio: [Float](repeating: 0.05, count: 16_000 * 2 - 400),
            controller: controller
        ))
        // The controller answers its events in order, so a probe submitted after
        // the check answers only once the check has: reading the decision then
        // races nothing.
        let probe = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: probe))
        await awaitAnswer(probe)

        XCTAssertEqual(kickoff.decisionAtDeadline(), .differentSpeaker)
        XCTAssertEqual(try XCTUnwrap(kickoff.dropScore), Float(0.05), accuracy: 1e-6)
    }

    /// A drop whose score the check never produced (a pending-reference accept,
    /// a too-short utterance, an error) logs no score.
    func test_scoresThatDoNotExist_areAbsentFromTheLogLine() {
        XCTAssertEqual(
            VoiceAsrEngine.speakerCheckDropLogMessage(score: nil),
            "[VoicePipeline] speaker check → drop (different speaker)"
        )
    }

    /// The drop line matches Android's shape: the score as `score=…` inside the
    /// parentheses.
    func test_theDropLogLine_carriesTheScore() {
        XCTAssertEqual(
            VoiceAsrEngine.speakerCheckDropLogMessage(score: 0.05),
            "[VoicePipeline] speaker check → drop (different speaker, score=0.050)"
        )
    }

    // MARK: - Support

    private func makeController(score: @escaping () -> Float) async -> SpeakerCheckController {
        let controller = SpeakerCheckController(loadEngine: { FixedScoreModel(score: score) })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: [Float](repeating: 0.1, count: 16_000 * 2))
        let probe = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: probe))
        await awaitAnswer(probe)
        return controller
    }
}
