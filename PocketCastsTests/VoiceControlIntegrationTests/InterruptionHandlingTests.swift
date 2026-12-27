import XCTest
import AVFoundation
@testable import podcasts

/// Holds the backstop tick closure the injected scheduler installed, so a
/// control can fire one deterministic tick (escaping closures may not capture
/// inout parameters, hence the box).
@MainActor
private final class TickBox {
    private var storedTick: (() -> Void)?
    private(set) var cancelled = false
    func install(_ tick: @escaping () -> Void) { self.storedTick = tick }
    func fire() { storedTick?() }
    func cancel() { cancelled = true }
}

final class CountingFailingCapture: NativeAudioCapture {
    private let lock = NSLock()
    private var attempts = 0

    var startAttempts: Int {
        lock.lock(); defer { lock.unlock() }
        return attempts
    }

    init() { super.init(session: FakeCaptureAudioSession()) }

    override func start() throws {
        lock.lock(); attempts += 1; lock.unlock()
        throw NSError(
            domain: "CountingFailingCapture",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "capture start failed"]
        )
    }
}

@MainActor
final class InterruptionHandlingTests: XCTestCase {

    /// Shared offline fixture: fake session with an isolated route, offline
    /// ASR/router model doubles, loopback client, injected reactivation. No host
    /// audio hardware, no live downloads, on any cache state. The backstop's
    /// tick scheduling and mic permission are constructor-injected, with no
    /// test accessors on the service: the monitor instance comes back so a
    /// control can block a condition through its published state, and the
    /// tick closure is captured for a manual, deterministic tick.
    private func makeOfflineGateService(
        session: FakeAudioSessionControlling,
        capture: (any AudioCaptureSource)?,
        handler: AudioSessionInterruptionHandler,
        prefix: String,
        isPlaybackActive: (() -> Bool)? = nil
    ) -> VoiceControlService {
        var ignoredMonitor: LiveConditionMonitor?
        var ignoredRouteMonitor: IOSAudioRouteMonitor?
        return makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: prefix,
            isPlaybackActive: isPlaybackActive,
            conditionMonitorOut: &ignoredMonitor,
            routeMonitorOut: &ignoredRouteMonitor,
            tickBox: TickBox()
        )
    }

    /// Backstop-testing variant: returns the injected condition monitor (so a
    /// control blocks a condition through its published state) and hands the
    /// box the injected scheduler installed, so a control fires one
    /// deterministic tick and reads the handle's cancellation.
    private func makeOfflineGateService(
        session: FakeAudioSessionControlling,
        capture: (any AudioCaptureSource)?,
        handler: AudioSessionInterruptionHandler,
        prefix: String,
        isPlaybackActive: (() -> Bool)? = nil,
        conditionMonitorOut: inout LiveConditionMonitor?,
        routeMonitorOut: inout IOSAudioRouteMonitor?,
        tickBox: TickBox
    ) -> VoiceControlService {
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)
        let suiteName = "\(prefix)_\(UUID().uuidString)"
        let cloudDefaults = UserDefaults(suiteName: suiteName)!
        cloudDefaults.set("https://127.0.0.1:1", forKey: CloudConfig.baseURLKey)
        addTeardownBlock { cloudDefaults.removePersistentDomain(forName: suiteName) }
        let monitor = eligibleConditionMonitor()
        conditionMonitorOut = monitor
        // Copy out first: the scheduleRecoveryTick closure escapes, and an
        // escaping closure may not capture an inout parameter.
        let routeMonitor = IOSAudioRouteMonitor(gracePeriodSignal: GracePeriodSignal(), audioSession: session)
        routeMonitorOut = routeMonitor
        let assembly = VoiceControlAssembly(interruptionHandler: handler)
        let service = assembly.buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            sessionReactivator: { [session] in try session.setSessionActive(true) },
            conditionMonitor: monitor,
            capture: capture,
            routeMonitor: routeMonitor,
            inference: FakeLfmInference(),
            modelManager: modelManager,
            clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") },
            cloudConfig: CloudConfig(defaults: cloudDefaults),
            asrBackend: { FakeAsrBackend() },
            scheduleRecoveryTick: { _, tick in
                tickBox.install(tick)
                return { tickBox.cancel() }
            },
            isMicPermissionGranted: { true },
            isPlaybackActive: isPlaybackActive ?? { PlaybackManager.shared.isAudioSessionInUse }
        )!
        return service
    }

    /// The playback-start sink is a genuine trigger: it re-arms (clearing a
    /// withhold), clears the dedups, THEN releases the hold — so the
    /// re-entrant gate delivery the release causes sees the fresh budget.
    /// The withhold here has no trigger before the play: the capture died on
    /// its own, the granted restart died again quickly (withheld), and the
    /// call came and went with capture already off — no device change, no
    /// blocker change. With a sink that only calls
    /// `stopWasUserOrInterruption` (or re-arms after the release), listening
    /// never comes back.
    func test_aPlaybackStartUnderAnActiveWithhold_stillRestartsListening() async {
        let capture = InterruptibleCapture()
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let handler = AudioSessionInterruptionHandler()
        var monitor: LiveConditionMonitor?
        var ignoredRouteMonitor: IOSAudioRouteMonitor?
        let tickBox = TickBox()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_withhold",
            isPlaybackActive: { true },
            conditionMonitorOut: &monitor,
            routeMonitorOut: &ignoredRouteMonitor,
            tickBox: tickBox
        )
        service.startIfAllowed()
        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening on the fake isolated route")

        // Death 1: the engine is reconfigured — an autonomous end, one
        // restart granted. Death 2: the granted restart dies quickly — the
        // budget is spent, restarts withheld. No device, blocker or user
        // change follows, so no trigger re-arms the policy.
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        capture.fireEngineConfigurationChange()
        let withheld = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(withheld, "precondition: the second quick death withholds restarts")
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "still withheld: the budget is spent")

        // The call comes and goes while capture is off: the began interruption
        // does not touch the policy (nothing to stop), and the ended-without-
        // resume records the hold.
        postInterruption(.began)
        await drainMainQueue()
        postEnded(shouldResume: false)
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "the hold keeps the gate closed under the withhold")

        // The user taps play: the sink is the trigger — re-arm first, then
        // release, so the re-entrant delivery restarts listening.
        NotificationCenter.default.post(
            name: Constants.Notifications.playbackStarted,
            object: nil
        )
        let returned = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(returned,
                      "the re-arm precedes the release, so the re-entrant delivery restarts listening")
    }

    /// The `playbackStarted` sink hops to main, so its delivery is queued. A
    /// gate emission that lands on main BEFORE that delivery runs (here: a
    /// condition source re-publishing `conflicts` on the same main-actor turn;
    /// in production another app's audio, a battery change or a route change
    /// re-publishing the condition monitor) still sees the standing hold and
    /// releases it through `applyGate`'s hold-release branch. The sink then
    /// finds `endedWithoutResume == false` and returns without re-arming: the
    /// withhold stands, the release re-ran the gate while restarts were still
    /// withheld, and listening never comes back.
    ///
    /// The user's play is a genuine trigger whatever released the hold first:
    /// the sink must re-arm and put the gate up for re-evaluation even when
    /// the hold is already gone.
    func test_aPlaybackStartStillRestarts_whenAnotherEmissionReleasedTheHoldFirst() async throws {
        let capture = InterruptibleCapture()
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let handler = AudioSessionInterruptionHandler()
        var monitor: LiveConditionMonitor?
        var ignoredRouteMonitor: IOSAudioRouteMonitor?
        let tickBox = TickBox()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_hold_released_first",
            isPlaybackActive: { true },
            conditionMonitorOut: &monitor,
            routeMonitorOut: &ignoredRouteMonitor,
            tickBox: tickBox
        )
        let conditionMonitor = try XCTUnwrap(monitor)
        service.startIfAllowed()
        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening on the fake isolated route")

        // Spend the restart budget: one granted restart, then the second quick
        // death withholds restarts, with no trigger in between.
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        capture.fireEngineConfigurationChange()
        let withheld = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(withheld, "precondition: the second quick death withholds restarts")
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "still withheld: the budget is spent")

        // The call comes and goes while capture is off; the ended without resume
        // records the hold.
        postInterruption(.began)
        await drainMainQueue()
        postEnded(shouldResume: false)
        let held = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(held, "precondition: the ended without resume left the hold standing")
        await drainMainQueue()

        // The user taps play. The sink's delivery is queued on main.
        NotificationCenter.default.post(
            name: Constants.Notifications.playbackStarted,
            object: nil
        )
        // Same main-actor turn, before that delivery runs: an unrelated gate
        // emission (a condition source republishing the same, clear conflicts).
        // It lands on `applyGate` while the hold is still standing, so the
        // hold-release branch releases the hold on THIS emission.
        conditionMonitor.conflicts = GateConflicts(notOnCall: .allowed, notCasting: .allowed,
                                                   batteryOk: .allowed, otherAppPlaying: .allowed)
        XCTAssertFalse(handler.endedWithoutResume,
                       "premise: the unrelated emission released the hold before the sink ran")

        let returned = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(returned,
                      "the user's play re-arms and re-runs the gate even when another emission released the hold first")
    }

    /// A playback start with no interruption in play changes nothing: the
    /// failed-capture-start suppression (which external device failed) and the
    /// withheld restart budget both stand, so even a genuine later trigger
    /// (a physical device change) still refuses to re-attempt the same failing
    /// device. Only a standing ended-without-resume hold (or news that another
    /// emission released it) makes a playback start act.
    func test_aPlaybackStartWithNoInterruption_leavesTheFailedStartSuppressionsAlone() async throws {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = CountingFailingCapture()
        let handler = AudioSessionInterruptionHandler()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_no_interruption",
            isPlaybackActive: { true }
        )
        service.startIfAllowed()
        let attempted = await waitUntil(timeout: 5) { capture.startAttempts == 1 }
        XCTAssertTrue(attempted, "precondition: the gate tried to start capture")
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "precondition: the failed start keeps listening off")

        // The user taps play. No interruption ever began, so there is no hold:
        // the start must not clear the failed-device suppression or re-arm the
        // withheld restart budget.
        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await drainMainQueue(times: 3)
        XCTAssertEqual(capture.startAttempts, 1,
                       "a playback start with no interruption neither retries the failing device nor re-arms a withheld restart")

        // The withheld budget still stands for a genuine later trigger: an
        // unrelated audio-session change re-checks listening, but the same
        // failing device stays suppressed.
        postRouteChange()
        await drainMainQueue(times: 3)
        XCTAssertEqual(capture.startAttempts, 1,
                       "the device-change trigger still does not re-attempt the failing device")
        XCTAssertFalse(service.isListening, "listening stays off throughout")
    }

    /// A hold released by an unrelated emission with no playback start pending
    /// must not arm a LATER playback start: the flag dies with the main turn
    /// that released the hold, so minutes later a start with a failing device
    /// suppressed still changes nothing.
    func test_aHoldReleasedWithNoPlaybackStartPending_doesNotArmALaterStart() async throws {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = CountingFailingCapture()
        let handler = AudioSessionInterruptionHandler()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_stale_flag"
        )
        service.startIfAllowed()
        let attempted = await waitUntil(timeout: 5) { capture.startAttempts == 1 }
        XCTAssertTrue(attempted, "precondition: the gate tried to start capture")
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "precondition: the failed start keeps listening off")

        // An interruption ends without resume, then an unrelated route change
        // releases the hold. No playback start is pending anywhere.
        postInterruption(.began)
        await drainMainQueue()
        postEnded(shouldResume: false)
        let held = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(held, "precondition: the ended without resume holds the gate")
        postRouteChange()
        let released = await waitUntil(timeout: 5) { !handler.endedWithoutResume }
        XCTAssertTrue(released, "precondition: the unrelated emission released the hold")
        await drainMainQueue(times: 3)
        XCTAssertFalse(handler.holdReleasedByOtherEmission,
                       "the one-shot flag dies with the turn that released the hold")

        // Minutes later the user taps play: the failing device stays suppressed.
        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await drainMainQueue(times: 3)
        XCTAssertEqual(capture.startAttempts, 1,
                       "a playback start with no hold and no in-flight release never retries the failing device")
        XCTAssertFalse(service.isListening, "listening stays off throughout")
    }

    /// A hold released by a non-trigger emission returns listening on its own,
    /// and a later play tap does no harm. Release by an emission that re-publishes
    /// the same values (a ModelsReady republish — not a genuine trigger, so it
    /// does not re-arm) flips `isInterrupted`, which re-runs the gate through the
    /// normal path; the re-run re-acquires by itself. The only state where a later
    /// playback start finds nothing to act on has a failed-start suppression
    /// standing, and there not retrying is pinned by
    /// `test_aHoldReleasedWithNoPlaybackStartPending_doesNotArmALaterStart`.
    /// Regression pin for the review bot's "stranded listening" reading of the
    /// playback-start sink: there is no stranded state without a suppression.
    func test_aHoldReleasedByANonTriggerEmission_returnsListeningOnItsOwn_andALaterPlayTapIsHarmless() async throws {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        let handler = AudioSessionInterruptionHandler()
        var ignoredMonitor: LiveConditionMonitor?
        var ignoredRouteMonitor: IOSAudioRouteMonitor?
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_later_turn",
            conditionMonitorOut: &ignoredMonitor,
            routeMonitorOut: &ignoredRouteMonitor,
            tickBox: TickBox()
        )
        let monitor = try XCTUnwrap(ignoredMonitor)
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening on the fake isolated route")
        let routerReady = await waitUntil(timeout: 5) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "precondition: the router settled before the interruption")

        // The interruption ends without resume; a same-values ModelsReady
        // re-publish then releases the hold.
        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "began stops listening")
        postEnded(shouldResume: false)
        let held = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(held, "precondition: the ended without resume holds the gate")
        // A re-publication of the same ModelsReady values is an emission that is
        // NOT a genuine trigger, so it does not re-arm: the release's gate re-run
        // still starts a fresh acquisition, and listening recovers on its own.
        monitor.updateModelsReady(.allowed)
        let released = await waitUntil(timeout: 5) { !handler.endedWithoutResume }
        XCTAssertTrue(released, "precondition: the unrelated emission released the hold")
        let selfRecovered = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(selfRecovered,
                      "a hold released by a non-trigger emission returns listening on its own")
        let routerSettledAgain = await waitUntil(timeout: 5) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerSettledAgain, "precondition: the router settled after the recovery")

        // A later play tap finds no hold and no flag; it must change nothing:
        // listening stays on and capture was not stopped and restarted.
        let startsAfterRecovery = capture.startCount
        NotificationCenter.default.post(name: Constants.Notifications.playbackStarted, object: nil)
        await drainMainQueue(times: 3)
        XCTAssertTrue(service.isListening, "a later play tap leaves the recovered listening alone")
        XCTAssertEqual(capture.startCount, startsAfterRecovery,
                       "a later play tap does not stop and restart the recovered capture")
    }

    /// Exposure is refreshed only on a route-change notification. If the
    /// session's route changes with no notification (the hole Android's PR
    /// 231 had), the exposure stays stale and, since the tick now re-reads
    /// the route on EVERY off tick before deciding recoverability, the next
    /// tick sees the healthy route and listening returns.
    ///
    /// Red before the tick refreshed the route on every off tick: the
    /// release had left `noMic`, `isRecoverable` called that stable, and the
    /// tick's `refreshRoute` only ran for a recoverable state — so nothing
    /// ever re-read the route and the gate stayed off.
    func test_routeChangedWithNoNotification_exposureRecoversOnNextTick() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("built-in", .builtInMic)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        // Availability is not selection: the attempt fails before any
        // selection — the configured session exposes no post-configure
        // candidates, so acquisition ends with no candidate and never
        // reaches the confirmation wait — and no route-change notification
        // is posted. The attempt spent the route dedup and the gate stays
        // off. The failed attempt's release restores `.playback`: the live
        // route carries no input (`.noMic`) and the fake posts no
        // notification for it.
        session.selectionTakesEffect = false
        session.postsCategoryChangeNotification = false
        var monitor: LiveConditionMonitor?
        var routeMonitor: IOSAudioRouteMonitor?
        let tickBox = TickBox()
        let service = makeOfflineGateService(
            session: session,
            capture: SucceedingCapture(),
            handler: AudioSessionInterruptionHandler(),
            prefix: "backstop_route_refresh",
            isPlaybackActive: { true },
            conditionMonitorOut: &monitor,
            routeMonitorOut: &routeMonitor,
            tickBox: tickBox
        )
        service.startIfAllowed()
        // Wait for the one acquisition attempt to finish and its route to be
        // released: the fake drops the input port (no notification), so the
        // exposure falls to `.noMic` — the stale state the tick must refresh.
        await waitUntil(timeout: 5) { routeMonitor?.micExposure == .noMic }
        XCTAssertEqual(routeMonitor?.micExposure, .noMic,
                       "precondition: the failed attempt spent the route and the release left a stale noMic exposure")
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "the noMic posture refuses acquisition")

        // The session's live route becomes an isolated headset mic, but no
        // route-change notification fires: exposure stays stale.
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        await drainMainQueue()
        XCTAssertFalse(service.isListening, "no notification: the gate is still off")
        XCTAssertEqual(routeMonitor?.micExposure, .noMic,
                       "precondition: exposure is stale before the tick")

        tickBox.fire()
        // Synchronous: the tick's own refresh flips the exposure right here.
        // An assertion made only after the wait loop would also pass on a
        // later acquisition (the live route key changes with the session's
        // input, so a new attempt refreshes the route itself) — that is a
        // different path and does not test the tick.
        XCTAssertEqual(routeMonitor?.micExposure, .isolated,
                       "the tick's own refresh flips the stale exposure before anything is awaited")
        let returned = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(returned, "the tick re-reads the route and the exposure recovers")
        XCTAssertEqual(routeMonitor?.micExposure, .isolated)
    }

    /// Task 10's gate-level red test: the gate is stuck off with no event —
    /// the conflict's live source already recovered, but no notification
    /// fired, so no gate emission happens — and listening comes back only
    /// through the backstop tick (fails with the tick unwired: the pre-tick
    /// assert pins the stuck state).
    func test_gateStuckOffWithNoEvent_recoversOnlyThroughTheBackstopTick() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        var monitor: LiveConditionMonitor?
        var ignoredRouteMonitor: IOSAudioRouteMonitor?
        let tickBox = TickBox()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: AudioSessionInterruptionHandler(),
            prefix: "backstop_tick_recovery",
            isPlaybackActive: { true },
            conditionMonitorOut: &monitor,
            routeMonitorOut: &ignoredRouteMonitor,
            tickBox: tickBox
        )
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening on the fake isolated route")

        // The gate turns off through a conflict block. The live source it is
        // sampled from is already `allowed` (no other audio in the test
        // session) — but no notification reports the recovery, so the gate
        // never re-emits on its own: this is the stuck state.
        monitor?.conflicts = GateConflicts(
            notOnCall: .allowed,
            notCasting: .allowed,
            batteryOk: .allowed,
            otherAppPlaying: .blocked(reason: "other_app_playing")
        )
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "the conflict block takes listening off")
        await drainMainQueue()
        XCTAssertFalse(service.isListening,
                       "with no event the gate stays off — the state the backstop exists for")

        // The capture stop must not have cancelled the backstop's handle:
        // the tick is needed precisely when the gate goes off. Then one backstop
        // tick re-samples the conflicts from the live source, and the recovery
        // runs through the normal gate path. (With a cancel restored inside
        // `stopCapture`, the cancelled assert here goes red — the injected
        // scheduler's handle records it.)
        XCTAssertFalse(tickBox.cancelled, "a capture stop must not cancel the backstop")
        tickBox.fire()
        let returned = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(returned, "the tick re-samples the stale conflict and listening returns")
    }

    func test_beganInterruption_stopsService() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        let service = makeOfflineGateService(
            session: session,
            capture: SessionAwareCapture(monitorSession: session),
            handler: AudioSessionInterruptionHandler(),
            prefix: "interruption_began"
        )

        // Start the service (this sets up the gate subscription)
        service.startIfAllowed()

        // The control needs the gate genuinely listening, or the assertion below is
        // vacuous: on the offline fixture the gate reaches listening through the fake
        // route (fake session's isolated HFP route, fake gate inputs, fake session
        // activation), so isListening must be true before any interruption. Assert
        // the precondition so a fixture failure is loud instead of passing silently.
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening on the offline fake route")

        // Post interruption began
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )

        // The handler receives on the main queue, so the stop lands after this post
        // returns. Wait for the state rather than asserting straight after posting:
        // asserting immediately passes only where the service never started listening
        // (no exposed route), and fails where it genuinely did — which is what CI does.
        await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertFalse(service.isListening,
                       "a began interruption must stop listening")
    }

    /// Ended with shouldResume must reactivate the session BEFORE capture starts,
    /// and listening must stay stopped until that ended notification arrives.
    /// Fully offline: fake session with an isolated route, offline ASR/router
    /// doubles, loopback client, injected reactivation - no host audio hardware,
    /// no live downloads.
    func test_endedInterruptionWithShouldResume_reactivatesSession() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        // Measured on the platform: the began-stop's release restores
        // `.playback`, whose route carries no input. The resume's acquisition
        // reconfigures the session against the still-connected candidate.
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: AudioSessionInterruptionHandler(),
            prefix: "interruption_resume"
        )
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: the gate must reach listening on the fake isolated route")

        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "the began interruption must stop listening")

        // The gate input must HOLD the closed state: no route settle or unrelated
        // emission may re-arm listening while the interruption stands. An ordered
        // main-queue drain lets every pending emission run before the assertion.
        await drainMainQueue(times: 3)
        XCTAssertFalse(service.isListening,
                       "listening must stay stopped until the ended notification")
        XCTAssertFalse(session.isActive,
                       "nothing may reactivate the session while the interruption stands")

        postEnded(shouldResume: true)
        let resumed = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumed, "ended with shouldResume reopens the gate")
        XCTAssertTrue(session.isActive, "the reactivation precedes capture start")
        XCTAssertTrue(capture.activeAtLastStart == true,
                      "capture must start on an already-ACTIVE session, proving the reactivation ran first")
    }

    /// Capture double that records whether the session was ACTIVE when capture
    /// (re)started, so the control can prove reactivation precedes capture.
    final class SessionAwareCapture: NativeAudioCapture {
        let monitorSession: FakeAudioSessionControlling
        private(set) var activeAtLastStart: Bool?
        private let lock = NSLock()
        private var starts = 0
        var startCount: Int {
            lock.lock(); defer { lock.unlock() }
            return starts
        }
        init(monitorSession: FakeAudioSessionControlling) {
            self.monitorSession = monitorSession
            super.init(session: FakeCaptureAudioSession())
        }
        override func start() throws {
            lock.lock(); starts += 1; lock.unlock()
            activeAtLastStart = monitorSession.isActive
        }
    }

    /// A began interruption must hold the gate CLOSED, not just stop capture once:
    /// every gate-input emission (route settle, context flip, grace tick) re-runs
    /// `start(in:)`, so without the interruption as an input the mic re-arms during
    /// a phone call or Siri. Fully offline: a fake session presents an eligible
    /// (isolated) route, offline ASR/router model doubles stand in for the real
    /// models, and the session reactivation is the injected fake - no host audio
    /// hardware, no sleeps.
    func test_anActiveInterruptionKeepsTheGateClosedThroughRouteReevaluation() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        let lifecycle = RecordingMicLifecycleSink()
        let capture = SessionAwareCapture(monitorSession: session)
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("interruption_gate_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)
        let suiteName = "interruption_gate_\(UUID().uuidString)"
        let cloudDefaults = UserDefaults(suiteName: suiteName)!
        cloudDefaults.set("https://127.0.0.1:1", forKey: CloudConfig.baseURLKey)
        addTeardownBlock { cloudDefaults.removePersistentDomain(forName: suiteName) }
        let handler = AudioSessionInterruptionHandler()
        let assembly = VoiceControlAssembly(interruptionHandler: handler)
        let service = assembly.buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            lifecycleSink: lifecycle,
            conditionMonitor: eligibleConditionMonitor(),
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: modelManager,
            clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") },
            cloudConfig: CloudConfig(defaults: cloudDefaults),
            asrBackend: { FakeAsrBackend() }
        )!
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: the gate must reach listening on the fake isolated route")
        XCTAssertEqual(session.configureCount, 0,
                       "an already-isolated route reaches capture without an acquisition")
        XCTAssertNotNil(capture.activeAtLastStart)

        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "began stops listening")
        XCTAssertTrue(lifecycle.records.contains {
            $0.event == "mic_capture_stopped" && $0.reasons == ["audio_session_reclaimed"]
        }, "the ordered stop keeps the audio_session_reclaimed diagnostic")
        XCTAssertEqual(session.configureCount, 0, "began cancels acquisition, none was running")

        // Route re-evaluation #1 while the interruption is active: the route drops
        // to no input. The candidate stays available AFTER configure, so if the
        // closed gate wrongly scheduled an acquisition it would fully proceed and
        // the counts below would move.
        session.availableAfterConfigure = [hfpPort("bt-mic-x", .bluetoothHFP)]
        session.inputs = []
        postRouteChange()
        let dropped = await waitUntil(timeout: 5) { service.micExposure == .noMic }
        XCTAssertTrue(dropped, "route re-evaluation observed (exposure dropped)")
        // Give a WRONGFULLY scheduled acquisition its turn before asserting it
        // never happened - the drain only ever strengthens the negative assertion.
        await drainMainQueue()
        XCTAssertFalse(service.isListening)
        // Measured on the platform: the began-stop's release drops the route
        // input, so the gate passes through `off(noMicrophone)` before the
        // interruption hold lands. Whether the connected candidate schedules
        // its acquisition inside that window is a main-queue ordering race.
        // Pin the invariant, not the race: no capture during the hold, and no
        // FURTHER acquisition once it landed.
        let configuresAtHold = session.configureCount

        // Route re-evaluation #2: an eligible (isolated) route returns. The gate
        // must STILL be closed - this is the emission that re-armed capture before
        // the interruption became a gate input.
        session.inputs = [hfpPort("bt-mic-2", .bluetoothHFP)]
        postRouteChange()
        let reisolated = await waitUntil(timeout: 5) { service.micExposure == .isolated }
        XCTAssertTrue(reisolated, "route re-evaluation observed (exposure isolated again)")
        XCTAssertFalse(service.isListening,
                       "an active interruption keeps the gate closed through a route re-evaluation")
        XCTAssertEqual(session.configureCount, configuresAtHold, "no further acquisition while the interruption holds")

        // ended WITHOUT shouldResume: the system declined resume. First OBSERVE
        // that the ended was processed (the hold flips on), THEN assert nothing
        // started, THEN drive the next unrelated emission - the hold release.
        postEnded(shouldResume: false)
        let holdRecorded = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(holdRecorded, "the no-resume ended was processed and left the hold standing")
        XCTAssertFalse(service.isListening,
                       "an ended without resume must not start capture or acquisition on its own")
        XCTAssertEqual(session.configureCount, configuresAtHold, "the hold releases no new acquisition")
        session.inputs = [hfpPort("bt-mic-3", .bluetoothHFP)]
        postRouteChange()
        let resumedAfterRelease = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumedAfterRelease, "the released hold resumes through the normal gate path")
        XCTAssertEqual(session.configureCount, 0,
                       "resume needs no acquisition on the isolated fake route")

        // A full began → ended WITH shouldResume: reactivation (the injected fake
        // session) lands BEFORE capture restarts.
        postInterruption(.began)
        let stoppedAgain = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stoppedAgain, "the second began actually stops capture")
        session.isActive = false  // reset: only the reactivation under test may set it
        postEnded(shouldResume: true)
        let resumed = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumed, "ended with shouldResume reopens the gate and capture resumes")
        XCTAssertTrue(capture.activeAtLastStart ?? false,
                      "reactivation precedes capture: capture restarted on an active session")
        XCTAssertEqual(session.configureCount, configuresAtHold + 1,
                       "the resume's acquisition reconfigures once (measured: the released route carries no input)")
    }

    /// A FAILED session reactivation must not arm capture: the gate stays closed
    /// (the same hold as a no-resume ended) and reopens only on the next
    /// unrelated emission. The route here is acquisition-eligible (no input but
    /// an available external candidate), so the no-acquisition assertion is
    /// real: a wrongfully scheduled acquisition would proceed and move the
    /// session counts.
    func test_aFailedReactivationHoldsTheGateClosedUntilTheNextEmission() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        var failReactivation = false
        let handler = AudioSessionInterruptionHandler()
        let assembly = VoiceControlAssembly(interruptionHandler: handler)
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("interruption_react_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)
        let suiteName = "interruption_react_\(UUID().uuidString)"
        let cloudDefaults = UserDefaults(suiteName: suiteName)!
        cloudDefaults.set("https://127.0.0.1:1", forKey: CloudConfig.baseURLKey)
        addTeardownBlock { cloudDefaults.removePersistentDomain(forName: suiteName) }
        let service = assembly.buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            sessionReactivator: {
                if failReactivation {
                    throw NSError(domain: "reactivation", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "reactivation failed"])
                }
            },
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: modelManager,
            clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") },
            cloudConfig: CloudConfig(defaults: cloudDefaults),
            asrBackend: { FakeAsrBackend() }
        )!
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening via acquisition on the candidate route")
        let configuresAtListen = session.configureCount
        XCTAssertGreaterThanOrEqual(configuresAtListen, 1,
                                    "the initial arm went through the acquisition path")
        // The natural BK 659 race: the intent router's FIRST `ensureReady()` resolved
        // AFTER the interruption ended, so its ModelsReady emission landed inside the
        // ended→poll window and released the hold before the flag was ever observed.
        // Settle the router before the interruption so the window is empty by
        // construction; the forced version of that emission is pinned by
        // test_aHoldReleasedByALateEmissionLeavesTheGateOffTheInterruption.
        let routerReady = await waitUntil(timeout: 5) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "precondition: the router's ModelsReady settled before the interruption")

        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "began stops listening")
        let configuresAfterBegan = session.configureCount

        failReactivation = true
        postEnded(shouldResume: true)
        let held = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(held, "a failed reactivation records the hold instead of reopening the gate")
        // Let a wrongful start AND its acquisition task their turn before
        // asserting neither happened - the drain only ever strengthens the
        // negative assertion.
        await drainMainQueue()
        XCTAssertFalse(service.isListening,
                       "capture must not start on a session whose reactivation failed")
        XCTAssertEqual(session.configureCount, configuresAfterBegan,
                       "the closed gate schedules no acquisition")

        failReactivation = false
        session.inputs = [hfpPort("bt-mic-2", .bluetoothHFP)]
        postRouteChange()
        let resumed = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumed, "the next unrelated emission releases the hold")
    }

    /// BK 659's race made deterministic. The natural version: the intent
    /// router's first `ensureReady()` resolves LATE, so its ModelsReady gate
    /// emission lands between the failed reactivation's hold and the first
    /// poll of the flag — the hold is recorded and released before anyone
    /// observes it. Waiting for the router here removes the natural race;
    /// the route change posted right after `postEnded` re-creates the
    /// late-emission window deterministically (its main-queue hop is enqueued
    /// behind the ended's, so it is processed after the hold is recorded and
    /// before this test can poll).
    ///
    /// What is asserted is the END STATE, not the transient hold: the hold is
    /// released by the unrelated emission AND the gate actually moved off
    /// `audioSessionInterrupted`, re-running the normal path with the current
    /// inputs. In BK 659 the flag was cleared but the gate description never
    /// changed — a stale `audioSessionInterrupted` posture the route change
    /// five seconds later still had to leave. A stale posture here is the
    /// production bug this test pins.
    func test_aHoldReleasedByALateEmissionLeavesTheGateOffTheInterruption() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        // A REAL input at arm time, not `availableAfterConfigure`: the candidate
        // acquisition would re-listen on its own after the hold release (it is
        // what re-armed capture in this test's first run), and that artifact
        // would drown the contract under test.
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        var failReactivation = false
        var reactivationAttempts = 0
        let handler = AudioSessionInterruptionHandler()
        let assembly = VoiceControlAssembly(interruptionHandler: handler)
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("interruption_late_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)
        let suiteName = "interruption_late_\(UUID().uuidString)"
        let cloudDefaults = UserDefaults(suiteName: suiteName)!
        cloudDefaults.set("https://127.0.0.1:1", forKey: CloudConfig.baseURLKey)
        addTeardownBlock { cloudDefaults.removePersistentDomain(forName: suiteName) }
        let service = assembly.buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            sessionReactivator: {
                reactivationAttempts += 1
                if failReactivation {
                    throw NSError(domain: "reactivation", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "reactivation failed"])
                }
            },
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: modelManager,
            clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") },
            cloudConfig: CloudConfig(defaults: cloudDefaults),
            asrBackend: { FakeAsrBackend() }
        )!
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening via acquisition on the candidate route")
        // The natural race came from a LATE ModelsReady emission; settle the
        // router first so no unrelated emission of that kind arrives on its own.
        let routerReady = await waitUntil(timeout: 5) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "precondition: the router's ModelsReady settled before the interruption")

        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "began stops listening")

        failReactivation = true
        postEnded(shouldResume: true)
        postRouteChange()
        let released = await waitUntil(timeout: 5) { !handler.endedWithoutResume }
        XCTAssertTrue(released, "the unrelated emission released the hold before any poll saw it set")
        await drainMainQueue()
        // Prove the hold path RAN (asserted after the drain, once the ended was
        // processed): exactly one reactivation attempt, made while reactivation
        // was failing. Without this the `!endedWithoutResume` wait above passes
        // vacuously if the ended notification never reached the failing
        // reactivation. (Waiting for the flag to be SET first cannot work here -
        // the route change releases it before any poll can run, which is the
        // race under test.)
        XCTAssertEqual(reactivationAttempts, 1,
                       "the ended-with-failed-reactivation path ran exactly once")
        // The release re-runs the gate through the NORMAL path with the CURRENT
        // inputs — here the armed input is still present, so the gate reopens and
        // capture restarts (the same semantics as the original test's recovery
        // tail). The invariant this test pins is the ANTI-659 one: the gate
        // description must leave `audioSessionInterrupted` with the release. In
        // BK 659 the flag was cleared but the description stayed stale for five
        // seconds, and the route change had to transition FROM the interruption
        // posture; if re-entrant delivery ever drops again, this goes red.
        // Measured on the platform: the release restores `.playback`, whose
        // route carries no input, so the gate lands `off(noMicrophone)` — not
        // listening, but still off the interruption posture.
        XCTAssertFalse(service.isListening,
                       "the released route carries no input; the gate does not reopen")
        XCTAssertEqual(service.gateStateForTesting, "off(noMicrophone)",
                       "the gate must land off the interruption after the release, not keep the stale posture")
        XCTAssertNotEqual(service.gateStateForTesting, "off(audioSessionInterrupted)",
                          "explicitly not the interruption posture, so a gateDescription rename fails clearly")
    }

    /// A call ends WITHOUT resume (the system declined; the hold is recorded).
    /// Nothing else changes — no route change, no blocker clearing — so the old
    /// release path ("the next unrelated emission") never fires and listening
    /// would stay off indefinitely. The user tapping play on our own episode is
    /// the event that releases the hold: listening comes back.
    func test_aPlaybackStartReleasesTheNoResumeHold_listeningReturns() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [hfpPort("bt-out", .bluetoothA2DP)]
        session.inputs = [hfpPort("bt-mic", .bluetoothHFP)]
        // The release's re-run re-acquires; give the fake session the candidate
        // the acquisition confirms against (same shape as the resume test).
        session.available = [hfpPort("bt-mic", .bluetoothHFP)]
        session.availableAfterConfigure = [hfpPort("bt-mic", .bluetoothHFP)]
        let capture = SessionAwareCapture(monitorSession: session)
        let handler = AudioSessionInterruptionHandler()
        let service = makeOfflineGateService(
            session: session,
            capture: capture,
            handler: handler,
            prefix: "interruption_playback_release"
        )
        service.startIfAllowed()

        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "precondition: listening on the fake isolated route")
        let routerReady = await waitUntil(timeout: 5) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "precondition: the router settled before the interruption")

        postInterruption(.began)
        let stopped = await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertTrue(stopped, "began stops listening")

        postEnded(shouldResume: false)
        let held = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(held, "an ended without resume records the hold")
        await drainMainQueue()
        XCTAssertFalse(service.isListening,
                       "the condition under test: nothing else changed, so listening stays off")

        // The user taps play on our own episode.
        NotificationCenter.default.post(
            name: Constants.Notifications.playbackStarted,
            object: nil
        )
        let returned = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(returned,
                      "our playback starting releases the hold and listening comes back")
    }

    /// Ordered main-queue drain: enqueue a marker behind everything already
    /// queued (notification deliveries, gate evaluations, scheduled acquisition
    /// tasks); when it runs, all of them have run. Replaces fixed sleeps.
    private func drainMainQueue(times: Int = 2) async {
        for _ in 0..<times {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    private func hfpPort(_ uid: String, _ type: AVAudioSession.Port) -> AudioPort {
        AudioPort(portType: type, uid: uid)
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType) {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue]
        )
    }

    private func postEnded(shouldResume: Bool) {
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey:
                    shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0
            ]
        )
    }

    private func postRouteChange() {
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue]
        )
    }

    private func eligibleConditionMonitor() -> LiveConditionMonitor {
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        monitor.conflicts = GateConflicts(
            notOnCall: .allowed,
            notCasting: .allowed,
            batteryOk: .allowed,
            otherAppPlaying: .allowed
        )
        return monitor
    }

    /// Polls off the main actor: polling on main would compete with the main-queue
    /// delivery being awaited.
    @discardableResult
    private nonisolated func waitUntil(timeout: TimeInterval,
                                       _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // Read on the main actor: the notifications and their synchronous
            // gate evaluations are delivered on main, so polling there never
            // races a half-applied emission.
            if await MainActor.run { condition() } { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
