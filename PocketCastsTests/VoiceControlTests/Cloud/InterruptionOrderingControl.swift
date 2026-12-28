import PocketCastsUtils
import XCTest
@testable import podcasts

/// INTERRUPTION CONTRACT — BOTH ORDERINGS, WITH OUTBOUND SUBMISSION COUNTS
/// (`docs/specs/cloud-assistant.md` → Interruption; spec ruling c5fe3416).
///
/// The contract requires the client to:
///
///   * send `interrupt` on the prior turn's STILL-OPEN socket, while awaiting that turn's terminal
///     (the server ignores a post-terminal interrupt, so this is a one-shot send with no retry);
///   * treat that turn's terminal as the acknowledgement — `done` even with `completed` — and never
///     wait for a second terminal or reopen the old socket;
///   * submit the retained follow-up ONCE, on its OWN socket, after acknowledgement;
///   * DISCARD the retained follow-up if a refusal arrives first, retaining the pending report;
///   * attach the pending `interrupts` report to the NEXT turn's authentication frame, where the
///     server applies it before model input.
///
/// These controls count OUTBOUND SUBMISSIONS from the socket the client actually used, because
/// "the outcome was not completed" cannot distinguish "nothing was resubmitted" from "something was
/// resubmitted and also failed" — the defect earlier review found in the first version of the
/// refusal control.
///
/// Layer: the REAL `CloudRouteSink` on the REAL `CloudRouteClient` over the stubbed transport, plus
/// the state machine that carries the follow-up across turns. `VoiceControlService.submitRetained…
/// FollowUpIfAny` is the production bridge from acknowledgement to submission; it is not executed
/// here (see the limit note on `testAcknowledgedFollowUpIsReleasedExactlyOnce`).
final class InterruptionOrderingControl: SocketCapturingTestCase {

    // MARK: - Onset-claimed emissions settle without a held follow-up

