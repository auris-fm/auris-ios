import XCTest
import AVFoundation
@testable import podcasts

/// GATED-ROUTER control for no-queue (spec: busy lasts until ROUTING returns).
/// `processUtterance` only enqueues into the service's routing chain; the busy
/// window therefore must NOT end at the engine's exit but at the router's
/// terminal result. A build that frees the slot at enqueue fails here: the
/// second utterance would run ASR while the first is still being routed.
///
/// The production emission path (segmenter closure + Task spawn) is pinned by
/// `NoQueueAsrTests`; this control is about CHAIN timing, which
/// `processUtterance` exercises in full — the busy drop and the routing return
/// both live below the emission seam.
final class NoQueueRoutingChainTests: XCTestCase {

    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "no_queue_routing_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("https://cloud.test", forKey: CloudConfig.baseURLKey)
    }

    override func tearDown() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// Blocks tokenize on a gate the test controls — the router is genuinely
    /// mid-flight while the second utterance arrives. Own LfmInference
    /// implementation (FakeLfmInference is final): tokenize parks on a
    /// semaphore until the test opens the gate.
    private final class GatedInference: LfmInference, @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0)
        private let stateLock = NSLock()
        private var entered = false
        var tokenizeEntered: Bool {
            stateLock.lock(); defer { stateLock.unlock() }; return entered
        }
        func openGate() { gate.signal() }
        func load(modelPath: String, classifierPath: String, labelMapPath: String, nCtx: Int) -> Bool { true }
        func tokenize(_ text: String, addBos: Bool) throws -> [Int] {
            stateLock.lock(); entered = true; stateLock.unlock()
            _ = gate.wait(timeout: .now() + 10)
            return text == "pause" ? [10] : [1, 10, 2]
        }
        func classify(promptTokenIds: [Int], poolStart: Int, poolEnd: Int) throws -> String { "no_match:" }
        func generate(prefill: String, nPredict: Int) throws -> String {
            "<|tool_call_start|>[cloud_route(request='what did the host mean by that remark')]<|tool_call_end|>"
        }
        func reset() {}
        func release() {}
        var lastError: String { "" }
    }

    /// Transcribes immediately; counts are read across concurrency domains.
    private final class SimpleBackend: AsrBackend, @unchecked Sendable {
        let result: AsrResult
        private let lock = NSLock()
        private var calls = 0
        var transcribeCalls: Int {
            get { lock.lock(); defer { lock.unlock() }; return calls }
        }
        init(text: String) { self.result = AsrResult(text: text, detectedLanguage: "en") }
        var requiredModel: ModelSpec { ModelSpec(id: "simple", files: [], targetDir: "simple") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            lock.lock(); calls += 1; lock.unlock()
            return result
        }
        func release() {}
    }

    private func waitOnMain(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @MainActor
    func test_utteranceWhileRoutingInFlight_dropped_afterRoutingReturns_processedNormally() async throws {
        let inference = GatedInference()
        let backend = SimpleBackend(text: "pause")
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory.appendingPathComponent("no_queue_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)

        let terminalOutcomes = LockedBox<[String]>([])
        terminalOutcomes.withLock { $0 = [] }
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: AVAudioSession.Port.bluetoothA2DP, uid: "bt-out")]
        session.availableAfterConfigure = [AudioPort(portType: AVAudioSession.Port.bluetoothHFP, uid: "bt-mic")]
        let conditionMonitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        conditionMonitor.conflicts = GateConflicts(
            notOnCall: .allowed,
            notCasting: .allowed,
            batteryOk: .allowed,
            otherAppPlaying: .allowed
        )
        guard let service = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: session,
            conditionMonitor: conditionMonitor,
            capture: SucceedingCapture(),
            inference: inference,
            modelManager: modelManager,
            clientFactory: { CloudRouteClient(baseURL: "127.0.0.1:1") },
            asrBackend: { backend },
            onInputTerminal: { _, outcome in terminalOutcomes.withLock { $0.append(String(describing: outcome)) } }
        ) else {
            XCTFail("the assembly built no service, so this control proves nothing")
            return
        }
        service.startIfAllowed()
        try await waitForListening(service: service)
        try await waitForRouter(service: service)

        // The SERVICE's engine, the same seam production ASR uses.
        let engine = service.asrEngineForTesting
        let installedWake = engine.onWakeWordDetected
        XCTAssertNotNil(installedWake, "the service must install onWakeWordDetected")
        // Open the window the way a wake does, so the (wake-negative) emissions
        // forward as follow-ups — the same path a barge-in during an answer takes.
        installedWake?()

        let lock = NSLock()
        var unroutable = 0
        engine.onUnroutable = { lock.lock(); unroutable += 1; lock.unlock() }

        // U1: recognition completes and routing STARTS, then holds in tokenize.
        let first = Task { await engine.processUtterance([Float](repeating: 0.01, count: 1600)) }
        let entered = await waitOnMain(5) { inference.tokenizeEntered }
        XCTAssertTrue(entered, "routing never reached tokenize, so the gate holds nothing")
        XCTAssertEqual(backend.transcribeCalls, 1, "the first utterance must be transcribed")

        // U2: ends while ROUTING (not recognition) is still in flight. The busy
        // window must still be held — processUtterance's exit only enqueued.
        let second = Task { await engine.processUtterance([Float](repeating: 0.02, count: 1600)) }
        let leaked = await waitOnMain(1) { backend.transcribeCalls == 2 }
        XCTAssertFalse(leaked, "the second utterance ran ASR while routing was still in flight")
        lock.lock()
        XCTAssertEqual(unroutable, 0, "the wake-negative drop is silent")
        lock.unlock()

        // The router's result arrives; the busy window ends with it.
        inference.openGate()
        await first
        // The escalation traverses the test proxy; give it real time.
        let settled = await waitOnMain(30) { !terminalOutcomes.value.isEmpty }
        XCTAssertTrue(settled, "the first utterance's routing never reached a terminal outcome")

        // U3: ends just after routing returned — the boundary case, processed
        // normally.
        let third = Task { await engine.processUtterance([Float](repeating: 0.03, count: 1600)) }
        let routedAgain = await waitOnMain(10) { backend.transcribeCalls >= 2 }
        XCTAssertTrue(routedAgain, "the boundary utterance must reach ASR after routing returned")
        await second
        await third
    }

    @MainActor
    private func waitForListening(service: VoiceControlService) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !service.isListening, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(service.isListening, "the service never started listening")
    }

    @MainActor
    private func waitForRouter(service: VoiceControlService) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !service.intentRouterIsReadyForTesting, Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(service.intentRouterIsReadyForTesting, "the intent router never became ready")
    }
}
