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

    /// THE STALE-ORIGIN DISCARD COVERS ONLY TURNS ADMITTED BUT NOT YET DISPATCHED
    /// (`voice-intents.md` Executor step 1). A turn that SUBMITTED before the newer wake is
    /// barge-in territory (`cloud-assistant.md`): nothing about it is refused, its dispatch and
    /// conversation records stay resolvable. Driven through the PRODUCTION route with a
    /// controlled transport, so the sink's own send boundary records the dispatch.
    @MainActor
    func testSubmittedTurnSurvivesAWakeThatFollowsItsSubmission() async throws {
        let fixture = Fixture()
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "sent-turn", origin: originA)

        // The turn SUBMITS and completes while its window is live.
        let result = await sink.routeToCloud(
            request: "play something", tier: .free, context: fixture.context,
            origin: originA, selection: .wakeWord, utteranceId: "sent-turn"
        )
        XCTAssertEqual(result.outcome, .completed, "premise: the turn must complete before the wake")

        // A newer wake supersedes the window after the submission.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        sink.retireRetainedDispatchesIfWindowChanged(to: originB)

        // The wake fences nothing about the submitted turn: its record survives the window
        // sweep and the authority still answers for its origin, so its conversation settles
        // through the barge-in path.
        XCTAssertNotNil(
            sink.recordInstanceForTesting(utteranceId: "sent-turn"),
            "the submitted turn's record must survive the newer wake"
        )
        XCTAssertTrue(
            signal.admittedWorkAuthority.hasAdmittedWork(originA),
            "the submitted turn's origin must keep its retention"
        )
    }

    /// AN UNSENT TURN IS FENCED DURING ITS OWN ACKNOWLEDGEMENT WAIT. The turn claimed, prepared,
    /// and is waiting for its predecessor's interruption acknowledgement when a wake supersedes
    /// its window. It has NOT crossed the send boundary, so it is stale work: when the wait
    /// resolves, the eligibility recheck refuses it before anything is submitted — silently.
    @MainActor
    func testUnsentTurnIsFencedWhenAWakeLandsDuringItsAcknowledgementWait() async throws {
        let hold = HoldLatch()
        let fixture = Fixture(firstReceiveHold: hold)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)

        // The PREDECESSOR owns the live socket, its terminal withheld.
        signal.admitInFlightTurn(utteranceId: "predecessor", origin: originA)
        fixture.queueFixture(.done)
        let predecessor = Task { @MainActor in
            await sink.routeToCloud(
                request: "first question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "predecessor"
            )
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if sink.activeResultSocketForTesting?.requestId == "predecessor" { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(
            sink.activeResultSocketForTesting?.requestId, "predecessor",
            "premise: the predecessor must own the live socket"
        )

        // The SUCCESSOR claims and prepares under the same live window, then blocks in the
        // interruption acknowledgement wait (the predecessor's terminal is withheld).
        signal.admitInFlightTurn(utteranceId: "successor", origin: originA)
        fixture.queueFixture(.done)
        let successor = Task { @MainActor in
            await sink.routeToCloud(
                request: "second question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "successor"
            )
        }
        // CONTROLLED ENTRY, not a sleep: the successor is in its acknowledgement wait once it has
        // sent the interrupt frame over the PREDECESSOR's still-open socket (task 0).
        let successorInterrupted = await fixture.waitUntilSent(
            containing: "\"type\":\"interrupt\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(successorInterrupted, "premise: the successor must be parked in its acknowledgement wait")

        // A WAKE lands while the successor waits, unsent. The successor's origin is superseded.
        signal.onWakeWordDetected()

        // The predecessor settles, so the successor's acknowledgement wait resolves — and the
        // successor must then be refused AT THE AUTHENTICATION-SEND BOUNDARY, after the token
        // lookup, before any frame can leave.
        hold.release()
        let successorResult = await successor.value
        XCTAssertEqual(
            successorResult.response, .silent,
            "a superseded unsent turn must be dropped silently, with no error chime"
        )
        XCTAssertEqual(
            successorResult.outcome, .earlyClose,
            "the unsent successor must not dispatch after its window was superseded mid-wait"
        )
        // ZERO SUCCESSOR AUTHENTICATION FRAMES — the fence fired at the transport boundary, not
        // anywhere earlier: the successor travelled through admission, claim, prepare and the
        // token lookup, and still submitted nothing.
        let successorFrames = fixture.sentAuthenticateFrameCount(task: 1)
        XCTAssertEqual(successorFrames, 0, "the fenced successor must not authenticate after the wake")
        await predecessor.value
        // THE REFUSAL RESTORES INHERITED PLAYBACK: the successor paused the podcast for its
        // answer, sent nothing, so the user's podcast must resume.
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "a turn refused at the boundary must restore the playback it paused"
        )
    }

    /// THE TRANSPORT WINDOW THIS FIX EXISTS FOR: the turn passed every wait, and its producer
    /// is parked INSIDE the token lookup. A wake lands there — the turn is still unsent, so it
    /// must be fenced at the authentication-send boundary, which sits AFTER this lookup: zero
    /// authentication frames, silent end, and the podcast it paused restored.
    @MainActor
    func testUnsentTurnIsFencedWhenAWakeLandsDuringItsTokenLookup() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(tokenHold: tokenHold, tokenEntered: tokenEntered)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "token-turn", origin: originA)

        let turn = Task { @MainActor in
            await sink.routeToCloud(
                request: "one question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "token-turn"
            )
        }
        // CONTROLLED ENTRY: the producer is parked in the token lookup.
        await tokenEntered.value()

        // A WAKE lands while the turn is parked in the token lookup, unsent.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())

        tokenHold.release()
        let result = await turn.value
        XCTAssertEqual(result.response, .silent, "a superseded unsent turn is dropped silently")
        XCTAssertEqual(result.outcome, .earlyClose, "the turn must not dispatch after the wake fenced it")
        XCTAssertEqual(
            fixture.sentAuthenticateFrameCount(task: 0), 0,
            "the fence sits AFTER the token lookup: the turn travelled through it and still sent nothing"
        )
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "a turn refused at the boundary must restore the playback it paused"
        )
    }

    /// A NEWER TURN OWNS PLAYBACK: the superseded waiter's cleanup must not resume over it.
    /// The successor dispatches under the new window while the fenced turn still waits; when
    /// the fenced turn's wait resolves it must end without touching the audio the successor
    /// now owns — exactly one pause (the inherited one) and exactly one resume (the
    /// successor's own end-of-turn restore).
    @MainActor
    func testSupersededTurnDoesNotResumeAudioANewerTurnOwns() async throws {
        let predecessorHold = HoldLatch()
        let newerHold = HoldLatch()
        // Hold order = client-creation order: predecessor, the fenced turn (parked forever —
        // it submits nothing), and the newer turn, which must stay LIVE on its answer.
        let fencedParkedHold = HoldLatch()
        let fixture = Fixture(firstReceiveHolds: [predecessorHold, fencedParkedHold, newerHold])
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)

        // The PREDECESSOR owns the live socket, its terminal withheld.
        signal.admitInFlightTurn(utteranceId: "predecessor", origin: originA)
        fixture.queueFixture(.done)
        let predecessor = Task { @MainActor in
            await sink.routeToCloud(
                request: "first question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "predecessor"
            )
        }
        let predecessorLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(predecessorLive, "premise: the predecessor must be live on its socket")

        // The SUCCESSOR claims, interrupts the predecessor, and parks in its acknowledgement
        // wait (the fenced turn of this case).
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)
        fixture.queueFixture(.done)
        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "second question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        let fencedWaiting = await fixture.waitUntilSent(
            containing: "\"type\":\"interrupt\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(fencedWaiting, "premise: the fenced turn must be parked in its acknowledgement wait")

        // A WAKE supersedes the window, and a NEWER turn dispatches under the new one. It
        // takes playback ownership (the inherited pause is not re-paused).
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "newer", origin: originB)
        fixture.queueFixture(.done)
        let newer = Task { @MainActor in
            await sink.routeToCloud(
                request: "third question", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "newer"
            )
        }
        let newerLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 2, deadline: 5
        )
        XCTAssertTrue(newerLive, "premise: the newer turn must dispatch under the new window")
        XCTAssertEqual(
            fixture.recordingSink.pausedCount, 1,
            "the newer turn inherits the pause; only the first turn pauses the podcast"
        )
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 0,
            "nobody may resume while the newer turn owns the answer hold"
        )

        // The predecessor settles. The fenced turn's wait resolves — and it must end WITHOUT
        // resuming the audio the newer turn still owns: while the newer turn holds its answer,
        // nobody may have resumed.
        predecessorHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the fenced turn ends silently")
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 0,
            "the fenced turn's cleanup must not resume over the pause the newer turn owns"
        )
        XCTAssertEqual(
            fixture.sentAuthenticateFrameCount(task: 1), 0,
            "the fenced turn submitted nothing"
        )
        // The newer turn's own completion performs the ONE legitimate resume.
        newerHold.release()
        await newer.value
        await predecessor.value
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 1,
            "exactly one resume — the newer turn's own end-of-turn restore"
        )
    }

    /// A CLAIM IS NOT A DISPATCH: a turn that claimed and was then refused before the send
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

    /// BOUNDED STATE: the superseded record dies with its turn's release. A later turn of the
    /// same origin (reachable only through the admission test seam) must not stay fenced by a
    /// record its owner already released.
    @MainActor
    func testTheSupersededRecordDiesWithItsOwnersRelease() {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "old-turn", origin: originA)

        signal.onWakeWordDetected()
        XCTAssertNil(
            signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "old-turn"),
            "premise: the wake fenced the turn"
        )

        // The fenced turn's owner releases. The record must die with it — proven with the SAME
        // utterance id, so a missing cleanup leaves this very id fenced and fails the test.
        signal.releaseInFlightTurn(utteranceId: "old-turn")
        signal.admitInFlightTurnForTesting(utteranceId: "old-turn", origin: originA)
        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "old-turn"),
            originA,
            "a lingering fence from a released owner would refuse work the fence no longer covers"
        )
    }

    /// CLEANUP PATH: the route-invalidation retirement (production `onAudioRouteChanged`) clears
    /// every reservation at once, so the superseded records die there too — there is no later
    /// release to prune them. Observable behaviorally: a turn admitted under the old origin AFTER
    /// the retirement is no longer fenced.
    @MainActor
    func testRouteInvalidationClearsTheSupersededRecords() {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "old-turn", origin: originA)

        signal.onWakeWordDetected()
        XCTAssertNil(
            signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "old-turn"),
            "premise: the wake fenced the turn"
        )

        // The production route-invalidation path retires everything at once — proven with the
        // SAME utterance id, so a missing cleanup leaves this very id fenced and fails the test.
        signal.onAudioRouteChanged()
        signal.admitInFlightTurnForTesting(utteranceId: "old-turn", origin: originA)
        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: originA, utteranceId: "old-turn"),
            originA,
            "a fence surviving the retirement would leak state no release will ever prune"
        )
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

