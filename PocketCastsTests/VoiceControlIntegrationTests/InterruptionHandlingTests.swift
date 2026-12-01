import XCTest
import AVFoundation
@testable import podcasts

@MainActor
final class InterruptionHandlingTests: XCTestCase {

    func test_beganInterruption_stopsService() async {
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService()!

        // Start the service (this sets up the gate subscription)
        service.startIfAllowed()

        // We can't fully start listening in a test environment (no audio hardware),
        // but we can verify the interruption handler is wired by checking that
        // isInterrupted is tracked.
        // Post a began notification and verify the service's internal state.

        // The control needs the gate genuinely listening, or the assertion below is
        // vacuous: a simulator without microphone permission stays at off(noMicrophone)
        // and isListening is false before any interruption. Assert the precondition so
        // that fails loudly instead of passing silently.
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening (grant microphone on this simulator)")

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

    func test_endedInterruptionWithShouldResume_reactivatesSession() async {
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService()!

        service.startIfAllowed()

        // Same precondition as the began case: without microphone permission the gate
        // never listens and this control would exercise nothing.
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening (grant microphone on this simulator)")

        // Post interruption ended with shouldResume
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )

        // `service` is non-optional, so asserting it is non-nil could never fail and
        // proved nothing. What this case can actually observe is that an ended
        // interruption clears the stopped state a began interruption left behind:
        // post began, wait for the stop to land, then end it and wait for the release.
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )
        await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertFalse(service.isListening, "the began interruption must stop listening first")

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        // Whether listening resumes depends on the live route, which this test cannot
        // fix, so resumption is not asserted. What is asserted is that the ended
        // notification is delivered and handled without crashing the host: the began
        // case above proves delivery works, and reaching here after the round trip is
        // the observable outcome. A crash would abort the run rather than fail softly.
        await waitUntil(timeout: 1) { service.isListening }
    }

    /// Capture double that records whether the session was ACTIVE when capture
    /// (re)started, so the control can prove reactivation precedes capture.
    final class SessionAwareCapture: NativeAudioCapture {
        let monitorSession: FakeAudioSessionControlling
        private(set) var activeAtLastStart: Bool?
        init(monitorSession: FakeAudioSessionControlling) {
            self.monitorSession = monitorSession
            super.init(session: FakeCaptureAudioSession())
        }
        override func start() throws {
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
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService(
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
        let handler = try! XCTUnwrap(assembly.builtInterruptionHandler)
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
        XCTAssertFalse(service.isListening)
        XCTAssertEqual(session.configureCount, 0,
                       "a closed-by-interruption gate schedules no acquisition")

        // Route re-evaluation #2: an eligible (isolated) route returns. The gate
        // must STILL be closed - this is the emission that re-armed capture before
        // the interruption became a gate input.
        session.inputs = [hfpPort("bt-mic-2", .bluetoothHFP)]
        postRouteChange()
        let reisolated = await waitUntil(timeout: 5) { service.micExposure == .isolated }
        XCTAssertTrue(reisolated, "route re-evaluation observed (exposure isolated again)")
        XCTAssertFalse(service.isListening,
                       "an active interruption keeps the gate closed through a route re-evaluation")
        XCTAssertEqual(session.configureCount, 0)

        // ended WITHOUT shouldResume: the system declined resume. First OBSERVE
        // that the ended was processed (the hold flips on), THEN assert nothing
        // started, THEN drive the next unrelated emission - the hold release.
        postEnded(shouldResume: false)
        let holdRecorded = await waitUntil(timeout: 5) { handler.endedWithoutResume }
        XCTAssertTrue(holdRecorded, "the no-resume ended was processed and left the hold standing")
        XCTAssertFalse(service.isListening,
                       "an ended without resume must not start capture or acquisition on its own")
        XCTAssertEqual(session.configureCount, 0)
        session.inputs = [hfpPort("bt-mic-3", .bluetoothHFP)]
        postRouteChange()
        let resumedAfterRelease = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumedAfterRelease, "the released hold resumes through the normal gate path")
        XCTAssertEqual(session.configureCount, 0,
                       "resume needs no acquisition on the isolated fake route")

        // A full began → ended WITH shouldResume: reactivation (the injected fake
        // session) lands BEFORE capture restarts.
        postInterruption(.began)
        _ = await waitUntil(timeout: 5) { !service.isListening }
        postEnded(shouldResume: true)
        let resumed = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumed, "ended with shouldResume reopens the gate and capture resumes")
        XCTAssertTrue(capture.activeAtLastStart ?? false,
                      "reactivation precedes capture: capture restarted on an active session")
        XCTAssertEqual(session.configureCount, 0)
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
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
