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

    private func makeService(capture: NativeAudioCapture, routeMonitor: IOSAudioRouteMonitor? = nil) -> (service: VoiceControlService, session: FakeAudioSessionControlling) {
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
            capture: capture,
            routeMonitor: routeMonitor,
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
        let monitor = BumpableRouteMonitor()
        let capture = InterruptibleCapture()
        let (service, session) = makeService(capture: capture, routeMonitor: monitor)
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the first capture runs")

        monitor.bumpDeviceEpoch()
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        await settle()
        XCTAssertTrue(service.isListening, "the device-caused death restarts without accounting")

        // A genuine fault of the new run within 60 s: granted, not withheld —
        // the exempt death spent nothing. Wait for the NEXT session (captured
        // before the fire) so the assertion proves a second restart happened.
        let restartedSession = capture.tapSession
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != restartedSession }
        await settle()
        XCTAssertTrue(service.isListening, "a later death within 60 s is not withheld")
    }

    /// The autonomous restart must keep the input it acquired. The headset is
    /// unplugged under a live capture: the death's own stop must not release
    /// the acquired input, because that release flips exposure to `.noMic`
    /// inline — while nothing can react to the emission (`isStopping`) — and
    /// the restart then finds a gate it cannot re-enter, so capture stays dead.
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

        // Headset unplugged: the port is gone and nothing is selectable. The
        // output stays, so the route is still external — only the mic is lost.
        session.inputs = []
        session.available = []
        let unplugSession = capture.tapSession
        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != unplugSession }
        await settle()
        XCTAssertTrue(service.isListening, "the granted restart keeps its acquisition and restarts")
    }

    /// BK 760's CI failure, staged: the mic exists only while acquisition
    /// holds it (no available inputs, diagnostic path), and the death is
    /// TRIGGERLESS — no device-change epoch moves. Stopping capture releases
    /// the route and the release's inline exposure refresh classifies
    /// `.noMic`, so on CI the death's re-entrant gate emission saw
    /// `.off(noMicrophone)` with the dedup still set, and the granted restart
    /// silently never happened.
    ///
    /// CAN'T-STAGE NOTE: the local harness cannot reproduce the blocking half
    /// deterministically. The gate's emission chain hops at the source
    /// (`receive(on: DispatchQueue.main)` in the monitor), so locally the
    /// `.off(noMicrophone)` evaluation is always queued behind
    /// `captureInterrupted`'s synchronous window and the restart proceeds on
    /// the stale `.listening` posture; on CI the evaluation landed inside it.
    /// The key-read refresh in `considerAcquisition` removes the ordering
    /// dependence in production; this test pins the observable half — that a
    /// triggerless death under the release-drops-exposure condition still
    /// reaches capture through acquisition.
    func test_triggerlessDeath_restartsWhenReleaseDropsExposureToNoMic() async throws {
        let capture = InterruptibleCapture()
        let (service, session) = makeService(capture: capture)
        session.available = []
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening, "the diagnostic acquisition admits the built-in mic")

        capture.fireEngineConfigurationChange()
        await waitUntil(timeout: 5) { capture.tapSession != 1 }
        await settle()
        XCTAssertTrue(service.isListening, "a triggerless death still restarts through acquisition")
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

    override func stop() {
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