    /// An ONSET barge-in claims the interrupt emission BEFORE recognition has routed anything, so
    /// the interrupted turn can reach its terminal (or its send can fail) while NOTHING is held.
    /// The claim is a single slot: if settlement skipped claim-free turns, every later turn's
    /// `claimInterruptEmission` would be refused forever and no later turn could ever be
    /// interrupted — e.g. after one locally handled utterance between the onset and the next
    /// cloud answer.
    @MainActor
    func testAnOnsetClaimedEmissionSettlesWhenTheTerminalArrivesBeforeAnyFollowUpIsHeld() {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-a"),
            "premise: the onset claim is the first and only claim")
        // The turn's own terminal arrives; no follow-up was ever held (nothing was recognized).
        XCTAssertNil(state.recordTerminalAcknowledgement(forRequestId: "u-a"),
            "no follow-up is released, but the claim must still settle")
        // A later turn interrupts a later live turn: the freed slot must admit the claim.
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-b"),
            "the settled claim must not lock out later interruptions")
    }

    @MainActor
    func testAnOnsetClaimedEmissionFreesTheSlotWhenTheSendFailsBeforeAnyFollowUpIsHeld() {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-a"))
        // The onset send never left the client; no follow-up is held.
        state.releaseUnsentHold(forRequestId: "u-a")
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-b"),
            "an unsent claim gives up the slot (without resolving the turn)")
        // The interrupted turn itself was never settled, so a claim for IT still works too.
        state.releaseUnsentHold(forRequestId: "u-b")
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-a"),
            "an unsent turn is not resolved: it may be interrupted again")
    }

    private var playback: InterruptPlaybackSink!
    private var mapper: EmptyInterruptionMapper!
    private var contextState: CloudPlaybackContextState!
    private var analytics: InterruptAnalytics!
    private var voiceAnalytics: VoiceAnalytics!
    private var defaults: UserDefaults!
    private var suiteName: String!

    private static let origin = 1

    override func setUp() {
        super.setUp()
        playback = InterruptPlaybackSink()
        mapper = EmptyInterruptionMapper()
        contextState = CloudPlaybackContextState()
        analytics = InterruptAnalytics()
        voiceAnalytics = VoiceAnalytics(analytics: analytics)
        suiteName = "interruption_ordering_\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("https://cloud.test", forKey: CloudConfig.baseURLKey)
    }

    override func tearDown() {
        CloudRouteTestURLProtocol.reset()
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A sink sharing `state` — the SAME instance a second turn uses, which is what makes the
    /// cross-turn retention real rather than per-turn fiction.
    ///
    /// `prepareTask` reaches each new socket; `holdGate` parks EVERY turn's `receive` so a prior
    /// turn stays genuinely IN FLIGHT (open socket, live token) while a successor starts. Without
    /// that, `activeResultSocket` and `activeTurn` are nil, the sink takes the "no transport to
    /// interrupt" branch, and a control that claims to exercise interruption ordering is
    /// exercising nothing — measured, then fixed, in this file.
    private let transportTasksLock = NSLock()
    private var capturedTransportTasksStorage: [StubWebSocketTask] = []
    /// Transport tasks in factory order: index 0 is the first turn, index 1 the second.
    /// Lock-guarded: the factory runs on the sink's routing tasks, the assertions on the test task.
    private var capturedTransportTasks: [StubWebSocketTask] {
        get { transportTasksLock.lock(); defer { transportTasksLock.unlock() }; return capturedTransportTasksStorage }
        set { transportTasksLock.lock(); capturedTransportTasksStorage = newValue; transportTasksLock.unlock() }
    }

    private func makeSink(
        state: CloudInterruptionState,
        gate: Gate? = nil,
        firstReceiveOnly: HoldLatch? = nil,
        acknowledgementTimeout: TimeInterval? = nil,
        staleBySupersession: (() -> Bool)? = nil,
        fixture: @escaping () -> String
    ) -> CloudRouteSink {
        let cloudConfig = CloudConfig(defaults: defaults)
        return CloudRouteSink(
            clientFactory: {
                let built = CloudRouteClient.stubbed(
                    baseURL: cloudConfig.baseUrl,
                    fixture: fixture(),
                    prepareTask: { task in
                        if let gate { task.holdUntilReleased(gate) }
                        if let firstReceiveOnly { task.holdFirstReceiveUntilReleased(firstReceiveOnly) }
                    }
                )
                self.capturedTask = built.task
                self.transportTasksLock.lock()
                self.capturedTransportTasksStorage.append(built.task)
                self.transportTasksLock.unlock()
                return built.client
            },
            isConfigured: { !cloudConfig.baseUrl.isEmpty },
            playbackSink: playback,
            fingerprintMapper: mapper,
            playbackPositionMs: { self.playback.positionMs },
            cloudPlaybackContextState: contextState,
            analytics: voiceAnalytics,
            rendersStructuredResults: false,
            routeHintProvider: { nil },
            interruptionAcknowledgementTimeout: acknowledgementTimeout
                ?? CloudRouteSink.interruptionAcknowledgementTimeout,
            conversationManager: {
                let manager = CloudConversationManager()
                manager.registerLiveOrigin(Self.origin)
                return manager
            }(),
            interruptionState: state,
            admittedWorkAuthority: staleBySupersession.map { stale -> () -> GracePeriodSignal.AdmittedWorkAuthority? in
                let authority = GracePeriodSignal.AdmittedWorkAuthority(
                    isAdmittedWork: { _, _ in true },
                    hasAdmittedWork: { _ in true },
                    isStaleBySupersession: { _, _ in stale() }
                )
                return { authority }
            },
            hostPauseObserver: NoHostPauseObserving()
        )
    }

    private func sampleContext() -> PlaybackContext {
        PlaybackContext(
            episodeId: "ep",
            podcastId: "pod",
            referencePositionMs: 1_000,
            clientPositionMs: 1_100,
            recentReferencePositions: [],
            previousReferencePositionMs: nil
        )
    }

    /// `event:`/`data:` fixture with a `done` terminal.
    private var doneFixture: String {
        """
        event: done
        data: {"usage":{"input_tokens":1,"output_tokens":1}}

        """
    }

    private var refusalFixture: String {
        """
        event: error
        data: {"code":"invalid_request","message":"interrupt does not reference the active turn"}

        """
    }

    /// Whether the FIRST captured transport has actually sent its interrupt frame. Read through
    /// the captured task, not the rebindable `capturedTask`, so a later turn's registration cannot
    /// move the observation.
    private var firstSocketSentInterrupt: Bool {
        capturedTransportTasks.first?.sentInterrupt ?? false
    }

    /// Poll a main-actor condition. Returns whether it became true, so a control can fail on the
    /// premise instead of hanging.
    @discardableResult
    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    // MARK: - The state machine under test (unit level)

    /// THE BINDING (reviewer ff00457c item 2): a terminal for a turn OTHER than the interrupted one
    /// must not release the follow-up. The earlier version released whenever anything was held, so
    /// an unrelated turn's success authorised a follow-up the user had addressed elsewhere.
    func testATerminalForAnUnrelatedTurnReleasesNothing() {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "turn-A"))
        XCTAssertTrue(state.hold(request: "next one", utteranceId: "u-2", origin: 1, forRequestId: "turn-A"))

        XCTAssertNil(
            state.recordTerminalAcknowledgement(forRequestId: "turn-B"),
            "turn B's terminal must not release the follow-up held for turn A"
        )
        XCTAssertEqual(
            state.heldFollowUpForTesting?.utteranceId, "u-2",
            "the follow-up must still be held for A after B settled"
        )

        // And A's own terminal does release it, exactly once.
        let released = state.recordTerminalAcknowledgement(forRequestId: "turn-A")
        XCTAssertEqual(released?.interruptedRequestId, "turn-A")
        XCTAssertNil(
            state.recordTerminalAcknowledgement(forRequestId: "turn-A"),
            "a second terminal for A must not release the same follow-up again"
        )
    }

    /// SEQUENTIAL INTERRUPTIONS (reviewer item 3): resolving one must not lock out the next.
    func testACompletedInterruptionDoesNotBlockTheNextOne() {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "turn-A"))
        XCTAssertTrue(state.hold(request: "a-follow", utteranceId: "u-a", origin: 1, forRequestId: "turn-A"))
        XCTAssertNotNil(state.recordTerminalAcknowledgement(forRequestId: "turn-A"))

        // A NEW interruption, after the first resolved: this is the case a single "released" slot
        // made permanently impossible.
        XCTAssertTrue(
            state.claimInterruptEmission(forRequestId: "turn-B"),
            "a later turn must still be interruptible after an earlier interruption resolved"
        )
        XCTAssertTrue(state.hold(request: "b-follow", utteranceId: "u-b", origin: 1, forRequestId: "turn-B"))
        XCTAssertNotNil(state.recordTerminalAcknowledgement(forRequestId: "turn-B"))

        // And a THIRD, after a refusal in between.
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "turn-C"))
        XCTAssertTrue(state.hold(request: "c-follow", utteranceId: "u-c", origin: 1, forRequestId: "turn-C"))
        XCTAssertTrue(
            state.recordRefusal(
                forRequestId: "turn-C",
                retainingReport: .init(requestId: "turn-C", playbackPositionMs: nil)
            )
        )
        XCTAssertTrue(
            state.claimInterruptEmission(forRequestId: "turn-D"),
            "a refusal must not lock out later interruptions either"
        )
    }

    /// A refusal for an unrelated turn must not overwrite the pending report with its own id.
    func testRefusalForAnUnrelatedTurnRetainsNothingAndKeepsTheRealReport() {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "turn-A"))
        XCTAssertTrue(state.hold(request: "a-follow", utteranceId: "u-a", origin: 1, forRequestId: "turn-A"))

        XCTAssertFalse(
            state.recordRefusal(
                forRequestId: "turn-B",
                retainingReport: .init(requestId: "turn-B", playbackPositionMs: nil)
            ),
            "a refusal for a turn that was never interrupted is not an interruption refusal"
        )
        XCTAssertEqual(
            state.pendingReportForTesting?.requestId, nil,
            "no report may be invented for an unrelated refusal"
        )
    }

    /// REPORT DURABILITY (reviewer item 4): taking the report does NOT consume it; only an
    /// explicit confirmation after the frame actually left does. A failed connection therefore
    /// cannot destroy the correction.
    func testTakingTheReportDoesNotConsumeItUntilTheFrameLeft() {
        let state = CloudInterruptionState()
        state.recordPendingReport(.init(requestId: "turn-A", playbackPositionMs: nil, conversationId: "conv"))

        let taken = state.takePendingReport()
        XCTAssertEqual(taken?.requestId, "turn-A", "premise: a report is available")
        XCTAssertTrue(
            state.hasPendingReport,
            "a taken report must SURVIVE a failed attempt so a later turn can still carry it"
        )

        // A confirmation for a DIFFERENT turn must not clear it (identity-checked).
        state.confirmReportAttached(requestId: "some-other-turn")
        XCTAssertTrue(state.hasPendingReport, "a confirmation for another turn must not consume it")

        state.confirmReportAttached(requestId: "turn-A")
        XCTAssertFalse(state.hasPendingReport, "the confirmation for the carried report consumes it")
    }

    // MARK: - Ordering 1: acknowledgement first

    /// ACKNOWLEDGEMENT-FIRST, through the real sink: the prior turn's `done` releases the retained
    /// follow-up, and the next turn submits it on its own socket.
    ///
    /// The count that matters here is on the SECOND turn's socket: exactly one `authenticate` frame
    /// carrying the retained utterance's identity. A second submission would show as two.
    func testAcknowledgementFirstSubmitsTheFollowUpOnceOnItsOwnSocket() async {
        let state = CloudInterruptionState()
        // Arm the interruption as the production emit point would: one shot claimed, follow-up held.
        // The sink's `done` for turn B is B's terminal. With the request binding in place, that
        // terminal resolves only a follow-up held FOR B — which is what the production emit point
        // records (it holds the interrupting utterance against the turn it interrupted).
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-turn-b"))
        XCTAssertTrue(state.hold(request: "play the next one", utteranceId: "u-followup", origin: Self.origin, forRequestId: "u-turn-b"))

        // Turn B runs on its own socket and reaches `done` — the acknowledgement for the turn it
        // interrupted, handled by the sink's `done` branch.
        let sink = makeSink(state: state) { self.doneFixture }
        let result = await sink.routeToCloud(
            request: "what about the second one",
            tier: .free,
            context: sampleContext(),
            origin: Self.origin,
            selection: .followUp,
            utteranceId: "u-turn-b"
        )
        XCTAssertEqual(result.outcome, .completed, "premise: turn B completed normally")

        // The acknowledgement released the follow-up exactly once.
        let released = await MainActor.run { sink.takeReleasedInterruptionFollowUp() }
        XCTAssertEqual(released?.request, "play the next one", "the retained follow-up must be released by the acknowledgement")
        XCTAssertEqual(released?.utteranceId, "u-followup")
        let again = await MainActor.run { sink.takeReleasedInterruptionFollowUp() }
        XCTAssertNil(again, "the follow-up must be handed out once, so it cannot be submitted twice")

        // SUBMISSION COUNT on turn B's own socket: one authenticate frame, nothing more.
        let frames = capturedTask?.sentTextFrames ?? []
        let authFrames = frames.filter { $0.contains("\"authenticate\"") }
        XCTAssertEqual(
            authFrames.count, 1,
            "turn B must submit exactly one authenticate frame on its own socket; got \(frames.count) frames total"
        )
        XCTAssertEqual(frames.count, 1, "no additional submission on turn B's socket: \(frames)")
    }

    // MARK: - Ordering 2: refusal first

    /// REFUSAL-FIRST, through the real sink: the refusal discards the retained follow-up and
    /// retains the report, and NOTHING is submitted for the follow-up.
    func testRefusalFirstDiscardsAndSubmitsNothing() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        // The prior turn's stream PARKS on its first receive until the interrupt has left, so
        // the `invalid_request` refusal is served by a transport that is genuinely in flight -
        // the refusal the contract describes, not a transport death.
        let refusalPark = HoldLatch()
        let sink = makeSink(state: state, gate: gate, firstReceiveOnly: refusalPark) {
            self.refusalFixture
        }

        // PRIOR TURN, GENUINELY IN FLIGHT: its socket is open and its token is live while the
        // successor starts. This is the only configuration in which the sink's interruption path
        // runs at all; without it the control below would pass by never interrupting anything.
        let prior = Task {
            await sink.routeToCloud(
                request: "prior question",
                tier: .free,
                context: self.sampleContext(),
                origin: Self.origin,
                selection: .followUp,
                utteranceId: "u-turn-a"
            )
        }
        // THE PREMISE IS THE TRANSPORT'S REGISTRATION, not the sink's published binding. The
        // binding is set on the main actor as soon as `routeWithResultSocket` returns, while the
        // registration is created later inside the detached producer task — so a non-nil socket
        // does NOT yet mean an interrupt can be delivered. Waiting on the binding alone let this
        // control send its interrupt into a window where no registration existed at all, which is
        // a different scenario from the refusal ordering it is here to prove.
        let registered = await waitUntil(timeout: 5) {
            await MainActor.run {
                // `boundIdentity` is stamped BY registration, so requiring it observes the
                // transport rather than the sink's earlier binding publication.
                return sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(registered, "premise: the prior turn's transport must be REGISTERED before the successor starts")
        let priorRequestId = await MainActor.run { sink.activeResultSocketForTesting?.requestId }
        XCTAssertNotNil(priorRequestId, "premise: the prior turn must own a live socket")
        // Snapshot the PRIOR socket now: the successor's client factory rebinds `capturedTask`, so
        // reading it later would inspect the wrong socket and an interrupt on the real one would
        // look absent (that mistake briefly made this control fail on green code).
        let priorTask = capturedTask

        // THE REFUSAL ARRIVES while the prior transport is genuinely in flight: release the
        // park so the stream serves the `invalid_request` frame into the prior turn's live
        // error branch BEFORE the successor's acknowledgement wait resolves.
        refusalPark.release()

        let result = await sink.routeToCloud(
            request: "what about the second one",
            tier: .free,
            context: sampleContext(),
            origin: Self.origin,
            selection: .followUp,
            utteranceId: "u-turn-b"
        )

        // The refusal is a failed turn, never settlement.
        XCTAssertNotEqual(result.outcome, .completed, "a refusal must not be reported as completion")

        // DISCARD: nothing is released for submission.
        let released = await MainActor.run { sink.takeReleasedInterruptionFollowUp() }
        XCTAssertNil(released, "a refusal must DISCARD the follow-up; nothing may be submitted for it")
        XCTAssertNil(state.heldFollowUpForTesting, "the held follow-up must be gone after a refusal")

        // RETAIN — BUT NOT ON A SUCCESSOR AUTHENTICATION (reviewer c38ff4ba item 2, spec 9e309cc1
        // line 334). The contract says: "If an interrupt is refused before any terminal
        // acknowledgement, discard the retained next utterance and report local generic failure;
        // terminate the old transport and retain the pending interruption report for a later
        // EXPLICIT USER REQUEST." A refusal therefore ends the turn locally — it does not
        // authenticate, so no successor frame exists to carry the report, and asserting one would
        // have required the very fall-through this control exists to forbid.
        let successorFrames = capturedTask?.sentTextFrames ?? []
        XCTAssertEqual(
            successorFrames, [],
            "a refused interruption must END LOCALLY: no authenticate frame, no report on the "
            + "wire. Measured frames=\(successorFrames)"
        )
        XCTAssertTrue(
            state.hasPendingReport,
            "the interruption report must be RETAINED for a later explicit user request"
        )

        // The report is retained IN MEMORY, naming the interrupted turn, ready for that later turn.
        let retainedReport = state.pendingReportForTesting
        XCTAssertEqual(
            retainedReport?.requestId, priorRequestId,
            "the retained report must name the INTERRUPTED turn"
        )

        let priorFrames = priorTask?.sentTextFrames ?? []
        XCTAssertTrue(
            priorFrames.contains { $0.contains("\"interrupt\"") && $0.contains(priorRequestId ?? "<nil>") },
            "premise: the interrupt frame must have ridden the PRIOR turn's socket; "
            + "prior frames=\(priorFrames)"
        )
        // BOUNDED PREMISE WAIT, not an instantaneous read. Retirement is performed by the
        // successor's supersede, which races this turn's own return; sampling `isCancelledSocket`
        // once made the premise fail on green code whenever the supersede landed a moment later —
        // the intermittent failure this control showed under load and never in isolation. Waiting
        // asserts the same fact without depending on winning a race.
        let retired = await waitUntil(timeout: 5) { priorTask?.isCancelledSocket ?? false }
        XCTAssertTrue(
            retired,
            "premise: the prior socket must have been retired by the supersede"
        )

        gate.release()
        _ = await prior.value
    }

    /// THE OTHER ERROR TERMINALS (cloud-assistant.md, Interruption): when any error terminal
    /// other than `internal_error` ends the interrupted turn, THAT error renders as its code
    /// requires even though a successor holds a follow-up, the discard then stays silent (the
    /// code's own line was the one report), and the pending interruption report is dropped - an
    /// error terminal tells the client nothing about whether the exchange was stored, so the
    /// report has nothing to correct. One failure for the interrupt, and it is the interrupted
    /// turn's own.
    func testABudgetExceededTerminalRendersItsOwnErrorAndTheDiscardIsSilent() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        // FIRST transport (the predecessor) streams a `budget_exceeded` terminal; the SECOND
        // (the successor) would stream `done` if its utterance were ever submitted - it must
        // not be.
        let sink = makeSink(state: state, gate: gate) {
            self.capturedTransportTasks.isEmpty
                ? """
                event: error
                data: {"code":"budget_exceeded","message":""}

                """
                : self.doneFixture
        }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the predecessor's transport must be REGISTERED")
        let predecessorRequestId = await MainActor.run {
            sink.activeResultSocketForTesting?.requestId
        }
        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // The gate must not open before the interrupt has left: an early release would settle
        // the predecessor before the claim and change which discard path this control measures.
        let interruptSent = await waitUntil(timeout: 5) { self.firstSocketSentInterrupt }
        XCTAssertTrue(interruptSent, "premise: the successor's interrupt left on the predecessor's socket")
        gate.release()
        let secondResult = await second.value

        XCTAssertEqual(
            secondResult.outcome, .refused,
            "the predecessor's error terminal refuses the interruption: the successor discards"
        )
        // THE DISCARD STAYS SILENT: the predecessor's code-specific line was the one failure
        // for this interrupt.
        XCTAssertEqual(
            secondResult.response, .silent,
            "FIRST REPORT WINS: the discard renders nothing - a failure was already reported "
            + "for this interrupt by the interrupted turn's own budget terminal"
        )
        XCTAssertNil(state.heldFollowUpForTesting, "the held follow-up must be discarded")
        let released = await MainActor.run { sink.takeReleasedInterruptionFollowUp() }
        XCTAssertNil(released, "nothing may be submitted for the discarded utterance")
        XCTAssertTrue(
            state.errorAlreadyReported(forRequestId: predecessorRequestId ?? ""),
            "the bookkeeping must show the interrupt's failure as already reported")
        XCTAssertFalse(
            state.hasPendingReport,
            "any error terminal drops the pending interruption report")
        let successorAuthenticated = (capturedTransportTasks.last?.sentTextFrames ?? [])
            .contains { $0.contains("\"authenticate\"") }
        XCTAssertFalse(
            successorAuthenticated,
            "the discard submits nothing: the held utterance is suppressed"
        )
        let firstResult = await first.value
        // THE PREDECESSOR'S OWN ERROR IS THE REPORT: it renders as its code requires, even
        // with the successor's utterance held.
        XCTAssertEqual(
            firstResult.outcome, .failed(code: "budget_exceeded"),
            "premise: the interrupted turn ends with its budget terminal")
        XCTAssertNotEqual(
            firstResult.response, .silent,
            "a code-specific error terminal renders as that code requires, even when a "
            + "successor holds a follow-up")
    }

    /// A LOST TRANSPORT (cloud-assistant.md, Interruption): a transport lost while the
    /// interrupted turn awaits its terminal is handled like the `internal_error` case - the
    /// discard's local generic failure is the one report, and the pending interruption report is
    /// DROPPED, because the client cannot tell whether the exchange was stored.
    func testATransportLossTerminalDropsTheReportAndTheDiscardReports() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        let sink = makeSink(state: state, gate: gate) {
            self.capturedTransportTasks.isEmpty
                ? """
                event: error
                data: {"code":"connection_lost","message":""}

                """
                : self.doneFixture
        }
        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the predecessor's transport must be REGISTERED")
        let predecessorRequestId = await MainActor.run {
            sink.activeResultSocketForTesting?.requestId
        }
        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        let interruptSent = await waitUntil(timeout: 5) { self.firstSocketSentInterrupt }
        XCTAssertTrue(interruptSent, "premise: the successor's interrupt left on the predecessor's socket")
        gate.release()
        let secondResult = await second.value

        XCTAssertEqual(secondResult.outcome, .refused, "the transport loss refuses the interruption")
        // THE DISCARD IS THE ONE REPORT (the carve-out the spec ruling pins).
        XCTAssertEqual(
            secondResult.response, .earcon(.error),
            "a lost transport is like internal_error: the discard's generic failure is the one "
            + "report")
        XCTAssertNil(state.heldFollowUpForTesting, "the held follow-up must be discarded")
        let released = await MainActor.run { sink.takeReleasedInterruptionFollowUp() }
        XCTAssertNil(released, "nothing may be submitted for the discarded utterance")
        let successorAuthenticated = (capturedTransportTasks.last?.sentTextFrames ?? [])
            .contains { $0.contains("\"authenticate\"") }
        XCTAssertFalse(successorAuthenticated, "the discard submits nothing")
        let firstResult = await first.value
        XCTAssertEqual(
            firstResult.outcome, .failed(code: "connection_lost"),
            "premise: the interrupted turn ends with the transport loss")
        XCTAssertEqual(
            firstResult.response, .silent,
            "the interrupted turn renders nothing - the discard was the one report")
        // THE REPORT IS DROPPED, like after any error terminal: the client cannot tell whether
        // the exchange was stored.
        XCTAssertFalse(
            state.hasPendingReport,
            "a transport loss drops the pending interruption report")
        XCTAssertTrue(
            state.errorAlreadyReported(forRequestId: predecessorRequestId ?? ""),
            "the discard's report is recorded for the interrupt")
    }

    // MARK: - The successor must not overtake the acknowledgement (reviewer ff00457c item 1)

    /// THE ORDERING THAT WAS BROKEN: turn B must send ZERO authenticate frames while turn A is
    /// still unresolved, and exactly one carrying B's input after A's terminal.
    ///
    /// The earlier implementation cancelled A and dialled B immediately, so A's `done` never
    /// reached the branch that records the acknowledgement — the release could be skipped entirely.
    /// This control observes the wire, not the intent: it reads A's socket and B's socket
    /// separately, because `capturedTask` rebinds to the newest one.
    func testSuccessorSendsNothingUntilTheInterruptedTurnSettles() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        let sink = makeSink(state: state, gate: gate) { self.doneFixture }

        // Turn A: in flight, parked on the gate so it cannot settle on its own.
        let prior = Task {
            await sink.routeToCloud(
                request: "prior question", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-turn-a"
            )
        }
        // Registration, not merely the published binding — see the refusal-ordering control above.
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                // `boundIdentity` is stamped BY registration, so requiring it observes the
                // transport rather than the sink's earlier binding publication.
                return sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: turn A's transport must be REGISTERED")
        let priorTask = capturedTask
        let priorRequestId = await MainActor.run { sink.activeResultSocketForTesting?.requestId }
        XCTAssertNotNil(priorRequestId, "premise: turn A's request id is known")

        // Turn B starts and must NOT reach the wire: A is unresolved, so B's interrupt has not
        // been acknowledged. B parks in the successor wait.
        let successor = Task {
            await sink.routeToCloud(
                request: "play the next one", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-turn-b"
            )
        }

        // Let B make as much progress as it can. If the wait is missing, B's auth frame lands here.
        try? await Task.sleep(nanoseconds: 1_000_000_000)

        let successorTaskBefore = capturedTask
        let framesBefore = successorTaskBefore?.sentTextFrames ?? []
        XCTAssertTrue(
            priorTask?.sentTextFrames.contains { $0.contains("\"interrupt\"") } ?? false,
            "premise: the interrupt must have been sent on A's socket; A frames="
            + "\(priorTask?.sentTextFrames ?? [])"
        )
        XCTAssertFalse(
            framesBefore.contains { $0.contains("\"authenticate\"") },
            "turn B must send NOTHING before A's terminal; measured B frames=\(framesBefore)"
        )

        // Release A. Its `done` is the acknowledgement, and B may now go on the wire.
        gate.release()
        _ = await prior.value
        _ = await successor.value

        let successorTaskAfter = capturedTask
        let framesAfter = successorTaskAfter?.sentTextFrames ?? []
        let successorAuth = framesAfter.filter { $0.contains("\"authenticate\"") }
        XCTAssertEqual(
            successorAuth.count, 1,
            "after A's terminal, B must submit exactly one authenticate frame; measured \(framesAfter)"
        )
    }



    /// The pending report rides the NEXT turn's authentication frame, where the server applies it
    /// before model input — and it is attached exactly once.
    func testPendingReportRidesTheNextTurnsAuthFrame() async {
        let state = CloudInterruptionState()
        state.recordPendingReport(.init(requestId: "turn-A", playbackPositionMs: nil))

        let sink = makeSink(state: state) { self.doneFixture }
        _ = await sink.routeToCloud(
            request: "next question",
            tier: .free,
            context: sampleContext(),
            origin: Self.origin,
            selection: .followUp,
            utteranceId: "u-turn-c"
        )

        let frames = capturedTask?.sentTextFrames ?? []
        guard let authText = frames.first(where: { $0.contains("\"authenticate\"") }) else {
            XCTFail("no authenticate frame was submitted: \(frames)")
            return
        }
        XCTAssertTrue(
            authText.contains("\"interrupts\""),
            "the pending interruption report did not ride the auth frame: \(authText)"
        )
        XCTAssertTrue(
            authText.contains("turn-A"),
            "the report must name the interrupted turn: \(authText)"
        )
        // Optional by contract, and unmeasured here, so it must be OMITTED rather than invented.
        XCTAssertFalse(
            authText.contains("playback_position_ms"),
            "an unmeasured playback position must be omitted, never sent as a guess: \(authText)"
        )
        // Attached once: the state no longer holds it.
        XCTAssertFalse(state.hasPendingReport, "the report must be consumed by the turn that carried it")
    }

    /// CONVERSATION ABANDONMENT DISCARDS THE REPORT (`cloud-assistant.md` → Interruption).
    ///
    /// The report corrects ONE conversation's settled history. Carrying it into a different
    /// conversation would ask the server to annotate turns it never settled. So a turn that
    /// carries a DIFFERENT conversation id must drop it rather than attach it.
    ///
    /// This is the requirement a first pass at the contract check found unimplemented: the state
    /// held no conversation identity, so no turn could ever tell that the conversation had changed.
    func testReportIsDiscardedWhenTheConversationChanges() async {
        let state = CloudInterruptionState()
        state.recordPendingReport(.init(requestId: "turn-A", playbackPositionMs: nil, conversationId: "conv-old"))
        XCTAssertEqual(
            state.pendingReportConversationId, "conv-old",
            "premise: the report names the conversation it belongs to"
        )

        // A turn that runs in a DIFFERENT conversation: `prepare` mints a fresh conversation id.
        let sink = makeSink(state: state) { self.doneFixture }
        _ = await sink.routeToCloud(
            request: "different conversation", tier: .free, context: sampleContext(),
            origin: Self.origin, selection: .wakeWord, utteranceId: "u-other"
        )

        let frames = capturedTask?.sentTextFrames ?? []
        XCTAssertFalse(
            frames.contains { $0.contains("\"interrupts\"") },
            "a report must NOT travel into a different conversation: \(frames)"
        )
        XCTAssertNil(
            state.pendingReportForTesting,
            "abandoning the conversation must DISCARD the report, not keep it for a later turn"
        )
    }

    /// A report is carried ONCE: the following turn must not re-send the same correction.
    func testReportIsNotReSentOnASubsequentTurn() async {
        let state = CloudInterruptionState()
        state.recordPendingReport(.init(requestId: "turn-A", playbackPositionMs: nil))

        let first = makeSink(state: state) { self.doneFixture }
        _ = await first.routeToCloud(
            request: "first", tier: .free, context: sampleContext(),
            origin: Self.origin, selection: .followUp, utteranceId: "u-first"
        )
        let firstFrames = capturedTask?.sentTextFrames ?? []
        XCTAssertTrue(firstFrames.contains { $0.contains("\"interrupts\"") }, "premise: the report rode the first turn")

        let second = makeSink(state: state) { self.doneFixture }
        _ = await second.routeToCloud(
            request: "second", tier: .free, context: sampleContext(),
            origin: Self.origin, selection: .followUp, utteranceId: "u-second"
        )
        let secondFrames = capturedTask?.sentTextFrames ?? []
        XCTAssertFalse(
            secondFrames.contains { $0.contains("\"interrupts\"") },
            "the same correction must not be re-sent on a later turn: \(secondFrames)"
        )
    }
    // MARK: - A plain double wake interrupts the live predecessor once; the successor waits, bounded, for its terminal

    /// DOUBLE WAKE: a second turn starts while the first is still open, with no interruption
    /// state armed. Under the cloud interruption contract this supersedes the live predecessor
    /// with EXACTLY ONE `interrupt` on its still-open socket — no more, no less. The successor
    /// then WAITS, BOUNDED, for the interrupted turn's terminal before submitting (the
    /// acknowledgement is the contract's settlement), and once the terminal arrives the
    /// successor authenticates on its own socket.
    ///
    /// This control exists because the interruption fix changes the supersede ordering — the wait
    /// sits between the interrupt send and `cancel()`. If the guard were written carelessly (for
    /// example "always wait for the prior turn's terminal"), an ordinary double wake would block on
    /// the turn it itself interrupted, regressing the commonest path.
    func testDoubleWakeWhilePriorTurnLiveInterruptsItOnceAndProceedsPromptly() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        let sink = makeSink(state: state, gate: gate) { self.doneFixture }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        // Registration, not merely the published binding — see the refusal-ordering control above.
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                // `boundIdentity` is stamped BY registration, so requiring it observes the
                // transport rather than the sink's earlier binding publication.
                return sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the first turn's transport must be REGISTERED")
        let firstTask = capturedTask

        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // WAIT FOR THE CLAIM TO LEAVE THE WIRE, then release. The supersede is the cloud
        // interruption contract in its plainest form (voice-control-core.md grace: a new wake
        // starts a fresh conversation; the earlier sent turn is superseded under
        // cloud-assistant.md > Interruption): the successor ends the live predecessor by ONE
        // `interrupt` on its still-open socket, then WAITS, bounded, for that turn's terminal.
        // The gate must not open before the interrupt frame has actually left: if the
        // predecessor's `done` were served first, the claim would refuse and NO frame would be
        // sent — exactly the flake this control was written to remove. The settle point is the
        // OBSERVED interrupt, not the drain; the frame-count assertions below then run over fully
        // drained routes.
        let interruptSent = await waitUntil(timeout: 5) { self.firstSocketSentInterrupt }
        XCTAssertTrue(
            interruptSent,
            "premise: the successor's interrupt left on the predecessor's socket before release"
        )
        gate.release()
        _ = await first.value
        let secondResult = await second.value

        let interruptFrames = (firstTask?.sentTextFrames ?? [])
            .filter { $0.contains("\"interrupt\"") }
        XCTAssertEqual(
            interruptFrames.count, 1,
            "a plain double wake supersedes the live predecessor with EXACTLY ONE interrupt frame; "
            + "got \(interruptFrames.count)"
        )
        // The successor's OWN transport submitted the turn: the captured tasks are in factory
        // order, so with the count pinned to 2, index 1 is provably the second turn's —
        // `.last` is the successor's socket, not the predecessor's.
        XCTAssertEqual(capturedTransportTasks.count, 2, "premise: exactly two turns opened transports")
        let successorTask = capturedTransportTasks.last
        XCTAssertTrue(
            (successorTask?.sentTextFrames ?? []).contains { $0.contains("\"authenticate\"") },
            "after the interrupted turn's terminal settles the acknowledgement, the successor "
            + "must submit on its own transport"
        )
        XCTAssertEqual(secondResult.outcome, .completed, "the second wake answers normally")
    }

    /// THE WEDGE GUARD: the successor's wait for the interrupted turn's terminal is BOUNDED. With
    /// the predecessor's terminal withheld (its receive is gated and never released) and the
    /// acknowledgement timeout injected SHORT, the successor's route still completes within that
    /// bound — the dead predecessor cannot wedge the sink. On expiry the sink acts on the
    /// contract: the held utterance is suppressed and the turn ends locally refused, so the
    /// successor does NOT authenticate on this path (CloudRouteSink's `.failed` resolution branch
    /// ends the turn without submitting).
    func testSuccessorRouteCompletesWhenTheInterruptedTurnNeverTerminals() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        let sink = makeSink(state: state, gate: gate, acknowledgementTimeout: 1.0) { self.doneFixture }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the first turn's transport must be REGISTERED")

        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // The gate is NEVER released: the predecessor cannot terminal, so the acknowledgement can
        // only resolve by the injected bound expiring.
        let started = Date()
        let secondResult = await second.value
        let elapsed = Date().timeIntervalSince(started)
        // 3 s sits well clear of BOTH bounds this control must separate: the injected 1 s
        // acknowledgement timeout (route completes ~1 s) and the transport's own 5 s first-frame
        // timeout (CloudRouteClient's firstFrameTimeout yields a `connection_lost` error terminal
        // at 5 s, which settles the acknowledgement as refused) — an un-injected run fails here
        // by two seconds, not by milliseconds.
        XCTAssertLessThan(
            elapsed, 3,
            "the acknowledgement bound (1 s injected) must complete the successor's route; "
            + "elapsed \(elapsed)s"
        )
        XCTAssertEqual(
            secondResult.outcome, .refused,
            "on acknowledgement expiry the successor ends locally refused, not wedged"
        )
        XCTAssertEqual(
            secondResult.response, .earcon(.error),
            "the discarded held utterance is REPORTED: the local generic failure — the error "
            + "earcon, exactly once, no spoken line (cloud-assistant.md, Interruption)"
        )
        XCTAssertEqual(
            capturedTransportTasks.count, 2,
            "premise: exactly two turns opened transports, so `.last` is the successor's own socket"
        )
        let successorAuthenticated = (capturedTransportTasks.last?.sentTextFrames ?? [])
            .contains { $0.contains("\"authenticate\"") }
        XCTAssertFalse(
            successorAuthenticated,
            "an expired interruption submits nothing: the held utterance is suppressed"
        )
        gate.release()
        let firstResult = await first.value
        // EXACTLY ONE failure across the pair: the predecessor was superseded, so it renders
        // nothing - no second error sound on top of the successor's earcon.
        XCTAssertEqual(
            firstResult.response, .silent,
            "the superseded predecessor renders nothing; no second failure sound"
        )
    }
    /// THE ACKNOWLEDGEMENT EXPIRY IS ITSELF THE REPORT: when the interrupted turn's terminal
    /// never arrives and the bound expires, the discard's error earcon is the one report for
    /// this interrupt. An error terminal arriving AFTER the expiry (a `budget_exceeded` the
    /// predecessor streams late) must therefore render NOTHING - otherwise the user hears two
    /// failure sounds for one interrupt (cloud-assistant.md, Interruption).
    func testAnErrorTerminalArrivingAfterTheAcknowledgementExpiryRendersNothing() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        // FIRST transport (the predecessor) streams a `budget_exceeded` terminal - but only once
        // the gate opens, which here happens AFTER the acknowledgement bound has expired. The
        // SECOND (the successor) would stream `done` if its utterance were ever submitted.
        let sink = makeSink(state: state, gate: gate, acknowledgementTimeout: 1.0) {
            self.capturedTransportTasks.isEmpty
                ? """
                event: error
                data: {"code":"budget_exceeded","message":""}

                """
                : self.doneFixture
        }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the predecessor's transport must be REGISTERED")
        let predecessorRequestId = await MainActor.run {
            sink.activeResultSocketForTesting?.requestId
        }

        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // The gate stays closed through the bound: the acknowledgement can only resolve by
        // expiring, so the expiry discard happens while the predecessor's stream is still held.
        let secondResult = await second.value
        XCTAssertEqual(
            secondResult.outcome, .refused,
            "premise: the expired acknowledgement ends the successor locally refused"
        )
        XCTAssertEqual(
            secondResult.response, .earcon(.error),
            "premise: the expiry discard IS the report - the error earcon"
        )

        // NOW the predecessor's late terminal arrives.
        gate.release()
        let firstResult = await first.value
        XCTAssertEqual(
            firstResult.outcome, .failed(code: "budget_exceeded"),
            "premise: the interrupted turn ends with its late budget terminal"
        )
        XCTAssertEqual(
            firstResult.response, .silent,
            "EXACTLY ONE FAILURE: the expiry discard's earcon already reported this interrupt, "
            + "so the late error terminal renders nothing"
        )
        XCTAssertTrue(
            state.errorAlreadyReported(forRequestId: predecessorRequestId ?? ""),
            "the expiry discard must mark the interrupt as reported, or the late terminal "
            + "renders a second failure"
        )
    }

    /// THE INTERRUPTED TURN DIES WITH AN ERROR TERMINAL: the predecessor's own stream settles its
    /// acknowledgement as `.refused`, so the successor DISCARDS the held utterance. That discard
    /// must be reported to the listener as the local generic failure — the bare error earcon —
    /// never silence (cloud-assistant.md, Interruption: "discard the retained next utterance and
    /// report local generic failure"). Android does this; iOS returned `.silent`.
    func testAPredecessorErrorTerminalDiscardsTheHeldFollowUpWithTheErrorEarcon() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        // FIRST transport (the predecessor) streams an `internal_error` terminal; the SECOND (the
        // successor) would stream `done` if its utterance were ever submitted — it must not be.
        let sink = makeSink(state: state, gate: gate) {
            self.capturedTransportTasks.isEmpty ? self.errorTerminalFixture : self.doneFixture
        }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the predecessor's transport must be REGISTERED")

        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // The gate must not open before the interrupt has left: an early release would settle the
        // predecessor before the claim and change which discard path this control measures.
        let interruptSent = await waitUntil(timeout: 5) { self.firstSocketSentInterrupt }
        XCTAssertTrue(interruptSent, "premise: the successor's interrupt left on the predecessor's socket")
        gate.release()
        let secondResult = await second.value

        XCTAssertEqual(
            secondResult.outcome, .refused,
            "the predecessor's error terminal refuses the interruption: the successor discards"
        )
        XCTAssertEqual(
            secondResult.response, .earcon(.error),
            "the discarded held utterance is REPORTED: the local generic failure — the error "
            + "earcon, exactly once, no spoken line"
        )
        XCTAssertEqual(
            capturedTransportTasks.count, 2,
            "premise: exactly two turns opened transports, so `.last` is the successor's own socket"
        )
        let successorAuthenticated = (capturedTransportTasks.last?.sentTextFrames ?? [])
            .contains { $0.contains("\"authenticate\"") }
        XCTAssertFalse(
            successorAuthenticated,
            "the discard submits nothing: the held utterance is suppressed"
        )
        let firstResult = await first.value
        // EXACTLY ONE failure across the pair: the predecessor was superseded mid-turn, so its
        // own error terminal renders NOTHING - the pair owes the listener one report, not two.
        XCTAssertEqual(
            firstResult.response, .silent,
            "the superseded predecessor renders nothing; no second failure sound"
        )
    }

    /// A THIRD WAKE FENCES THE SUCCESSOR DURING ITS ACKNOWLEDGEMENT WAIT: by the time the wait
    /// resolves (here, the injected bound expiring), the successor is stale work - and a stale
    /// turn drops SILENTLY. The error earcon is exactly what a superseded turn must never play
    /// (the newer wake owns the user's ear); the held utterance is still never submitted.
    func testASuccessorSupersededDuringItsAckWaitDropsSilentlyWhenItExpires() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        var superseded = false
        let sink = makeSink(
            state: state,
            gate: gate,
            acknowledgementTimeout: 1.0,
            staleBySupersession: { superseded }
        ) { self.doneFixture }

        let first = Task {
            await sink.routeToCloud(
                request: "first wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-first"
            )
        }
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the predecessor's transport must be REGISTERED")

        let second = Task { () -> CloudRouteResult in
            await sink.routeToCloud(
                request: "second wake", tier: .free, context: self.sampleContext(),
                origin: Self.origin, selection: .followUp, utteranceId: "u-second"
            )
        }
        // The fence lands DURING the wait: once the interrupt has left, a third wake supersedes
        // this successor. The gate is never released, so the acknowledgement expires.
        let interruptSent = await waitUntil(timeout: 5) { self.firstSocketSentInterrupt }
        XCTAssertTrue(interruptSent, "premise: the successor's interrupt left on the predecessor's socket")
        superseded = true

        let secondResult = await second.value
        XCTAssertEqual(
            secondResult.outcome, .refused,
            "the expiry still ends the turn locally refused"
        )
        XCTAssertEqual(
            secondResult.response, .silent,
            "a SUPERSEDED successor drops silently: no error earcon, the newer wake owns the ear"
        )
        XCTAssertEqual(
            capturedTransportTasks.count, 2,
            "premise: exactly two turns opened transports, so `.last` is the successor's own socket"
        )
        let successorAuthenticated = (capturedTransportTasks.last?.sentTextFrames ?? [])
            .contains { $0.contains("\"authenticate\"") }
        XCTAssertFalse(
            successorAuthenticated,
            "the superseded discard submits nothing"
        )
        gate.release()
        let firstResult = await first.value
        XCTAssertEqual(
            firstResult.response, .silent,
            "the predecessor renders nothing either: silence across the pair"
        )
    }

    /// `event:`/`data:` fixture with an `internal_error` terminal.
    private var errorTerminalFixture: String {
        """
        event: error
        data: {"code":"internal_error","message":""}

        """
    }

    /// A REAL BARGE-IN CLOSES THE INTERRUPTED TURN'S EFFECTS — through `emitBargeIn`.
    ///
    /// The behaviour fix ("an interrupted turn admits no new effects") has to hold on the path
    /// SHIPPING USES: service -> `emitEagerBargeInIfNeeded` -> `emitBargeIn`. Closing effects in
    /// `routeToCloud`'s interrupt branch left that path uncovered, so a barge-in sent its interrupt
    /// and the interrupted turn could still execute a late action.
    ///
    /// Asserted on the sink's OWN statement that it refused the late effect, which is observable
    /// behaviour rather than internal state: the fixture carries a late action after the interrupt,
    /// and the assertion is that the refusal line appears NAMING THAT TURN. If effects were still
    /// open the action would simply execute and no refusal would be written.
    func testARealBargeInStopsTheInterruptedTurnsLateAction() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        // A late action, and NO terminal: the turn stays live and parked after serving it, which is
        // the window in which a barge-in arrives.
        let lateActionFixture = """
        event: action
        data: {"tool":"playback","action":"seek_to","params":{"position_seconds":1130}}

        """
        // FIRST-RECEIVE-ONLY parking, not the shared gate: the gate parks EVERY receive, which
        // would serve the action before the barge-in and leave nothing late to refuse. Holding
        // only the first receive keeps the turn live with its action still unread.
        let firstReceive = HoldLatch()
        let sink = makeSink(state: state, firstReceiveOnly: firstReceive) { lateActionFixture }

        let prior = Task {
            await sink.routeToCloud(
                request: "prior question",
                tier: .free,
                context: self.sampleContext(),
                origin: Self.origin,
                selection: .followUp,
                utteranceId: "u-turn-a"
            )
        }
        // Registration, not merely the published binding — see the refusal-ordering control above.
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                // `boundIdentity` is stamped BY registration, so requiring it observes the
                // transport rather than the sink's earlier binding publication.
                return sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the prior turn must be REGISTERED before it is interrupted")
        let priorRequestId = await MainActor.run { sink.activeResultSocketForTesting?.requestId }
        guard let priorRequestId else {
            XCTFail("premise: the prior turn must own a live socket")
            return
        }

        // The REAL barge-in path, the same call the service makes at input admission.
        let emitted = await sink.emitBargeIn(
            request: "play the next one",
            utteranceId: "u-barge",
            origin: Self.origin,
            selection: CloudConversationSelection.followUp
        )
        XCTAssertEqual(emitted, priorRequestId, "the barge-in must claim the live predecessor")
        let interruptFrames = capturedTask?.sentTextFrames ?? []
        XCTAssertTrue(
            interruptFrames.contains { $0.contains("\"interrupt\"") },
            "premise: the barge-in must send an interrupt frame: \(interruptFrames)"
        )

        // Now release the FIRST receive, so the action is served AFTER the interrupt has gone
        // out — the genuinely late frame. Effects are closed, so the sink must REFUSE it and say
        // so, naming this turn.
        let before = await FileLog.shared.logFileAsString()
        firstReceive.release()
        let refused = await waitUntil(timeout: 5) {
            let log = await FileLog.shared.logFileAsString()
            return String(log.dropFirst(before.count))
                .contains("late action of interrupted turn \(priorRequestId) rejected")
        }
        XCTAssertTrue(
            refused,
            "a real barge-in must close the interrupted turn's effects, so its late action is "
            + "refused and named; without the close at the shared interrupt point the action "
            + "executes silently and no refusal is written"
        )
        _ = await prior.value
    }

    /// AN UNDELIVERED INTERRUPT SUPPRESSES ITS UTTERANCE — driven through the sink.
    ///
    /// Supersedes a state-only test whose name claimed a boundary it never executed (reviewer
    /// 79614a4f item 1). The `.undelivered` case is produced the way production produces it: the
    /// prior turn's socket registration is RETIRED, so `sendInterruptOnPriorSocket` finds no bound
    /// task and reports undelivered after `releaseUnsentHold`. The assertion is on the wire.
    func testAnUndeliveredInterruptNeverAuthenticatesItsUtterance() async {
        let state = CloudInterruptionState()
        let gate = Gate()
        let sink = makeSink(state: state, gate: gate) { self.doneFixture }

        // PRIOR TURN genuinely in flight, then its transport retired so the interrupt cannot be
        // delivered while `activeTurn`/`activeResultSocket` still look live to the sink.
        let prior = Task {
            await sink.routeToCloud(
                request: "prior question",
                tier: .free,
                context: self.sampleContext(),
                origin: Self.origin,
                selection: .followUp,
                utteranceId: "u-turn-a"
            )
        }
        // Registration, not merely the published binding — see the refusal-ordering control above.
        let appeared = await waitUntil(timeout: 5) {
            await MainActor.run {
                // `boundIdentity` is stamped BY registration, so requiring it observes the
                // transport rather than the sink's earlier binding publication.
                return sink.activeResultSocketForTesting?.boundIdentity != nil
            }
        }
        XCTAssertTrue(appeared, "premise: the prior turn must be REGISTERED before we retire it")
        let priorRequestId = await MainActor.run { sink.activeResultSocketForTesting?.requestId }
        guard let priorRequestId else {
            XCTFail("premise: the prior turn must own a live socket")
            return
        }
        // RETIRE THE REGISTRATION the way a consumer close does, leaving the sink's turn state
        // untouched: precisely the state in which a send comes back `.undelivered`.
        await MainActor.run {
            if let socket = sink.activeResultSocketForTesting, let identity = socket.boundIdentity {
                sink.resultClientForTesting?.retireSocketRegistrationForTesting(
                    requestId: socket.requestId, identity: identity
                )
            }
        }

        let emitted = await sink.emitBargeIn(
            request: "play the next one",
            utteranceId: "u-barge",
            origin: Self.origin,
            selection: CloudConversationSelection.followUp
        )
        XCTAssertEqual(emitted, priorRequestId, "the claimed interruption owns disposal even when its send fails")

        // THE WIRE ASSERTION: the interrupting utterance never reached any socket.
        let frames = capturedTask?.sentTextFrames ?? []
        XCTAssertFalse(
            frames.contains { $0.contains("u-barge") },
            "the utterance may never authenticate after an unsent interrupt: \(frames)"
        )
        XCTAssertNil(
            state.recordTerminalAcknowledgement(forRequestId: priorRequestId),
            "nothing may be released for submission after an unsent interrupt"
        )
        // Suppression also protects direct dispatch callers. The service retires its queued
        // link once interruption settlement owns the input, regardless of delivery outcome.
        XCTAssertTrue(
            state.isSuppressed("u-barge"),
            "an unsent interrupt must SUPPRESS its utterance: the failed send already released "
            + "the hold, so the queued turn would otherwise authenticate as an ordinary question"
        )
        gate.release()
        _ = await prior.value
    }
}

