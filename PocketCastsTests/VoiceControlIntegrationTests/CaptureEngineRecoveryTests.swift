import AVFoundation
import XCTest
@testable import podcasts

/// Capture recovery after an `AVAudioEngineConfigurationChange` or an
/// `AVAudioSession.mediaServicesWereResetNotification` (plan voice-control-core
/// Step 7 follow-up to PR 73). Both notifications kill the engine and its tap
/// without any route change or exposure flip, so no gate emission runs, the
/// end is never accounted, and the bounded restart rule never fires: listening
/// dies silently. Each fix's test fails without it.
///
/// The service must treat both as an *autonomous* capture end — the same
/// accounting as a capture fault, not a user stop — granting exactly one
/// automatic restart through the same start path, and withholding (with
/// `mic_restart_withheld`) when the dying run was itself an under-60 s
/// restart. Nothing here changes the route or the gate: the restart re-enters
/// the still-`.listening` gate state.
@MainActor
final class CaptureEngineRecoveryTests: XCTestCase {

    /// Stages the device-change race: the epoch advances without the gate's
    /// route-change path running, so the gate has not processed the change
    /// when the interruption report arrives.
    private final class BumpableRouteMonitor: IOSAudioRouteMonitor {
        private var bumps: UInt = 0
        func bumpDeviceEpoch() { bumps += 1 }
        override var physicalDeviceChangeEpoch: UInt { super.physicalDeviceChangeEpoch + bumps }
    }