/// A playback sink that records what the turn did to the user's audio, so a refusal can be
/// shown to restore the pause it took.
private final class RecordingPlaybackSink: VoicePlaybackSink {
    private let lock = NSLock()
    private(set) var pausedCount = 0
    private(set) var resumeCount = 0
    var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return playing }
    private var playing = true

    func pause() -> VoiceResponse {
        lock.lock(); playing = false; pausedCount += 1; lock.unlock()
        return VoiceResponse.silent
    }
    func resume() -> VoiceResponse {
        lock.lock(); playing = true; resumeCount += 1; lock.unlock()
        print("SINKLOG resume stack:\n" + Thread.callStackSymbols.prefix(12).joined(separator: "\n"))
        return VoiceResponse.silent
    }
    /// True when at least one resume followed at least one pause — the observable signature of
    /// `restoreTransientAudioState` undoing the turn's own auto-pause.
    var resumedAfterPausing: Bool {
        lock.lock(); defer { lock.unlock() }
        return pausedCount > 0 && resumeCount > 0
    }
    func seekRelative(deltaSeconds: Int?, direction: SeekDirection) -> VoiceResponse { VoiceResponse.silent }
    func seekTo(positionSeconds: Int) -> VoiceResponse { VoiceResponse.silent }
    func seekTo(positionSeconds: Int, episodeDurationSeconds: Int) -> VoiceResponse { VoiceResponse.silent }
    func nextEpisode() -> VoiceResponse { VoiceResponse.silent }
}