// MARK: - Doubles

private struct EmptyInterruptionMapper: FingerprintMappingProviding {
    func matchedReferenceTime(forPlaybackTime playbackTime: TimeInterval) -> TimeInterval? { nil }
    func playbackTime(forReferenceTime referenceTime: TimeInterval) -> TimeInterval? { nil }
        func observedOffsetSeconds(beforeReferenceTime referenceTime: TimeInterval) -> Double? { nil }
        func isBracketedReference(_ referenceTime: TimeInterval) -> Bool { false }
}

private final class InterruptPlaybackSink: VoicePlaybackSink, @unchecked Sendable {
    private(set) var positionMs: Int64 = 0
    func setPositionMs(_ ms: Int64) { positionMs = ms }
    var isPlaying: Bool { false }
    var currentTime: TimeInterval = 0
    func pause() -> VoiceResponse { .silent }
    func resume() -> VoiceResponse { .silent }
    func seekRelative(deltaSeconds: Int?, direction: SeekDirection) -> VoiceResponse {
        return .silent
    }
    func seekTo(positionSeconds: Int) -> VoiceResponse {
        return .silent
    }
    func seekTo(positionSeconds: Int, episodeDurationSeconds: Int) -> VoiceResponse {
        return .silent
    }
    func nextEpisode() -> VoiceResponse {
        return .silent
    }
}

private final class InterruptAnalytics: AnalyticsService, @unchecked Sendable {
    func track(_ event: String, properties: [String: Any]) {}
}