    private func makeService(capture: NativeAudioCapture, routeMonitor: ((FakeAudioSessionControlling) -> IOSAudioRouteMonitor)? = nil, conditionMonitor: LiveConditionMonitor? = nil) -> (service: VoiceControlService, session: FakeAudioSessionControlling) {
        // Mirror the bounded-restart harness: a BT mic route so capture starts
        // isolated, deterministically, without touching the shared session.
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: .bluetoothA2DP, uid: "bt-out")]
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.availableAfterActivate = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        let service = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            conditionMonitor: conditionMonitor,
            capture: capture,
            routeMonitor: routeMonitor?(session),
            inference: FakeLfmInference(),
            modelManager: offlineModelManagerForTesting(),
            asrBackend: { FakeAsrBackend() }
        )!
        return (service, session)
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// An engine configuration change while listening is an autonomous end:
    /// one restart through the same start path. A second quick death is
    /// withheld, and a device trigger re-arms.
    func test_engineConfigurationChange_restartsOnce_thenSecondDeathIsWithheld() async throws {
        let capture = InterruptibleCapture()
        let (service, _) = makeService(capture: capture)
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the first capture runs")

        // Death 1: the engine is reconfigured (e.g. the route's hardware
        // description changed under a live engine). Autonomous end → restart.
        capture.fireEngineConfigurationChange()
        // Wait for the restart itself, not isListening (true from the start).
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        XCTAssertTrue(service.isListening, "the interrupted capture restarts through the same start path")

        // Death 2: the restarted capture dies quickly. Withheld: no restart,
        // and it stays off even if the engine dies again — the budget is spent.
        capture.fireEngineConfigurationChange()
        await settle()
        XCTAssertFalse(service.isListening, "a withheld restart does not restart again")
        capture.fireEngineConfigurationChange()
        await settle()
        XCTAssertFalse(service.isListening, "still withheld: the budget is spent until a trigger")

        // A device trigger re-arms; capture comes back.
        postRouteChange(reason: .newDeviceAvailable)
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "a genuine trigger re-arms the withheld restarts")
    }

    /// A media-services reset (mediaserverd restarted) is the same autonomous
    /// end through the same path; the next start reconfigures the invalidated
    /// session through the normal capture start.
    func test_mediaServicesReset_restartsThroughTheSamePath() async throws {
        let capture = InterruptibleCapture()
        let (service, _) = makeService(capture: capture)
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }

        capture.fireMediaServicesReset()
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the reset-recapture restart runs through the same start path")
    }

    /// Both live observers forward to the seam with their reason: the engine
    /// configuration change (scoped to the engine) and the media-services
    /// reset (session-wide). The capture deliberately does NOT stop the
    /// engine here — the owner's teardown owns the engine; the seam only
    /// reports.
    func test_liveCapture_forwardsBothNotificationsToTheSeam() throws {
        let capture = NativeAudioCapture(session: FakeCaptureAudioSession())
        let both = XCTestExpectation(description: "both observers fired")
        both.expectedFulfillmentCount = 2
        var reasons: [String] = []
        let lock = NSLock()
        capture.onCaptureInterrupted = { reason, _ in
            lock.lock()
            reasons.append(reason)
            lock.unlock()
            both.fulfill()
        }

        capture.registerInterruptionObservers()
        defer { capture.removeInterruptionObservers() }

        NotificationCenter.default.post(
            name: NSNotification.Name.AVAudioEngineConfigurationChange,
            object: capture.engine
        )
        NotificationCenter.default.post(
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )

        wait(for: [both], timeout: 2)
        XCTAssertEqual(reasons, ["engine_configuration_change", "media_services_reset"])

    }

    /// While not capturing, no observers are registered (they live only
    /// between `start()` and `stop()`), so the same notification is ignored.
    func test_engineConfigurationChange_whileNotRunning_isIgnored() throws {
        let capture = NativeAudioCapture(session: FakeCaptureAudioSession())
        capture.onCaptureInterrupted = { _, _ in
            XCTFail("a notification while not capturing must not fire the seam")
        }

        NotificationCenter.default.post(
            name: NSNotification.Name.AVAudioEngineConfigurationChange,
            object: capture.engine
        )
    }

    /// A stale report must not kill the capture that replaced it. The engine
    /// configuration change ALSO fires on ordinary hardware changes — exactly
    /// when the gate stops and restarts capture through its own path — so a
    /// notification queued by the old capture can arrive after the restart,
    /// carrying its (now old) session. The fence drops it; without the fence
    /// it accounts the RESTARTED capture's death (ran_ms near 0) and
    /// withholds, leaving listening off.
    func test_staleReport_afterGateRestart_isDropped() async throws {
        let capture = InterruptibleCapture()
        let (service, _) = makeService(capture: capture)
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the first capture runs")

        // A live report for the first session restarts capture (generation 2,
        // budget half-spent — one restart granted).
        capture.fireEngineConfigurationChange()
        // Wait for the RESTART itself (a new tap session), not isListening:
        // the original capture is still listening until the queued handler
        // stops it, so isListening is true from the start.
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        XCTAssertTrue(service.isListening, "the first interruption restarts once")

        // Now the OLD capture's report arrives (session 1, the generation the
        // restart replaced). Dropped: the restarted capture survives.
        capture.fireStale("engine_configuration_change", session: 1)
        await settle()
        XCTAssertTrue(service.isListening, "the stale report does not kill the restarted capture")
    }

    /// The race window the engine-side fence cannot close: a report passes
    /// the fence while its session is still current, but the gate stops and
    /// restarts capture on the main actor BEFORE the report's task runs.
    /// Delivered back-to-back here: the first restarts, the second — queued
    /// while its session was current, running after the restart — must be
    /// dropped at the point of action, not kill the restarted capture.
    func test_report_queuedWhileCurrent_runningAfterRestart_isDropped() async throws {
        let capture = InterruptibleCapture()
        let (service, _) = makeService(capture: capture)
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the first capture runs")

        // Both reports pass the engine fence (session still current when
        // they arrive); the restart happens between their tasks.
        capture.fireEngineConfigurationChange()
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        await settle()
        XCTAssertTrue(service.isListening, "the queued-after-restart report does not kill the restarted capture")
    }

    /// The device-change race, staged per the exemption's contract: the epoch
    /// moves, the report wins the race against the gate's emission, and the
    /// death must not count — no accounting, and the restarted run is not a
    /// restart run, so the NEXT death (a genuine fault within 60 s) is
    /// granted, not withheld.
    func test_deviceChangeRace_restartsWithoutSpendingTheBudget() async throws {
        let capture = InterruptibleCapture()
        var monitor: BumpableRouteMonitor!
        let (service, session) = makeService(capture: capture) { session in
            let m = BumpableRouteMonitor(audioSession: session)
            monitor = m
            return m
        }
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the first capture runs")

        monitor.bumpDeviceEpoch()
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        await settle()
        XCTAssertTrue(service.isListening, "the device-caused death restarts without accounting")
        // The device-caused restart keeps its acquisition, like the autonomous
        // one: the restart stays invisible, so the "listening" cue plays once
        // — from the first start only. A release path re-enters through the
        // gate later and replays it.
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the device-caused restart replays no listening cue")

        // A genuine fault of the new run within 60 s: granted, not withheld —
        // the exempt death spent nothing. Wait for the NEXT session (captured
        // before the fire) so the assertion proves a second restart happened.
        let restartedSession = capture.tapSession
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != restartedSession }
        await settle()
        XCTAssertTrue(service.isListening, "a later death within 60 s is not withheld")
    }

    /// The autonomous restart must keep the input it acquired. The mic exists
    /// only through the acquired selection, so the death's own stop must not
    /// release it: a release restores `.playback`, which exposes no inputs —
    /// exposure flips to `.noMic` inline, while nothing can react to the
    /// emission (`isStopping`), and the restart then finds a gate it cannot
    /// re-enter, so capture stays dead.
    func test_autonomousRestart_keepsTheAcquiredInput() async throws {
        let capture = InterruptibleCapture()
        let (service, session) = makeService(capture: capture)
        // The mic is no longer selectable, so the input exists ONLY through the
        // acquired selection: a session released back to `.playback` (which is
        // what the release does) reports no input at all.
        session.available = []
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the acquisition selected the headset input")

        let deathSession = capture.tapSession
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != deathSession }
        await settle()
        XCTAssertTrue(service.isListening, "the granted restart keeps its acquisition and restarts")
        // The distinguishing pin: the death's stop must neither release the
        // route nor restore the playback category. Without the kept-session
        // fix the release runs (measured: a `.playback` route carries no
        // input), the gate re-listens through a fresh acquisition, and this
        // count moves — listening again, but by the broken path.
        XCTAssertEqual(session.restorePlaybackCount, 0,
                       "the granted restart never releases or tears the session down")
    }

    /// Each observer closure reports the session it was REGISTERED for, not
    /// whatever the tap session is at fire time. The closure carries the
    /// stamp as a captured constant; there is no shared field a delivery
    /// could read late. (The true in-flight interleave — an old closure
    /// running after re-registration — cannot be staged without a production
    /// seam: queue-nil delivery is synchronous on the posting thread, and
    /// re-registration removes the old closure. The fences drop whatever
    /// stale identity a delivery carries.)
    func test_observerClosure_reportsItsRegistrationSession() throws {
        let capture = InterruptibleCapture()
        var reported: [Int] = []
        let lock = NSLock()
        capture.onCaptureInterrupted = { _, session in
            lock.lock()
            reported.append(session)
            lock.unlock()
        }

        capture.tapSession = 1
        capture.registerInterruptionObservers()
        // The gate's stop+restart races the in-flight delivery: the tap
        // session has moved on by the time the notification fires. The
        // closure must still report ITS registration's session.
        capture.tapSession = 2
        NotificationCenter.default.post(
            name: NSNotification.Name.AVAudioEngineConfigurationChange,
            object: capture.engine
        )
        XCTAssertEqual(reported, [1], "the session-N closure reports N, not the fire-time tap session")

        // Re-register for N+1: the old closure is gone; the new one reports
        // the new registration's session even though the post is identical.
        capture.registerInterruptionObservers()
        NotificationCenter.default.post(
            name: NSNotification.Name.AVAudioEngineConfigurationChange,
            object: capture.engine
        )
        XCTAssertEqual(reported, [1, 2], "each registration stamps its own session")
        capture.removeInterruptionObservers()
    }

    /// An interruption-driven restart is invisible to the user: it must not
    /// replay the `.listeningStart` earcon. A NORMAL start still plays it.
    func test_interruptionRestart_playsNoListeningStartEarcon() async throws {
        let capture = InterruptibleCapture()
        let (service, _) = makeService(capture: capture)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1, "the normal start plays the earcon once")

        // The interruption-driven restart: same start path, no earcon.
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        await settle()
        XCTAssertTrue(service.isListening, "the restart runs")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1, "the invisible restart replays nothing")
    }

    /// A restart the gate itself runs because the route moved (a headset or
    /// Bluetooth swap) is invisible too: the capture resumes, so it must not
    /// replay the `.listeningStart` earcon. A NORMAL user start still plays it.
    func test_gateRouteChangeRestart_playsNoListeningStartEarcon() async throws {
        let capture = InterruptibleCapture()
        var monitor: BumpableRouteMonitor!
        let (service, session) = makeService(capture: capture) { session in
            let m = BumpableRouteMonitor(audioSession: session)
            monitor = m
            return m
        }
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")
        let firstSession = capture.tapSession

        // The headset disappears: with no input left, capture cannot continue,
        // and the gate stops it. No cue is due: the user did nothing.
        session.inputs = []
        session.available = []
        postRouteChange(reason: .oldDeviceUnavailable)
        await waitUntil(timeout: 5) { !service.isListening }
        let afterStop = capture.tapSession
        // The replacement headset appears: the gate restarts capture by itself.
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.availableAfterActivate = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        postRouteChange(reason: .newDeviceAvailable)
        await waitUntil(timeout: 5) { capture.tapSession > afterStop }
        await settle()
        XCTAssertTrue(service.isListening, "the route-change restart runs")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the gate's route-change restart replays no listening cue")
    }

    /// The route moving away and back without a physical device change (the
    /// same silent class as the startup exposure cycle, deterministically:
    /// off → listening right after the user's start) is a resume the gate
    /// runs by itself — the cue plays once, at the user's start.
    func test_grantedRouteResume_replaysNoListeningStartEarcon() async throws {
        let capture = InterruptibleCapture()
        let (service, session) = makeService(capture: capture)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")

        // The route moves away without any device change: capture stops, and
        // the restart budget grants one automatic restart.
        session.inputs = []
        postRouteChange(reason: .categoryChange)
        await waitUntil(timeout: 5) { !service.isListening }
        let afterStop = capture.tapSession

        // The route comes back: the gate restarts capture on its own.
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        postRouteChange(reason: .categoryChange)
        await waitUntil(timeout: 5) { capture.tapSession > afterStop }
        await settle()
        XCTAssertTrue(service.isListening, "the granted restart runs")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the granted route resume replays no listening cue")
    }

    /// Another app releasing audio (a conflict clearing) is one of the spec's
    /// silent resumes: the gate restarts capture, but the cue must not replay.
    func test_conflictClearing_replaysNoListeningStartEarcon() async throws {
        let capture = InterruptibleCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let (service, _) = makeService(capture: capture, conditionMonitor: monitor)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")

        // Another app takes audio: capture stops.
        monitor.conflicts = GateConflicts(
            notOnCall: .allowed,
            notCasting: .allowed,
            batteryOk: .allowed,
            otherAppPlaying: GateCondition.blocked(reason: "other_app_playing")
        )
        await waitUntil(timeout: 5) { !service.isListening }
        let afterStop = capture.tapSession

        // The other app releases audio: the gate restarts capture on its own.
        monitor.conflicts = GateConflicts(
            notOnCall: .allowed,
            notCasting: .allowed,
            batteryOk: .allowed,
            otherAppPlaying: .allowed
        )
        await waitUntil(timeout: 5) { capture.tapSession > afterStop }
        await settle()
        XCTAssertTrue(service.isListening, "the conflict-clearing restart runs")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the conflict-clearing restart replays no listening cue")
    }

    /// Turning voice control off and back on is a start the user asked for:
    /// the re-enable cues exactly once.
    func test_userReEnable_playsListeningStartEarconOnce() async throws {
        let capture = InterruptibleCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let (service, session) = makeService(capture: capture, conditionMonitor: monitor)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")

        // The user disables voice control through the same published condition
        // the settings toggle drives: capture stops.
        monitor.setup = GateSetup(
            enabledByUser: GateCondition.blocked(reason: "user_disabled"),
            deviceSupported: .allowed,
            modelsReady: .allowed,
            setupAllowsListening: .allowed
        )
        await waitUntil(timeout: 5) { !service.isListening }
        let afterStop = capture.tapSession

        // The user re-enables: capture starts again, and the cue marks it.
        monitor.setup = GateSetup(
            enabledByUser: .allowed,
            deviceSupported: .allowed,
            modelsReady: .allowed,
            setupAllowsListening: .allowed
        )
        await waitUntil(timeout: 5) { capture.tapSession > afterStop }
        await settle()
        XCTAssertTrue(service.isListening, "re-enabling voice control runs capture")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 2,
                       "the re-enable cues exactly once")

        // The latch is spent by that one start: a later gate-driven resume
        // (the route moves away and back, no device change) stays silent.
        session.inputs = []
        postRouteChange(reason: .categoryChange)
        await waitUntil(timeout: 5) { !service.isListening }
        let afterRouteLoss = capture.tapSession
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        postRouteChange(reason: .categoryChange)
        await waitUntil(timeout: 5) { capture.tapSession > afterRouteLoss }
        await settle()
        XCTAssertTrue(service.isListening, "the granted resume runs")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 2,
                       "the spent latch adds no cue to a later resume")
    }

    /// Listening losing its context stops capture; the context returning is
    /// the user loading something to listen to — a start they asked for, so
    /// it cues exactly once.
    func test_contextReturning_playsListeningStartEarconOnce() async throws {
        let capture = InterruptibleCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let (service, _) = makeService(capture: capture, conditionMonitor: monitor)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")

        // The context goes away (nothing loaded, app backgrounded): capture stops.
        monitor.context = .none
        await waitUntil(timeout: 5) { !service.isListening }
        let afterStop = capture.tapSession

        // The context returns (an episode is loaded): capture starts again,
        // and the cue marks the start the user asked for.
        monitor.context = .appInForeground
        await waitUntil(timeout: 5) { capture.tapSession > afterStop }
        await settle()
        XCTAssertTrue(service.isListening, "the context returning runs capture")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 2,
                       "the context returning cues exactly once")
    }

    /// A failed start must not spend the user's cause: when the re-enabled
    /// start fails once, the gate's later retry — the session the user asked
    /// for — cues exactly once.
    func test_failedStartAfterReEnable_retryCuesOnce() async throws {
        let capture = FailOnceCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        var routeMonitor: BumpableRouteMonitor!
        let (service, session) = makeService(capture: capture, routeMonitor: { session in
            let m = BumpableRouteMonitor(audioSession: session)
            routeMonitor = m
            return m
        }, conditionMonitor: monitor)
        var earcons: [EarconId] = []
        service.earconObserverForTesting = { id in earcons.append(id) }
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "the user's start plays the earcon once")

        // The user re-enables voice control, and this time the capture start
        // fails: nothing cues, and the user's cause is not spent.
        monitor.setup = GateSetup(
            enabledByUser: GateCondition.blocked(reason: "user_disabled"),
            deviceSupported: .allowed,
            modelsReady: .allowed,
            setupAllowsListening: .allowed
        )
        await waitUntil(timeout: 5) { !service.isListening }
        monitor.setup = GateSetup(
            enabledByUser: .allowed,
            deviceSupported: .allowed,
            modelsReady: .allowed,
            setupAllowsListening: .allowed
        )
        await settle()
        XCTAssertFalse(service.isListening, "the re-enabled start failed")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 1,
                       "a failed start plays no cue")

        // A genuine device change re-arms acquisition: the retry opens, and
        // the cue marks the session the user asked for.
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        session.availableAfterActivate = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic-2")]
        routeMonitor.bumpDeviceEpoch()
        postRouteChange(reason: .newDeviceAvailable)
        await waitUntil(timeout: 5) { service.isListening }
        await settle()
        XCTAssertTrue(service.isListening, "the retry runs capture")
        XCTAssertEqual(earcons.filter { $0 == .listeningStart }.count, 2,
                       "the retry after a failed start cues exactly once")
    }

    // MARK: helpers


    private func postRouteChange(reason: AVAudioSession.RouteChangeReason) {
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue]
        )
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Capture double whose start/stop never touch the real engine, and whose
/// interruptions the test fires directly. The overrides keep the real
/// observer lifecycle — the seam only reports while observers are live —
/// without starting the shared engine.
final class InterruptibleCapture: NativeAudioCapture {
    init() { super.init(session: FakeCaptureAudioSession()) }