/// A credential provider whose lookup PARKS until explicitly released: the deterministic
/// control for the token-lookup window between the waits and the authentication-send boundary.
private final class LatchedTokenProvider: CloudTokenProviding {
    private let latch: HoldLatch
    private let entered: Promise<Void>

    init(latch: HoldLatch, entered: Promise<Void>) {
        self.latch = latch
        self.entered = entered
    }

    func token() async -> String? {
        entered.resolve(())
        await latch.waitUntilReleased()
        return "test_token"
    }
    func handleUnauthorized(rejectedToken: String?) async {}
}

/// MARK: - Controlled transport for production-route drives
///
/// A loopback-pinned `CloudConfig` and a stubbed `CloudRouteClient` per turn, in the shape the
/// provenance work standardized (loopback factory, defaults suite so tests never share pins).
/// Indirection so the client factory closure can read the per-turn fixture without capturing
/// `self` before the fixture is fully initialized.
private final class FixtureProviderBox {
    weak var owner: Fixture?
    var fixture: String? { owner?.currentFixture() }
    var cloudConfigured: Bool { !(owner?.cloudBaseUrl.isEmpty ?? true) }
    func takePendingHold() -> HoldLatch? { owner?.takePendingHold() }
    func takePendingTokenProvider() -> CloudTokenProviding? {
        guard let hold = owner?.takeTokenHold(), let entered = owner?.takeTokenEntered() else { return nil }
        return LatchedTokenProvider(latch: hold, entered: entered)
    }
    func record(_ task: StubWebSocketTask) { owner?.record(task) }
}

