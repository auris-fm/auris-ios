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
            admittedWorkAuthority: { signal.admittedWorkAuthority },
            hostPauseObserver: NoHostPauseObserving()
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
            successorResult.outcome, .refused,
            "the wait spanning the wake is rechecked at its resolution: the turn is refused BEFORE it transfers ownership or cancels the active turn"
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

    /// ABANDONMENT COVERAGE, NOT boundary refusal: the newer turn decides
    /// abandonment at its admission, BEFORE its own token lookup, so it can close the older
    /// lifetime while the older turn is parked — the older producer may exit at the bind guard
    /// without ever reaching the gate. What this case proves is disposition-independent: WHICHEVER
    /// way the older turn ends (boundary refusal or abandonment), the newer turn's binding
    /// survives, nothing resumes over its window, and it completes with exactly one (its own)
    /// resume. The boundary refusal itself is proven by
    /// `testBoundaryRefusalWithAnAdmittedButUnroutedSuccessor` below, which removes the
    /// abandonment race entirely.
    @MainActor
    func testSupersededTurnDoesNotResumeAudioANewerTurnOwns() async throws {
        let fencedTokenHold = HoldLatch()
        let fencedTokenEntered = Promise<Void>()
        let newerTokenHold = HoldLatch()
        let newerTokenEntered = Promise<Void>()
        // Receive-hold order = client-creation order: the fenced turn parks in the token lookup
        // before any receive, so its slot goes unused; the newer turn parks on ITS first
        // receive and stays live on its answer.
        let newerHold = HoldLatch()
        let fencedSlot = HoldLatch()
        let fixture = Fixture(
            firstReceiveHolds: [fencedSlot, newerHold],
            tokenHolds: [fencedTokenHold, newerTokenHold],
            tokenEntereds: [fencedTokenEntered, newerTokenEntered]
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "old question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await fencedTokenEntered.value() // premise: the fenced turn is parked in the token lookup

        // A WAKE supersedes the window; a NEWER turn is admitted under the new one but parks in
        // its own token lookup — it has committed NOTHING yet.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "newer", origin: originB)
        fixture.queueFixture(.done)
        let newer = Task { @MainActor in
            await sink.routeToCloud(
                request: "new question", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "newer"
            )
        }
        await newerTokenEntered.value() // premise: the newer turn is parked in ITS token lookup
        XCTAssertEqual(
            fixture.sentAuthenticateFrameCount(task: 1), 0,
            "premise: the newer turn has not committed while it waits for its credential"
        )
        XCTAssertEqual(fixture.recordingSink.pausedCount, 1, "the newer turn inherits the paused window")
        XCTAssertEqual(fixture.recordingSink.resumeCount, 0, "nobody resumes while the newer turn owns the window")

        // THE ORDERED SETTLEMENT: the fenced turn's credential resolves FIRST, so its gate runs
        // while the newer turn has still committed nothing. The gate refuses it — the newer turn
        // owns the window, so the refusal restores nothing.
        fencedTokenHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the fenced turn ends silently")
        XCTAssertEqual(fencedResult.outcome, .earlyClose, "the fenced turn dispatches nothing")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "the fenced turn sent nothing")
        XCTAssertEqual(
            sink.activeResultSocketForTesting?.requestId, "newer",
            "the newer turn's binding (installed before its lookup parked) SURVIVES the refusal"
        )
        XCTAssertEqual(fixture.recordingSink.resumeCount, 0, "the refusal must not resume over the newer turn's window")

        // Only NOW does the newer turn commit, dispatch, and answer.
        newerTokenHold.release()
        let newerLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 1, deadline: 5
        )
        XCTAssertTrue(newerLive, "premise: the newer turn must dispatch after the refusal settled")
        XCTAssertEqual(
            sink.activeResultSocketForTesting?.requestId, "newer",
            "the newer turn binds its own socket after the refusal settled"
        )
        newerHold.release()
        let newerResult = await newer.value
        XCTAssertEqual(newerResult.outcome, .completed, "the newer turn must complete untouched")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 1), 1, "premise: the newer turn dispatched exactly once")
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 1,
            "exactly one resume — the newer turn's own end-of-turn restore"
        )
    }

    /// A WAKE FENCED THE TURN AND ITS CREDENTIAL RESOLVES TO NOTHING: the transport reports
    /// `unauthorized` BEFORE the authentication-send gate, so the fence is applied at the
    /// error's consumption — the stale turn drops SILENTLY, never playing the error earcon,
    /// and restores the pause it still owns.
    @MainActor
    func testStaleTurnWithFailedTokenLookupIsDroppedSilently() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(
            tokenHold: tokenHold,
            tokenEntered: tokenEntered,
            tokenReturnsNil: [true]
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let turn = Task { @MainActor in
            await sink.routeToCloud(
                request: "question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await tokenEntered.value() // premise: parked inside the token lookup

        // A WAKE supersedes the window. No newer turn is dispatched — this is the pure-fence
        // case, so the turn still owns its pause when the lookup fails.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())

        tokenHold.release()
        let result = await turn.value
        XCTAssertEqual(
            result.response, .silent,
            "a superseded turn must never play the error earcon, even when its credential failed"
        )
        XCTAssertEqual(result.outcome, .earlyClose, "the fenced turn dispatches nothing")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "nothing was sent")
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "the drop restores the pause the fenced turn still owns"
        )
    }

    /// THE LIVE CONTROL: the same failed credential on a turn NO wake fenced keeps the genuine
    /// `unauthorized` failure — the silent handling above must not swallow a real error.
    @MainActor
    func testLiveTurnWithFailedTokenLookupKeepsTheUnauthorizedError() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(
            tokenHold: tokenHold,
            tokenEntered: tokenEntered,
            tokenReturnsNil: [true]
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let origin = signal.currentGeneration()
        manager.registerLiveOrigin(origin)
        signal.admitInFlightTurn(utteranceId: "live", origin: origin)

        let turn = Task { @MainActor in
            await sink.routeToCloud(
                request: "question", tier: .free, context: fixture.context,
                origin: origin, selection: .wakeWord, utteranceId: "live"
            )
        }
        await tokenEntered.value()

        tokenHold.release()
        let result = await turn.value
        XCTAssertEqual(
            result.response, .earcon(.error),
            "a live turn with no credential reports the failure to the user"
        )
        XCTAssertEqual(
            result.outcome, .failed(code: "unauthorized"),
            "the genuine unauthorized failure is preserved for a live turn"
        )
    }

    /// THE NON-REVERTING FENCE: a turn whose reservation was RETIRED (route change while the
    /// token lookup is parked) is refused at the gate exactly like a fenced one. Release or
    /// retirement of the records must never make a fenced turn live again.
    @MainActor
    func testRetiredTurnIsRefusedAtTheGate() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(tokenHold: tokenHold, tokenEntered: tokenEntered)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let turn = Task { @MainActor in
            await sink.routeToCloud(
                request: "question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await tokenEntered.value() // premise: parked inside the token lookup

        // A WAKE fences the turn; then a ROUTE CHANGE retires the reservation. Both records
        // moving must not let the gate pass the turn.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())
        signal.deactivateForTesting(trigger: "route changed")

        tokenHold.release()
        let result = await turn.value
        XCTAssertEqual(
            result.response, .silent,
            "a retired turn is refused like a fenced one: silently, no error earcon"
        )
        XCTAssertEqual(result.outcome, .earlyClose, "the retired turn dispatches nothing")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "nothing was sent after the retirement")
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "the turn still owned its pause when refused, so the refusal restores it"
        )
    }

    /// THE BOUNDARY REFUSAL, PROVEN: the successor is ADMITTED under the new window but never
    /// routed, so no second client exists and the abandonment race cannot close the older
    /// lifetime. The fenced turn's gate therefore RUNS: the refusal is marked, the turn ends
    /// silently having sent nothing, its own pause is restored, and the admitted successor's
    /// state is untouched — it routes and completes normally afterwards.
    @MainActor
    func testBoundaryRefusalWithAnAdmittedButUnroutedSuccessor() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(tokenHold: tokenHold, tokenEntered: tokenEntered)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "old question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await tokenEntered.value() // premise: parked inside the token lookup

        // A WAKE opens the new window; a successor is ADMITTED under it — but NOT routed, so
        // no abandonment decision can intervene.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "newer", origin: originB)

        // The fenced turn settles through its GATE.
        tokenHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the fenced turn ends silently")
        XCTAssertEqual(fencedResult.outcome, .earlyClose, "the fence refused it at the boundary")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "the fenced turn sent nothing")
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "no successor owns playback, so the gate's ownership-gated restore fires"
        )
        XCTAssertNil(
            sink.activeResultSocketForTesting,
            "the refused turn's exit retires only its own binding"
        )

        // The admitted successor routes and completes untouched by the refusal.
        fixture.queueFixture(.done)
        let newer = await sink.routeToCloud(
            request: "new question", tier: .free, context: fixture.context,
            origin: originB, selection: .wakeWord, utteranceId: "newer"
        )
        XCTAssertEqual(newer.outcome, .completed, "the admitted successor completes normally")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 1), 1, "the successor dispatched exactly once")
    }

    /// S0, THE HOP INTO THE SINK: a dispatch whose record was detached by the window change
    /// between the off-main decision and the main-actor hop ends SILENTLY when the fence
    /// refuses — never the error earcon.
    @MainActor
    func testDetachedRecordDispatchEndsSilently() async throws {
        let fixture = Fixture()
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        // The off-main decision: ownership GRANTED, record published.
        let ownership = sink.beginDispatch(utteranceId: "fenced", origin: originA)
        guard case .owner = ownership else {
            return XCTFail("premise: the dispatch must be granted before the window changes")
        }

        // A WAKE opens a new window (fencing the utterance) and the retained records detach.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())
        sink.retireRetainedDispatchesIfWindowChanged(to: signal.currentGeneration())

        let result = await sink.routeToCloud(
            request: "question", tier: .free, context: fixture.context,
            origin: originA, selection: .wakeWord, utteranceId: "fenced",
            ownership: ownership
        )
        XCTAssertEqual(
            result.response, .silent,
            "a fenced dispatch at the hop ends silently — never the error earcon"
        )
        XCTAssertEqual(result.outcome, .refused)
        XCTAssertLessThanOrEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "no socket ever submitted for the fenced dispatch")
    }

    /// S7, A NON-`unauthorized` PRE-COMMIT FAILURE: a fenced turn whose socket closes before
    /// submission surfaces `connection_lost` — the fence keys on NOT COMMITTED, so the turn
    /// drops silently and restores the pause it still owns.
    @MainActor
    func testUncommittedStaleTurnDropsSilentlyOnConnectionLost() async throws {
        let tokenHold = HoldLatch()
        let tokenEntered = Promise<Void>()
        let fixture = Fixture(tokenHold: tokenHold, tokenEntered: tokenEntered)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let turn = Task { @MainActor in
            await sink.routeToCloud(
                request: "question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await tokenEntered.value() // parked inside the token lookup

        // The wake fences the turn; then the socket dies BEFORE the gate can run.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())
        fixture.tasks[0].receiveError = URLError(.networkConnectionLost)

        tokenHold.release()
        let result = await turn.value
        XCTAssertEqual(
            result.response, .silent,
            "connection_lost on a fenced, uncommitted turn must never reach the user"
        )
        XCTAssertEqual(result.outcome, .earlyClose)
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "nothing was submitted")
        XCTAssertTrue(
            fixture.recordingSink.resumedAfterPausing,
            "the settler restores the pause the fenced turn still owns"
        )
    }

    /// S7, THE EVENTLESS END: a newer turn WINS ABANDONMENT while
    /// the older turn is parked, so the older producer exits at the bind guard — the gate never
    /// runs and no refusal is marked. The stale-uncommitted settler still applies the
    /// ownership-gated cleanup, and the newer turn's state survives untouched.
    @MainActor
    func testEventlessAbandonmentLossStillSettlesTheFencedTurn() async throws {
        let fencedTokenHold = HoldLatch()
        let fencedTokenEntered = Promise<Void>()
        let newerTokenHold = HoldLatch()
        let newerTokenEntered = Promise<Void>()
        let fencedSlot = HoldLatch()
        let newerHold = HoldLatch()
        let fixture = Fixture(
            firstReceiveHolds: [fencedSlot, newerHold],
            tokenHolds: [fencedTokenHold, newerTokenHold],
            tokenEntereds: [fencedTokenEntered, newerTokenEntered]
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "old question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await fencedTokenEntered.value() // parked inside the token lookup

        // The NEWER turn commits FIRST (its token is released immediately): its commitment wins
        // abandonment and closes the older lifetime while the older turn is still parked.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "newer", origin: originB)
        fixture.queueFixture(.done)
        let newer = Task { @MainActor in
            await sink.routeToCloud(
                request: "new question", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "newer"
            )
        }
        // The NEWER turn's ADMISSION (before its own token lookup) wins abandonment and closes
        // the older lifetime while the older turn is still parked. The newer turn parks itself.
        await newerTokenEntered.value()

        // Only NOW the older credential resolves: the bind guard finds the lifetime already
        // closed, so the gate NEVER RUNS and no refusal is marked — the stream ends without a
        // single event.
        fencedTokenHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the abandoned loser ends silently")
        XCTAssertEqual(fencedResult.outcome, .earlyClose)
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "the older turn sent nothing")
        XCTAssertEqual(
            sink.activeResultSocketForTesting?.requestId, "newer",
            "the newer turn's binding survives the older turn's settlement"
        )
        XCTAssertEqual(fixture.recordingSink.resumeCount, 0, "the settlement resumes nothing over the newer turn's window")

        // The newer turn still needs its own credential to dispatch and answer.
        newerTokenHold.release()
        let newerLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 1, deadline: 5
        )
        XCTAssertTrue(newerLive, "the newer turn dispatches normally")
        newerHold.release()
        let newerResult = await newer.value
        XCTAssertEqual(newerResult.outcome, .completed, "the newer turn completes untouched")
        XCTAssertEqual(fixture.recordingSink.resumeCount, 1, "exactly one resume — the newer turn's own restore")
    }

    /// S8, THE EAGER FENCE ON THE SINK'S MAIN ACTOR: a wake between the service's staleness
    /// check and the sink's hop leaves the capture epoch current while the fence is live —
    /// `emitBargeIn` rechecks BEFORE the claim, the hold, or any audio stop.
    @MainActor
    func testEagerBargeInRefusesAFencedUtteranceBeforeClaimOrStop() async throws {
        let priorHold = HoldLatch()
        let fixture = Fixture(firstReceiveHolds: [priorHold])
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "prior", origin: originA)
        fixture.queueFixture(.done)
        let prior = Task { @MainActor in
            await sink.routeToCloud(
                request: "first question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "prior"
            )
        }
        let priorLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(priorLive, "premise: the predecessor is live on its answer")

        // The barge-in utterance is admitted, then a WAKE fences it before the sink's hop.
        let originB = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "barge", origin: originB)
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())

        let retained = await sink.emitBargeIn(
            request: "play the next one",
            utteranceId: "barge",
            origin: originB,
            selection: .wakeWord
        )
        XCTAssertNil(retained, "a fenced utterance retains nothing")
        XCTAssertNil(
            sink.interruptionStateForTesting.heldFollowUpForTesting,
            "the follow-up hold is never taken"
        )
        XCTAssertEqual(fixture.recordingSink.pausedCount, 1, "no NEW audio stop: only the predecessor's own admission pause exists")
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 1), -1, "no second socket was ever created")

        priorHold.release()
        _ = await prior.value
    }

    /// ORDINARY EXPIRY VS THE FENCE: the window's ordinary inactivity expiry retires NOTHING —
    /// an admitted turn survives it and can still dispatch; only a wake (or another retirement
    /// trigger) fences.
    @MainActor
    func testOrdinaryExpiryDoesNotRetireAnInFlightTurn() {
        let signal = GracePeriodSignal(timeout: 30)
        signal.onWakeWordDetected()
        let origin = signal.currentGeneration()
        signal.admitInFlightTurn(utteranceId: "turn", origin: origin)

        signal.deactivateForTesting(trigger: "timeout")

        XCTAssertFalse(
            signal.isTurnSuperseded(utteranceId: "turn", origin: origin),
            "ordinary expiry must not fence admitted work"
        )
        XCTAssertEqual(
            signal.claimDispatchOwnership(capturedOrigin: origin, utteranceId: "turn"),
            origin,
            "the turn dispatches normally after ordinary expiry"
        )
    }

    /// S1 DELIVERED, THE REAL SEND: the interrupt send is PARKED IN FLIGHT,
    /// the wake lands while it is parked, and the send then completes delivered — so B's route
    /// reaches the true S1 delivered-stale branch. The hold END is recorded through the sink's
    /// injected grace-hold callback, the stop confirmation is HELD by the test's capture and
    /// delivered explicitly, and the podcast pause is never restored — before or after the
    /// delayed stop. No sleeps.
    @MainActor
    func testDeliveredInterruptEndsTheHoldImmediatelyWithoutRestoring() async throws {
        let priorHold = HoldLatch()
        // The stop-notification capture: the player's stop confirmation is DELIVERED BY THE
        // TEST, at the chosen moment, exactly as CloudAudioPlayerStopIdentityTests control it.
        let controls = CloudAudioPlayerControls()
        final class StopCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: (epoch: Int, confirm: () -> Void)?
            func hold(_ epoch: Int, _ confirm: @escaping () -> Void) {
                lock.lock(); stored = (epoch, confirm); lock.unlock()
            }
            var heldEpoch: Int? {
                lock.lock(); defer { lock.unlock() }
                return stored?.epoch
            }
            func deliver() {
                lock.lock(); let confirm = stored?.confirm; stored = nil; lock.unlock()
                confirm?()
            }
        }
        let stopCapture = StopCapture()
        let player = CloudAudioPlayer(controls: controls)
        // The capture installs only after the player has wired its controls.
        controls.setStopNotificationCapture { [stopCapture] epoch, confirm in
            stopCapture.hold(epoch, confirm)
        }
        let fixture = Fixture(
            firstReceiveHolds: [priorHold], withPlaybackHolds: true, audioPlayer: player
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "prior", origin: originA)
        fixture.queueFixture(.done)
        let prior = Task { @MainActor in
            await sink.routeToCloud(
                request: "first question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "prior"
            )
        }
        let priorLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(priorLive, "premise: the predecessor is live and owns the paused window")
        XCTAssertEqual(fixture.recordingSink.pausedCount, 1, "premise: the predecessor paused playback")

        // B is admitted and routes into the interrupt send, which PARKS mid-flight.
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "barge", origin: originB)
        let interruptGate = Gate()
        let interruptEntered = Promise<Void>()
        fixture.tasks[0].holdInterruptSendUntilReleased(interruptGate, entered: interruptEntered)

        let barge = Task { @MainActor in
            await sink.routeToCloud(
                request: "play the next one", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "barge"
            )
        }
        // B's own grace hold mints at its admitted dispatch, BEFORE the interrupt send parks.
        let bargeMinted = await fixture.waitUntil(timeout: 5) { fixture.holdJournal.beginCount() == 2 }
        XCTAssertTrue(bargeMinted, "premise: B's hold began")
        let bargeHold = try XCTUnwrap(fixture.holdJournal.lastBegun(), "B's hold token")
        _ = await interruptEntered.value() // premise: the interrupt send is parked in flight

        // THE WAKE LANDS WHILE THE SEND IS IN FLIGHT, then the send completes delivered.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())
        interruptGate.release()

        let result = await barge.value
        XCTAssertEqual(result.response, .silent, "the fenced delivered interrupt ends silently")
        XCTAssertEqual(result.outcome, .refused)
        XCTAssertNil(
            sink.pendingHoldReleaseEpochForTesting,
            "S1 delivered cleanup must never defer through the restore-carrying slot"
        )
        XCTAssertTrue(
            fixture.tasks[0].sentTextFrames.contains { $0.contains("\"interrupt\"") },
            "premise: the interrupt frame was recorded on the live socket"
        )
        // THE STOP was requested and its confirmation is HELD by the capture: the player's
        // cancel routes its stop notification through the test-installed capture, so the
        // delivery moment is the test's, not a sleep's.
        let fencedAtSignal = signal.isTurnSuperseded(utteranceId: "barge", origin: originB)
        let held = await fixture.waitUntil(timeout: 5) { stopCapture.heldEpoch != nil }
        XCTAssertTrue(
            held,
            "the delivered interrupt's stop must sit in the test's capture; "
            + "fenced=\(fencedAtSignal) "
            + "begins=\(fixture.holdJournal.beginsSnapshot()) ends=\(fixture.holdJournal.endsSnapshot()) "
            + "outcome=\(result.outcome)"
        )

        // THE HOLD ENDED IMMEDIATELY — B's own hold released through the injected callback,
        // observed while the stop confirmation is still HELD by the capture.
        XCTAssertEqual(
            fixture.holdJournal.ends(of: bargeHold), 1,
            "the hold-only end fires the injected callback the moment the fence lands"
        )

        // THE DELAYED STOP, controlled and OBSERVED: the test delivers the held confirmation
        // and waits on the player's confirmed identity.
        let heldEpoch = stopCapture.heldEpoch ?? -1
        stopCapture.deliver()
        let confirmed = await fixture.waitUntil(timeout: 5) {
            player.confirmedStopEpoch() >= heldEpoch
        }
        XCTAssertTrue(confirmed, "the delayed stop must confirm through the player's identity")

        // Even AFTER the stop confirms, the podcast pause was never restored: the hold-only
        // end carries no restore, and no later path resumes over the predecessor's window.
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 0,
            "the immediate hold-only end must never restore the podcast pause"
        )

        priorHold.release()
        _ = await prior.value
    }

    /// S1 AFTER ADOPTION: unlike the bridge cases (where the fence
    /// drops the turn before the sink ever adopts its early connection, and the held connection
    /// is replaced by the next open), here B ENTERS THE SINK with its tagged connection. The
    /// sink ADOPTS it, B's interrupt send is parked, B is fenced, and B's own socket CLOSES —
    /// the janitor defer — with no later open and no successor inheriting it.
    @MainActor
    func testS1AfterAdoptionClosesTheAdoptedEarlyConnection() async throws {
        let priorHold = HoldLatch()
        let fixture = Fixture(firstReceiveHolds: [priorHold])
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "prior", origin: originA)
        fixture.queueFixture(.done)
        let prior = Task { @MainActor in
            await sink.routeToCloud(
                request: "first question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "prior"
            )
        }
        let priorLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 0, deadline: 5
        )
        XCTAssertTrue(priorLive, "premise: the predecessor is live and owns the paused window")

        // B's early connection opens and is claimed by B's utterance — the REAL admission
        // sequence (tag minted at trailing silence, claim at admission).
        let tag = CloudRouteSink.mintEarlyConnectionTag()
        let opened = sink.beginEarlyConnection(tag: tag)
        XCTAssertEqual(opened, tag, "the connection opens for B")
        sink.claimEarlyConnection(tag: tag, utteranceId: "barge")
        XCTAssertEqual(fixture.tasks.count, 2, "the early connection is its own socket")

        // B routes into the interrupt send, which PARKS mid-flight.
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "barge", origin: originB)
        let interruptGate = Gate()
        let interruptEntered = Promise<Void>()
        fixture.tasks[0].holdInterruptSendUntilReleased(interruptGate, entered: interruptEntered)

        let barge = Task { @MainActor in
            await sink.routeToCloud(
                request: "play the next one", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "barge"
            )
        }
        _ = await interruptEntered.value() // premise: the interrupt send is parked in flight

        // THE WAKE lands while the send is in flight; the send completes delivered.
        signal.onWakeWordDetected()
        manager.registerLiveOrigin(signal.currentGeneration())
        interruptGate.release()

        let result = await barge.value
        XCTAssertEqual(result.response, .silent, "the fenced turn ends silently")
        XCTAssertEqual(result.outcome, .refused)
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 1), 0, "B sent nothing on its connection")

        // THE ADOPTED CONNECTION CLOSES — B's own socket is cancelled by the sink's janitor,
        // and NO later open replaces it: the socket count never grows past the early
        // connection, and the sink holds no connection for a successor to inherit.
        let earlySocket = fixture.tasks[1]
        let closed = await fixture.waitUntil(timeout: 5) { earlySocket.cancelled != nil }
        XCTAssertTrue(closed, "the adopted connection must close on the fenced turn's exit")
        XCTAssertEqual(fixture.tasks.count, 2, "no subsequent open created a replacement socket")
        XCTAssertFalse(
            sink.hasEarlyConnectionForTesting,
            "no successor inherits the fenced turn's connection"
        )

        priorHold.release()
        _ = await prior.value
    }

    /// EVENTLESS EXIT SETTLES THROUGH THE ONE SETTLER: the loop-end
    /// uncommitted branch and the gate's boundary branch are SEPARATE dispositions — the
    /// eventless exit must go through the same ownership-gated settler, restoring only what the
    /// stale turn still owns. The abandonment this exit depends on is OBSERVED here, on the
    /// predecessor's own socket, so the case cannot pass with the eager step doing nothing.
    @MainActor
    func testEventlessExitSettlesThroughTheOneSettler() async throws {
        let fencedTokenHold = HoldLatch()
        let fencedTokenEntered = Promise<Void>()
        let newerTokenHold = HoldLatch()
        let newerTokenEntered = Promise<Void>()
        let fencedSlot = HoldLatch()
        let newerHold = HoldLatch()
        let fixture = Fixture(
            firstReceiveHolds: [fencedSlot, newerHold],
            tokenHolds: [fencedTokenHold, newerTokenHold],
            tokenEntereds: [fencedTokenEntered, newerTokenEntered]
        )
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "old question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await fencedTokenEntered.value() // parked in the token lookup, owning the paused window

        // A WAKE fences the older turn; a newer turn's dispatch decision wins abandonment —
        // but is cancelled INSIDE the admission barrier, before it ever takes ownership.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "newer", origin: originB)
        fixture.queueFixture(.done)
        let newer = Task { @MainActor in
            await sink.routeToCloud(
                request: "new question", tier: .free, context: fixture.context,
                origin: originB, selection: .wakeWord, utteranceId: "newer"
            )
        }
        await newerTokenEntered.value() // premise: the newer turn passed admission and parked

        // The older credential resolves: the bind guard finds the lifetime closed — the gate
        // never runs, no refusal is marked, and the eventless exit settles through the SAME
        // ownership-gated settler (ownership now belongs to the newer turn, so it restores
        // nothing and resumes nothing over the newer window).
        fencedTokenHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the abandoned loser ends silently")
        XCTAssertEqual(fencedResult.outcome, .earlyClose)
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "the older turn sent nothing")
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 0,
            "the settlement resumes nothing over the newer turn's window"
        )
        newerTokenHold.release()
        let newerLive = await fixture.waitUntilSent(
            containing: "\"type\":\"authenticate\"", inTask: 1, deadline: 5
        )
        XCTAssertTrue(newerLive, "the newer turn dispatches normally after the older turn settled")
        newerHold.release()
        let newerResult = await newer.value
        XCTAssertEqual(newerResult.outcome, .completed, "the newer turn completes untouched")
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 1,
            "exactly one resume — the newer turn's own end-of-turn restore"
        )
    }

    /// EVENTLESS ABANDONMENT, STALE TURN STILL OWNS THE PAUSE: the EAGER
    /// barge-in path abandons A's PRE-AUTH socket — no ownership transfer has happened, so A
    /// still owns the paused window when its bind guard exits eventlessly. The settler must
    /// restore A's pause EXACTLY ONCE, and A must send nothing.
    @MainActor
    func testEventlessAbandonmentRestoresThePauseTheStaleTurnStillOwns() async throws {
        let fencedTokenHold = HoldLatch()
        let fencedTokenEntered = Promise<Void>()
        let fixture = Fixture(tokenHold: fencedTokenHold, tokenEntered: fencedTokenEntered)
        let signal = fixture.signal
        let manager = fixture.manager
        let sink = fixture.sink

        signal.onWakeWordDetected()
        let originA = signal.currentGeneration()
        manager.registerLiveOrigin(originA)
        signal.admitInFlightTurn(utteranceId: "fenced", origin: originA)

        let fenced = Task { @MainActor in
            await sink.routeToCloud(
                request: "old question", tier: .free, context: fixture.context,
                origin: originA, selection: .wakeWord, utteranceId: "fenced"
            )
        }
        await fencedTokenEntered.value() // parked in the token lookup, owning the paused window

        // A WAKE fences the older turn; B's EAGER barge-in then abandons A's pre-auth socket —
        // no successor was ever admitted, so no ownership transfer happened.
        signal.onWakeWordDetected()
        let originB = signal.currentGeneration()
        manager.registerLiveOrigin(originB)
        signal.admitInFlightTurn(utteranceId: "barge", origin: originB)
        // OBSERVE THE ABANDONMENT ITSELF: the socket's abandon hook is the
        // ONE decision point `interruptPriorTurn` consults before it would ever send an
        // interrupt on a pre-auth socket. Wrapping the production hook proves the eager step
        // actually REACHED and PERFORMED the abandonment — the asserts below cannot pass
        // because the eager step did nothing.
        final class AbandonObservation: @unchecked Sendable {
            let lock = NSLock()
            var fired = false
            var productionAnswer: Bool?
        }
        let observation = AbandonObservation()
        guard let abandonedSocket = sink.activeResultSocketForTesting else {
            XCTFail("premise: the parked turn's socket is bound")
            fencedTokenHold.release()
            return
        }
        // The production hook is REQUIRED: defaulting a missing hook to `true`
        // would report success through the very fence the wrapper exists to observe.
        guard let productionHook = abandonedSocket.abandonBeforeAuthenticationHook else {
            XCTFail("premise: the production abandonment hook must be present to wrap")
            fencedTokenHold.release()
            return
        }
        abandonedSocket.abandonBeforeAuthenticationHook = { [observation, productionHook] in
            observation.lock.lock(); observation.fired = true; observation.lock.unlock()
            let answer = productionHook()
            observation.lock.lock(); observation.productionAnswer = answer; observation.lock.unlock()
            return answer
        }
        let eager = await sink.emitBargeIn(
            request: "play the next one",
            utteranceId: "barge",
            origin: originB,
            selection: .wakeWord
        )
        XCTAssertNil(
            eager,
            "the abandoned predecessor hands B nothing to hold: it proceeds as a fresh turn"
        )
        observation.lock.lock(); let abandonedFired = observation.fired
        let productionAnswer = observation.productionAnswer
        observation.lock.unlock()
        XCTAssertTrue(
            abandonedFired,
            "the eager step consulted and performed the abandonment on A's socket"
        )
        XCTAssertEqual(
            productionAnswer, true,
            "the production abandonment decision answered TRUE: A was closed before its auth send"
        )
        XCTAssertEqual(fixture.recordingSink.pausedCount, 1, "B's eager step takes no pause of its own")

        // The older credential resolves: the bind guard finds the lifetime abandoned — the gate
        // never runs, and the settler restores the pause A still owned.
        fencedTokenHold.release()
        let fencedResult = await fenced.value
        XCTAssertEqual(fencedResult.response, .silent, "the abandoned loser ends silently")
        XCTAssertEqual(fencedResult.outcome, .earlyClose)
        XCTAssertEqual(fixture.sentAuthenticateFrameCount(task: 0), 0, "A sent nothing")
        XCTAssertEqual(
            fixture.recordingSink.resumeCount, 1,
            "the settler restores the pause the stale turn still owned — exactly once"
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
            dispatchAdmissionBoundary: { signal.markTurnDispatched(utteranceId: $0) },
            hostPauseObserver: NoHostPauseObserving()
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
    var currentTime: TimeInterval = 0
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
    var currentTime: TimeInterval = 0
    private var playing = true

    func pause() -> VoiceResponse {
        lock.lock(); playing = false; pausedCount += 1; lock.unlock()
        return VoiceResponse.silent
    }
    func resume() -> VoiceResponse {
        lock.lock(); playing = true; resumeCount += 1; lock.unlock()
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

/// Same park, but the lookup FAILS once released: the deterministic control for a credential
/// that resolves to nothing after a wake fenced the turn.
private final class NilLatchedTokenProvider: CloudTokenProviding {
    private let latch: HoldLatch
    private let entered: Promise<Void>

    init(latch: HoldLatch, entered: Promise<Void>) {
        self.latch = latch
        self.entered = entered
    }

    func token() async -> String? {
        entered.resolve(())
        await latch.waitUntilReleased()
        return nil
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
        guard let park = owner?.takeTokenPark() else { return nil }
        return park.returnsNil
            ? NilLatchedTokenProvider(latch: park.hold, entered: park.entered)
            : LatchedTokenProvider(latch: park.hold, entered: park.entered)
    }
    func record(_ task: StubWebSocketTask) { owner?.record(task) }
}

private final class Fixture {
    enum Frame { case done, endWithoutTerminal, error(String) }

    private let defaults: UserDefaults
    let cloudConfig: CloudConfig
    let signal: GracePeriodSignal
    let manager: CloudConversationManager
    let sink: CloudRouteSink
    let context: PlaybackContext
    let recordingSink = RecordingPlaybackSink()
    /// Token-provider queue, in client-creation order: each entry parks that client's lookup
    /// until released; `returnsNil` makes the lookup fail AFTER the release.
    private struct TokenPark { let hold: HoldLatch; let entered: Promise<Void>; let returnsNil: Bool }
    private var pendingTokenParks: [TokenPark] = []
    /// The stub sockets the factory created, in creation order (one client per route call).
    private let tasksLock = NSLock()
    private var createdTasks: [StubWebSocketTask] = []
    private var pendingFixture: String?
    private var pendingFirstReceiveHolds: [HoldLatch] = []
    /// Grace playback-hold observation (the sink's INJECTED begin/end callbacks): each begin
    /// mints a token for the turn's generation; each end records the token that stopped holding.
    final class HoldJournal: @unchecked Sendable {
        private let lock = NSLock()
        private var begins: [Int] = []
        private var begunTokens: [GracePeriodSignal.PlaybackHoldToken] = []
        private var ends: [GracePeriodSignal.PlaybackHoldToken] = []
        func begin(_ generation: Int) -> GracePeriodSignal.PlaybackHoldToken {
            let token = GracePeriodSignal.PlaybackHoldToken(generation: generation)
            lock.lock(); begins.append(generation); begunTokens.append(token); lock.unlock()
            return token
        }
        func end(_ token: GracePeriodSignal.PlaybackHoldToken?) {
            lock.lock(); if let token { ends.append(token) }; lock.unlock()
        }
        func ends(of token: GracePeriodSignal.PlaybackHoldToken) -> Int {
            lock.lock(); defer { lock.unlock() }
            return ends.filter { $0 === token }.count
        }
        func beginCount() -> Int {
            lock.lock(); defer { lock.unlock() }
            return begunTokens.count
        }
        func beginsSnapshot() -> [Int] {
            lock.lock(); defer { lock.unlock() }
            return begins
        }
        func endsSnapshot() -> [Int] {
            lock.lock(); defer { lock.unlock() }
            return ends.map(\.generation)
        }
        func lastBegun() -> GracePeriodSignal.PlaybackHoldToken? {
            lock.lock(); defer { lock.unlock() }
            return begunTokens.last
        }
    }
    let holdJournal = HoldJournal()
    /// The sink's answer player, when the case needs to control stop confirmation.
    let audioPlayer: CloudAudioPlayer?

    init(firstReceiveHold: HoldLatch? = nil, firstReceiveHolds: [HoldLatch] = [], tokenHold: HoldLatch? = nil, tokenEntered: Promise<Void>? = nil, tokenHolds: [HoldLatch] = [], tokenEntereds: [Promise<Void>] = [], tokenReturnsNil: [Bool] = [], withPlaybackHolds: Bool = false, audioPlayer: CloudAudioPlayer? = nil) {
        self.audioPlayer = audioPlayer
        pendingFirstReceiveHolds = firstReceiveHolds + (firstReceiveHold.map { [$0] } ?? [])
        var parks: [TokenPark] = []
        let holds = (tokenHold.map { [$0] } ?? []) + tokenHolds
        let entereds = (tokenEntered.map { [$0] } ?? []) + tokenEntereds
        for (index, hold) in holds.enumerated() {
            let entered = index < entereds.count ? entereds[index] : Promise<Void>()
            parks.append(TokenPark(hold: hold, entered: entered, returnsNil: index < tokenReturnsNil.count ? tokenReturnsNil[index] : false))
        }
        pendingTokenParks = parks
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
            audioPlayer: audioPlayer,
            playbackSink: recordingSink,
            fingerprintMapper: StubFingerprintMapper(),
            playbackPositionMs: { 0 },
            cloudPlaybackContextState: CloudPlaybackContextState(),
            conversationManager: manager,
            onGracePlaybackHoldBegin: withPlaybackHolds ? { [holdJournal] origin in
                holdJournal.begin(origin ?? -1)
            } : nil,
            onGracePlaybackHoldEnd: withPlaybackHolds ? { [holdJournal] token in
                holdJournal.end(token)
            } : nil,
            admittedWorkAuthority: { [signal] in signal.admittedWorkAuthority },
            dispatchAdmissionBoundary: { [signal] in signal.markTurnDispatched(utteranceId: $0) },
            hostPauseObserver: NoHostPauseObserving()
        )
        fixtureProviderBox.owner = self
    }

    /// The Nth created socket (0-based), for direct controls such as injecting a receive error.
    fileprivate var tasks: [StubWebSocketTask] {
        tasksLock.lock(); defer { tasksLock.unlock() }
        return createdTasks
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
    /// Polls a synchronous condition to a deadline — the deterministic replacement for sleeps.
    fileprivate func waitUntil(timeout seconds: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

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

    fileprivate func takeTokenPark() -> (hold: HoldLatch, entered: Promise<Void>, returnsNil: Bool)? {
        tasksLock.lock(); defer { tasksLock.unlock() }
        guard !pendingTokenParks.isEmpty else { return nil }
        let park = pendingTokenParks.removeFirst()
        return (park.hold, park.entered, park.returnsNil)
    }

    var cloudBaseUrl: String { cloudConfig.baseUrl }

    func queueFixture(_ frame: Frame) {
        switch frame {
        case .done:
            pendingFixture = """
                event: connected
                data: {"codec":"json"}

                event: action
                data: {"operation_id":"op","capability_version":"v1","tool":"playback","action":"resume","params":{}}

                event: done
                data: {"usage":{"input_tokens":1,"output_tokens":1}}

                """
        case let .error(code):
            pendingFixture = """
                event: connected
                data: {"codec":"json"}

                event: error
                data: {"code":"\(code)","message":""}

                """
        case .endWithoutTerminal:
            pendingFixture = """
                event: connected
                data: {"codec":"json"}

                """
        }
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