    /// The registration's session, recorded when the observers went live:
    /// the fire helpers deliver THIS, mirroring the closure stamp, and a
    /// staged delivery without live observers mirrors no delivery at all.
    private var registrationSession: Int?

    override func start() throws {
        registerInterruptionObservers()
        registrationSession = tapSession
    }

    override func stop(keepSession: Bool) {
        removeInterruptionObservers()
        registrationSession = nil
    }

    /// Simulates the notification reaching a REGISTERED observer: only a live
    /// capture has observers, and the closure delivers the session it was
    /// registered for (the tap session at its registration).
    func fireEngineConfigurationChange() {
        guard let session = registrationSession else { return }
        engineConfigurationDidChange(session: session)
    }

    /// Simulates `AVAudioSession.mediaServicesWereResetNotification`.
    func fireMediaServicesReset() {
        guard let session = registrationSession else { return }
        mediaServicesWereReset(session: session)
    }

    /// Delivers a report with an EXPLICIT session, simulating a notification
    /// queued by an older registration that runs after a stop/restart.
    func fireStale(_ reason: String, session: Int) {
        onCaptureInterrupted?(reason, session)
    }
}

/// Capture whose second `start()` fails (the ones before and after succeed),
/// to drive the failed-start retry: the user's cause must survive a failed
/// start.
final class FailOnceCapture: NativeAudioCapture {
    private var attempts = 0
    init() { super.init(session: FakeCaptureAudioSession()) }

    override func start() throws {
        attempts += 1
        if attempts == 2 {
            throw NSError(
                domain: "FailOnceCapture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "capture start failed once"]
            )
        }
    }
}