private final class Fixture {
    enum Frame { case done }

    private let defaults: UserDefaults
    let cloudConfig: CloudConfig
    let signal: GracePeriodSignal
    let manager: CloudConversationManager
    let sink: CloudRouteSink
    let context: PlaybackContext
    let recordingSink = RecordingPlaybackSink()
    private var pendingTokenHold: HoldLatch?
    private var pendingTokenEntered: Promise<Void>?
    /// The stub sockets the factory created, in creation order (one client per route call).
    private let tasksLock = NSLock()
    private var createdTasks: [StubWebSocketTask] = []
    private var pendingFixture: String?
    private var pendingFirstReceiveHolds: [HoldLatch] = []

    init(firstReceiveHold: HoldLatch? = nil, firstReceiveHolds: [HoldLatch] = [], tokenHold: HoldLatch? = nil, tokenEntered: Promise<Void>? = nil) {
        pendingFirstReceiveHolds = firstReceiveHolds + (firstReceiveHold.map { [$0] } ?? [])
        pendingTokenHold = tokenHold
        pendingTokenEntered = tokenEntered
        defaults = UserDefaults(suiteName: "NewerWakeStaleOriginTests-\(UUID().uuidString)")!
        defaults.set("https://127.0.0.1:1", forKey: "auris_cloud_base_url")
        cloudConfig = CloudConfig(defaults: defaults)
        signal = GracePeriodSignal(timeout: 30)
        manager = CloudConversationManager()
        context = PlaybackContext(
            episodeId: "ep", podcastId: "pod",
            referencePositionMs: 1_000, clientPositionMs: 1_100,
            recentReferencePositions: [], previousReferencePositionMs: nil
        )
        let fixtureProviderBox = FixtureProviderBox()
        sink = CloudRouteSink(
            clientFactory: {
                let built = CloudRouteClient.stubbed(
                    baseURL: "https://127.0.0.1:1",
                    fixture: fixtureProviderBox.fixture ?? Fixture.doneOnly,
                    prepareTask: { [weak fixtureProviderBox] task in
                        fixtureProviderBox?.record(task)
                        if let hold = fixtureProviderBox?.takePendingHold() {
                            task.holdFirstReceiveUntilReleased(hold)
                        }
                    },
                tokenProvider: fixtureProviderBox.takePendingTokenProvider()
                )
                return built.client
            },
            isConfigured: { fixtureProviderBox.cloudConfigured },
            playbackSink: recordingSink,
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            admittedWorkAuthority: { [signal] in signal.admittedWorkAuthority },
            dispatchAdmissionBoundary: { [signal] in signal.markTurnDispatched(utteranceId: $0) }
        )
        fixtureProviderBox.owner = self
    }

