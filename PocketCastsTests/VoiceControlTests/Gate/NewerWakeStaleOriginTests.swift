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
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let capturedOrigin = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "utterance-1", origin: capturedOrigin)

        // EXPLICIT drive: the same production deactivate path the deadline timer takes
        // (`deactivate(trigger: "timeout")`), not a wall-clock wait — the control must
        // observe the closed window, not merely elapsed time.
        signal.expireForTesting()
        XCTAssertFalse(signal.isActive, "premise: the window must be expired")

        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: capturedOrigin, utteranceId: "utterance-1"),
            capturedOrigin,
            "an expiry is not a successor wake: the admitted turn keeps its window"
        )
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

    /// DIRECT PROOF at the dispatch fence: `beginDispatch` refuses the stale turn outright.
    @MainActor
    func testBeginDispatchRefusesTheSupersededTurn() {
        let signal = GracePeriodSignal(timeout: 30)
        let manager = CloudConversationManager()
        let sink = CloudRouteSink(
            playbackSink: StubPlaybackSink(),
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            admittedWorkAuthority: { signal.admittedWorkAuthority }
        )

        signal.onWakeWordDetected()
        let olderOrigin = signal.currentGeneration()
        manager.registerLiveOrigin(olderOrigin)
        signal.admitInFlightTurn(utteranceId: "old-turn", origin: olderOrigin)
        guard case .owner = sink.beginDispatch(utteranceId: "old-turn", origin: olderOrigin) else {
            XCTFail("premise: the turn must dispatch while its window is live")
            return
        }

        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())

        XCTAssertEqual(
            sink.beginDispatch(utteranceId: "old-turn", origin: olderOrigin),
            .refused,
            "the dispatch fence must refuse the superseded origin, not join the live record"
        )
    }

    /// BOUNDED STATE: a wake over a window with NO admitted turns records nothing, so the
    /// superseded set cannot grow past the turns that actually need fencing.
    @MainActor
    func testAWakeOverAnIdleWindowRecordsNoSupersededTurn() {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let idleOrigin = signal.currentGeneration()

        signal.onWakeWordDetected()

        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: idleOrigin, utteranceId: "never-admitted"),
            nil,
            "an origin nobody was admitted under needs no fence — the live-window refusal already covers it"
        )
        XCTAssertTrue(signal.supersededTurnsForTesting.isEmpty)
    }

    /// CLEANUP PATH: privacy/route retirement clears every reservation at once, so the
    /// superseded records must die there too (there is no later release to prune them).
    @MainActor
    func testRetirementClearsTheSupersededRecords() {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "old-turn", origin: originA)

        signal.onWakeWordDetected()
        XCTAssertTrue(signal.supersededTurnsForTesting.contains("old-turn"))

        signal.retireInFlightTurnsForTesting()
        XCTAssertTrue(
            signal.supersededTurnsForTesting.isEmpty,
            "retired turns are refused outright by the retired set; a lingering stale-origin record would only leak"
        )
    }

    /// SPEC SCOPE (PR 136 thread): the stale-origin discard covers only turns ADMITTED BUT NOT
    /// YET DISPATCHED. A turn that dispatched BEFORE the newer wake is barge-in territory
    /// (`cloud-assistant.md`): nothing about it is refused, its dispatch and conversation
    /// records stay resolvable, and the barge-in path runs as today.
    @MainActor
    func testDispatchedTurnIsNotFencedByTheNewerWake() {
        let signal = GracePeriodSignal(timeout: 30)
        let manager = CloudConversationManager()
        let sink = CloudRouteSink(
            playbackSink: StubPlaybackSink(),
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            admittedWorkAuthority: { signal.admittedWorkAuthority }
        )

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "sent-turn", origin: originA)

        // The turn DISPATCHES while its window is live — as production does: the service
        // claims, then the sink's ADMISSION BOUNDARY records the dispatch.
        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "sent-turn"),
            originA,
            "premise: the live window grants the claim"
        )
        signal.markTurnDispatched(utteranceId: "sent-turn")
        guard case .owner = sink.beginDispatch(utteranceId: "sent-turn", origin: originA) else {
            XCTFail("premise: the turn must dispatch while its window is live")
            return
        }

        // A newer wake supersedes the window while the turn is on the wire.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        sink.retireRetainedDispatchesIfWindowChanged(to: originB)

        // The wake fences nothing about the dispatched turn, and its records survive the
        // window change: the retained record is still nameable, and the admitted-work
        // authority still answers for it so its conversation is not retired.
        XCTAssertFalse(signal.supersededTurnsForTesting.contains("sent-turn"))
        XCTAssertNotNil(
            sink.recordInstanceForTesting(utteranceId: "sent-turn"),
            "the dispatched turn's record must survive the newer wake"
        )
        XCTAssertTrue(
            signal.admittedWorkAuthority.hasAdmittedWork(originA),
            "the dispatched turn's origin must keep its retention, so its conversation settles through the barge-in path"
        )
    }

    /// A CLAIM IS NOT A DISPATCH: a turn that claimed and was then refused before the admission
    /// boundary stays fenced by a later wake (it never went on the wire), and the refusal says so.
    @MainActor
    func testClaimedButRefusedTurnIsStillFencedAndReportsStaleRefusal() {
        let signal = GracePeriodSignal(timeout: 30)
        let manager = CloudConversationManager()
        let sink = CloudRouteSink(
            playbackSink: StubPlaybackSink(),
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            admittedWorkAuthority: { signal.admittedWorkAuthority },
            dispatchAdmissionBoundary: { signal.markTurnDispatched(utteranceId: $0) }
        )

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "claimed-turn", origin: originA)
        XCTAssertEqual(signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "claimed-turn"), originA)

        // A wake lands BETWEEN the claim and the actual dispatch.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())

        XCTAssertEqual(
            sink.beginDispatch(utteranceId: "claimed-turn", origin: originA), .refused,
            "a claimed turn that never reached the wire is still stale work"
        )
        XCTAssertTrue(
            signal.lastRefusalWasSupersededTurn(utteranceId: "claimed-turn"),
            "the refusal must be identifiable as stale work, so the caller drops it silently"
        )
        // An ordinary refusal (allowance spent / no window) is NOT reported as stale work.
        XCTAssertFalse(signal.lastRefusalWasSupersededTurn(utteranceId: "some-other-turn"))
    }

    /// THE MODEL-CHOSEN CLOUD PATH is recorded too: after it dispatches, a wake that opens a
    /// successor must not discard its records.
    @MainActor
    func testModelChosenCloudPathIsRecordedAtAdmission() {
        let signal = GracePeriodSignal(timeout: 30)
        let manager = CloudConversationManager()
        let sink = CloudRouteSink(
            playbackSink: StubPlaybackSink(),
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            admittedWorkAuthority: { signal.admittedWorkAuthority },
            dispatchAdmissionBoundary: { signal.markTurnDispatched(utteranceId: $0) }
        )

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "cloud-turn", origin: originA)

        // The model chose the cloud: claim, then the sink's admission boundary.
        XCTAssertEqual(signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "cloud-turn"), originA)
        guard case .owner = sink.beginDispatch(utteranceId: "cloud-turn", origin: originA) else {
            XCTFail("premise: the turn must dispatch while its window is live")
            return
        }
        signal.markTurnDispatched(utteranceId: "cloud-turn")

        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        sink.retireRetainedDispatchesIfWindowChanged(to: originB)

        XCTAssertFalse(signal.supersededTurnsForTesting.contains("cloud-turn"))
        XCTAssertNotNil(
            sink.recordInstanceForTesting(utteranceId: "cloud-turn"),
            "the model-chosen turn's record must survive the wake that followed its dispatch"
        )
        XCTAssertTrue(signal.admittedWorkAuthority.hasAdmittedWork(originA))
    }
}

// MARK: - Minimal fakes for direct sink construction

private struct StubPlaybackSink: VoicePlaybackSink {
    var isPlaying: Bool { false }
    func pause() -> VoiceResponse { VoiceResponse.silent }
    func resume() -> VoiceResponse { VoiceResponse.silent }
    func seekRelative(deltaSeconds: Int?, direction: SeekDirection) -> VoiceResponse { VoiceResponse.silent }
    func seekTo(positionSeconds: Int) -> VoiceResponse { VoiceResponse.silent }
    func seekTo(positionSeconds: Int, episodeDurationSeconds: Int) -> VoiceResponse { VoiceResponse.silent }
    func nextEpisode() -> VoiceResponse { VoiceResponse.silent }
}

private struct StubFingerprintMapper: FingerprintMappingProviding {
    func matchedReferenceTime(forPlaybackTime playbackTime: TimeInterval) -> TimeInterval? { nil }
    func playbackTime(forReferenceTime referenceTime: TimeInterval) -> TimeInterval? { nil }
    func observedOffsetSeconds(beforeReferenceTime referenceTime: TimeInterval) -> Double? { nil }
    func isBracketedReference(_ referenceTime: TimeInterval) -> Bool { false }
}
