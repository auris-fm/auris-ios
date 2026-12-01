import XCTest
@testable import podcasts

/// A wake that opens a NEW window while an utterance is still in recognition makes that
/// utterance's captured origin stale: the spec route rule discards a stale origin without
/// dispatching (`voice-intents.md` Executor step 1). Admission only protects a turn from an
/// EXPIRY; it must not let a turn outlive the window it was admitted into when a newer wake
/// has opened a successor.
final class NewerWakeStaleOriginTests: XCTestCase {

    /// The red case: recognition starts in window N, a wake opens N+1 during recognition, and
    /// the turn's own admission must NOT authorise it to dispatch under N.
    @MainActor
    func testInRecognitionTurnIsRefusedAfterANewerWakeOpensTheNextWindow() async {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let capturedOrigin = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "utterance-1", origin: capturedOrigin)

        // The user wakes the assistant again while "utterance-1" is still being recognised.
        signal.onWakeWordDetected()
        XCTAssertNotEqual(signal.currentGeneration(), capturedOrigin, "the wake opened a new window")

        XCTAssertNil(
            signal.claimDispatchOwnership(capturedOrigin: capturedOrigin, utteranceId: "utterance-1"),
            "a stale origin is discarded without dispatch, even for a turn admitted under it"
        )
        XCTAssertEqual(signal.lastClaimObservationForTesting?.granted, .some(nil))
    }

    /// A RENEWAL inside the same generation (a recognised command continues the conversation)
    /// must not make an in-recognition sibling turn stale: the generation is unchanged.
    @MainActor
    func testInRecognitionTurnSurvivesRenewalInsideTheSameWindow() async {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let capturedOrigin = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "utterance-1", origin: capturedOrigin)

        signal.onCommandRecognized()
        XCTAssertEqual(signal.currentGeneration(), capturedOrigin, "a command keeps the generation")

        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: capturedOrigin, utteranceId: "utterance-1"),
            capturedOrigin,
            "the turn's window is still live, so it dispatches"
        )
    }

    /// Admission still protects a turn past its own window's EXPIRY (inactivity), which is the
    /// case it exists for: the deadline closes the window but the window identity is unchanged,
    /// so the in-recognition turn keeps its eligibility.
    @MainActor
    func testInRecognitionTurnSurvivesItsOwnWindowExpiry() async {
        let signal = GracePeriodSignal(timeout: 0.05)
        signal.onWakeWordDetected()
        let capturedOrigin = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "utterance-1", origin: capturedOrigin)

        let expired = expectation(description: "the window expired")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { expired.fulfill() }
        await fulfillment(of: [expired], timeout: 2)

        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: capturedOrigin, utteranceId: "utterance-1"),
            capturedOrigin,
            "an expiry is not a successor wake: the admitted turn keeps its window"
        )
    }
}

/// MIRROR CASE at the request owner: the same two-window shape as the acknowledgment test,
/// but the older window ends by WAKE SUPERSESSION — the older turn is refused, no create is
/// minted, and there is nothing to acknowledge. Only the live window's conversation exists.
@MainActor
func testWakeSupersededTurnPreparesNothingAndAcknowledgesNothing() throws {
    let signal = GracePeriodSignal(timeout: 30)
    let manager = CloudConversationManager()
    manager.admittedWorkAuthority = { signal.admittedWorkAuthority }

    signal.onWakeWordDetected()
    let olderOrigin = signal.currentGeneration()
    manager.registerLiveOrigin(olderOrigin)
    signal.admitInFlightTurn(utteranceId: "old-create", origin: olderOrigin)
    let older = try XCTUnwrap(
        manager.prepare(selection: .wakeWord, origin: olderOrigin, utteranceId: "old-create")
    )

    // A newer WAKE supersedes the older window while its turn is still in recognition.
    signal.onWakeWordDetected()
    let liveOrigin = signal.currentGeneration()
    manager.registerLiveOrigin(liveOrigin)

    XCTAssertNil(
        manager.prepare(selection: .wakeWord, origin: olderOrigin, utteranceId: "old-create"),
        "a stale origin is discarded without dispatch, so no conversation is prepared"
    )
    XCTAssertFalse(
        manager.isAcknowledged(conversationId: older.conversationId),
        "the superseded turn dispatched nothing, so its earlier prepare stays unacknowledged"
    )

    // The live window is unaffected: it prepares and acknowledges its own conversation.
    let live = try XCTUnwrap(
        manager.prepare(selection: .wakeWord, origin: liveOrigin, utteranceId: "live-create")
    )
    manager.acknowledge(conversationId: live.conversationId)
    XCTAssertTrue(manager.isAcknowledged(conversationId: live.conversationId))
}