    fileprivate func record(_ task: StubWebSocketTask) {
        tasksLock.lock(); createdTasks.append(task); tasksLock.unlock()
    }

    /// Number of authentication frames the Nth created socket sent (0-based order of creation).
    fileprivate func sentAuthenticateFrameCount(task index: Int) -> Int {
        tasksLock.lock(); let tasks = createdTasks; tasksLock.unlock()
        guard index < tasks.count else { return -1 }
        return tasks[index].sentSnapshot().filter {
            if case let .string(text) = $0 { return text.contains("\"type\":\"authenticate\"") }
            return false
        }.count
    }

    /// Polls until the Nth created socket has SENT a frame containing `text` (0-based order of
    /// creation), or the deadline passes. Deterministic replacement for sleeps: a frame on the
    /// wire is the observable that the turn reached the stage the case needs it to reach.
    fileprivate func waitUntilSent(containing text: String, inTask index: Int, deadline seconds: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            tasksLock.lock(); let tasks = createdTasks; tasksLock.unlock()
            if index < tasks.count {
                let found = tasks[index].sentSnapshot().contains {
                    if case let .string(sent) = $0 { return sent.contains(text) }
                    return false
                }
                if found { return true }
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    func currentFixture() -> String {
        defer { pendingFixture = nil }
        return pendingFixture ?? Fixture.doneOnly
    }

    func takePendingHold() -> HoldLatch? {
        guard !pendingFirstReceiveHolds.isEmpty else { return nil }
        return pendingFirstReceiveHolds.removeFirst()
    }

    func takeTokenHold() -> HoldLatch? {
        defer { pendingTokenHold = nil }
        return pendingTokenHold
    }

    func takeTokenEntered() -> Promise<Void>? {
        defer { pendingTokenEntered = nil }
        return pendingTokenEntered
    }

    var cloudBaseUrl: String { cloudConfig.baseUrl }

    func queueFixture(_ frame: Frame) {
        pendingFixture = """
            event: connected
            data: {"codec":"json"}

            event: action
            data: {"operation_id":"op","capability_version":"v1","tool":"playback","action":"resume","params":{}}

            event: done
            data: {"usage":{"input_tokens":1,"output_tokens":1}}

            """
    }

    func takeFixture() -> String {
        defer { pendingFixture = nil }
        return pendingFixture ?? Self.doneOnly
    }

    static let doneOnly = """
        event: connected
        data: {"codec":"json"}

        event: done
        data: {"usage":{"input_tokens":1,"output_tokens":1}}

        """
}
