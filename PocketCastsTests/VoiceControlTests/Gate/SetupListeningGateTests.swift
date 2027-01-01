import AVFoundation
import Combine
import XCTest
@testable import podcasts

/// The gate's `SetupAllowsListening` condition and the step-3 `ModelsReady` exception, through
/// the service: the microphone listens only on steps 3 and 4 (voice-control-core.md), and step 3
/// hears the bundled wake-word stage before the download finishes and runs nothing past it
/// (onboarding.md "Listening during setup").
final class SetupListeningGateTests: XCTestCase {

    private func describe(_ state: GateState) -> String {
        switch state {
        case .off(let reason): return "off(\(reason))"
        case .listening(let mode): return "listening(\(mode))"
        }
    }

    private func waitUntilOrFalse(timeout: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// Waits for the service's own readiness report instead of polling.
    ///
    /// `reportModelsReady` is the only writer of `modelsCondition`, and it publishes the settled
    /// condition once on `setup` when the async router check (a disk read) has finished — the
    /// load-sensitive step that a Date() poll turns into a flake. This subscribes to that
    /// publication and waits for the matching condition, so host load cannot outrun the wait.
    /// `timeout` bounds the wait only for the test's own hygiene (a reported condition is
    /// terminal; the timeout never decides the outcome on a slow host). Kept under the 60 s
    /// per-test allowance our test runs set (`-default-test-execution-time-allowance`) so the
    /// caller's premise message prints before the test is killed.
    @MainActor
    private func waitForModelsReady(
        _ monitor: LiveConditionMonitor,
        matching isMatch: @escaping (GateCondition) -> Bool,
        timeout: TimeInterval
    ) async -> GateCondition? {
        await withTaskGroup(of: GateCondition?.self) { group in
            group.addTask { @MainActor in
                for await setup in monitor.$setup.values {
                    if isMatch(setup.modelsReady) { return setup.modelsReady }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private final class RecordingCapture: NativeAudioCapture {
        private(set) var startCount = 0
        init() { super.init(session: FakeCaptureAudioSession()) }
        override func start() throws { startCount += 1 }
    }

    /// Counts the recogniser's turns: on step 3 the backend must never be asked to transcribe.
    private final class CountingAsrBackend: AsrBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var transcribeCalls: Int {
            lock.lock(); defer { lock.unlock() }
            return calls
        }
        var requiredModel: ModelSpec { ModelSpec(id: "counting", files: [], targetDir: "counting") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            lock.lock(); calls += 1; lock.unlock()
            return AsrResult(text: "pause", detectedLanguage: "en")
        }
        func release() {}
    }

    private final class DetectingWakeStub: WakeWordDetectorProtocol {
        func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
            .detected(confidence: 0.9, completionSample: 100)
        }
        func release() {}
    }

    private final class Counter {
        var value = 0
    }

    private func headsetSession() -> FakeAudioSessionControlling {
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: .bluetoothA2DP, uid: "bt-out")]
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.selectionTakesEffect = true
        return session
    }

    /// Step 3 before the download: the gate listens (the bundled wake-word stage needs no
    /// models), a detected wake reaches the screen, and nothing past the wake word runs — no
    /// recognition, no routing.
    @MainActor
    func test_stepThreeBeforeTheDownload_hearsTheWakeWordAndRunsNoRecognition() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-listening-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // No model files on disk: the download has not finished.
        let manager = ModelManager(storageDir: root)
        let backend = CountingAsrBackend()
        let capture = RecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), setupListening: .wakeWord)
        let routed = Counter()
        guard let service = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: headsetSession(),
            conditionMonitor: monitor,
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: manager,
            asrBackend: { backend },
            onInputRoutingFinished: { _ in routed.value += 1 },
            injectedWakeWordDetector: DetectingWakeStub()
        ) else {
            XCTFail("the assembly built no service")
            return
        }

        var gateStates: [String] = []
        let gateObserver = service.$gateState.sink { gateStates.append(self.describe($0)) }
        defer { gateObserver.cancel() }

        let heard = Counter()
        let heardObserver = NotificationCenter.default.publisher(for: .onboardingWakeWordHeard)
            .sink { _ in heard.value += 1 }
        defer { heardObserver.cancel() }

        service.startIfAllowed()

        let listening = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening(wakeWord)") }
        }
        XCTAssertTrue(listening, "step 3 must listen before the models are downloaded; saw \(gateStates)")
        XCTAssertGreaterThan(capture.startCount, 0, "listening means capture actually started")
        XCTAssertTrue(service.asrEngineForTesting.wakeWordStageOnly,
                      "step 3 runs only the bundled wake-word stage")
        XCTAssertTrue(monitor.setup.modelsReady.isAllowed,
                      "the step-3 exception makes the gate's models condition allowed")

        await service.asrEngineForTesting.processUtterance(Array(repeating: Float(0.01), count: 1600))

        let wakeHeard = await waitUntilOrFalse(timeout: 5) { heard.value > 0 }
        XCTAssertTrue(wakeHeard, "a detection on step 3 must reach the screen")
        XCTAssertEqual(backend.transcribeCalls, 0, "step 3 runs no recognition")
        XCTAssertEqual(routed.value, 0, "nothing is routed on step 3")
    }

    /// Steps 1, 2 and 5 never listen, even when the models are ready and the route is a headset.
    /// When the flow reaches step 3 the same armed service starts listening.
    @MainActor
    func test_stepsOneTwoAndFive_doNotListen_untilTheFlowReachesStepThree() async throws {
        let capture = RecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), setupListening: .notAllowed)
        guard let service = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: headsetSession(),
            conditionMonitor: monitor,
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: offlineModelManagerForTesting(),
            asrBackend: { FakeAsrBackend() }
        ) else {
            XCTFail("the assembly built no service")
            return
        }

        var gateStates: [String] = []
        let gateObserver = service.$gateState.sink { gateStates.append(self.describe($0)) }
        defer { gateObserver.cancel() }

        service.startIfAllowed()

        // Wait for the service's own readiness report, so the only remaining blocker is setup.
        let modelsAllowed = await waitForModelsReady(
            monitor,
            matching: { condition in
                if case .allowed = condition { return true }
                return false
            },
            timeout: 30
        ) != nil
        XCTAssertTrue(modelsAllowed, "premise: the seeded models are reported ready")
        XCTAssertEqual(gateStates.last, "off(setupNotReady)",
                       "with models ready, a step that does not allow listening stays off")
        XCTAssertEqual(capture.startCount, 0, "no capture starts on a step that does not listen")

        monitor.updateSetupListening(.wakeWord)
        let listening = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening") }
        }
        XCTAssertTrue(listening, "reaching step 3 opens the gate; saw \(gateStates)")
        XCTAssertGreaterThan(capture.startCount, 0)
    }

    /// Step 4 (account) never listens, whatever the models: step 3 is the only step that does.
    @MainActor
    func test_stepFour_neverListens() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("setup-listening-account-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = ModelManager(storageDir: root)
        let capture = RecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), setupListening: .notAllowed)
        guard let service = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: headsetSession(),
            conditionMonitor: monitor,
            capture: capture,
            inference: FakeLfmInference(),
            modelManager: manager,
            asrBackend: { FakeAsrBackend() }
        ) else {
            XCTFail("the assembly built no service")
            return
        }

        var gateStates: [String] = []
        let gateObserver = service.$gateState.sink { gateStates.append(self.describe($0)) }
        defer { gateObserver.cancel() }

        service.startIfAllowed()
        let modelsReady = await waitForModelsReady(monitor, matching: { condition in
            if case .blocked(let reason) = condition { return reason == "router_not_ready" }
            return false
        }, timeout: 30)
        guard let modelsReady else {
            XCTFail("premise: nothing is on disk, so the models are not ready")
            return
        }
        XCTAssertEqual(modelsReady, .blocked(reason: "router_not_ready"),
                       "premise: nothing is on disk, so the models are not ready")
        XCTAssertFalse(monitor.setup.setupAllowsListening.isAllowed, "step 4 never allows listening")
        XCTAssertFalse(gateStates.contains { $0.contains("listening") },
                       "step 4 waits for the download; saw \(gateStates)")
        XCTAssertEqual(capture.startCount, 0)
    }
}
