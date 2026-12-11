import AVFoundation
import XCTest
@testable import podcasts

/// RED REPRO for the CI stall family (BK 537/558/563/578, first captured stacks in
/// BK 578's `stall-sample-7809.log`): voice resolution reaches the system speech
/// service synchronously (`AVSpeechSynthesisVoice(language:)` from
/// `AVSpeechTtsEngine.swift:46`). The real engine hops off the main actor with
/// `Task.detached(priority: .userInitiated)`, so every in-flight lookup parks one
/// cooperative-pool thread. Enough concurrent lookups fill the whole pool, and an
/// unrelated await on the service — here the bounded-capture-restart start path —
/// then never resumes.
///
/// The double below reproduces the real call's exact shape: a synchronous,
/// potentially-unbounded block inside a user-initiated detached task. It blocks on
/// gates the test owns and every test releases all of them in teardown, so no
/// parked thread outlives the test that parked it.
///
/// Red on current main by design: with voice resolution on the cooperative pool,
/// the start path cannot finish within the deadline. The fix (voice resolution on
/// its own serial queue, results returned through a continuation, same-language
/// lookups shared) makes both tests green without changing either.
@MainActor
final class VoiceResolvePoolStarvationReproTests: XCTestCase {

    /// Stands in for the system speech service's voice lookup. Each `resolveVoice`
    /// parks a user-initiated detached task on the next gate, exactly where
    /// `AVSpeechSynthesisVoice(language:)` blocks against the service. The test
    /// owns every gate and must release them all before returning.
    final class BlockingVoiceSynthesizer: SpeechSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [DispatchSemaphore] = []
        private(set) var lookupsByLanguage: [String: Int] = [:]
        private(set) var queueLabels: [String] = []
        /// How long a lookup waits on its gate before giving up on its own (a
        /// safety net; the test still releases explicitly in teardown).
        private let blockLimit: TimeInterval

        init(blockLimit: TimeInterval = 120) {
            self.blockLimit = blockLimit
        }

        var totalLookups: Int {
            lock.lock(); defer { lock.unlock() }
            return lookupsByLanguage.values.reduce(0, +)
        }

        func lookups(for language: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return lookupsByLanguage[language, default: 0]
        }

        /// Release every parked lookup. Teardown calls this unconditionally.
        func releaseAll() {
            lock.lock()
            let pending = gates
            gates = []
            lock.unlock()
            pending.forEach { $0.signal() }
        }

        private func nextGate() -> DispatchSemaphore {
            lock.lock(); defer { lock.unlock() }
            let gate = DispatchSemaphore(value: 0)
            gates.append(gate)
            return gate
        }

        private func record(_ language: String) {
            lock.lock(); defer { lock.unlock() }
            lookupsByLanguage[language, default: 0] += 1
        }

        private func recordQueueLabel(_ label: String) {
            lock.lock(); defer { lock.unlock() }
            queueLabels.append(label)
        }

        /// Unbuffered stderr: survives a test-runner kill, unlike stdout.
        nonisolated(unsafe) static let err = FileHandle.standardError
        nonisolated(unsafe) static let emitLock = NSLock()
        nonisolated static func emit(_ line: String) {
            emitLock.lock(); defer { emitLock.unlock() }
            err.write(Data(("[ReproProbe] " + line + "\n").utf8))
        }

        func resolveVoice(for language: String) async -> AVSpeechSynthesisVoice? {
            // Mirror of SystemSpeechSynthesizer.resolveVoice: a synchronous,
            // blocking service call inside a user-initiated detached task.
            await Task.detached(priority: .userInitiated) { [self] in
                dispatchPrecondition(condition: .notOnQueue(.main))
                let label = String(cString: __dispatch_queue_get_label(nil), encoding: .utf8) ?? "?"
                Self.emit("lookup enter lang=\(language) queue=\(label)")
                recordQueueLabel(label)
                record(language)
                let gate = nextGate()
                _ = gate.wait(timeout: .now() + blockLimit)
                return AVSpeechSynthesisVoice(language: language)
                    ?? AVSpeechSynthesisVoice(language: "en-US")
            }.value
        }

        var delegate: AVSpeechSynthesizerDelegate?
        func speak(_ utterance: AVSpeechUtterance) {}
        @discardableResult
        func stopSpeaking(at boundary: SpeechBoundary) -> Bool { true }
    }

    private var synthesizer: BlockingVoiceSynthesizer!

    override func tearDown() {
        synthesizer?.releaseAll()
        synthesizer = nil
        super.tearDown()
    }

    private func port(_ type: AVAudioSession.Port, uid: String) -> AudioPort {
        AudioPort(portType: type, uid: uid)
    }

    @MainActor
    private func makeService(
        _ session: FakeAudioSessionControlling,
        engine: AVSpeechTtsEngine
    ) -> VoiceControlService {
        VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: engine,
            audioSession: session,
            capture: SucceedingCapture(),
            inference: FakeLfmInference(),
            modelManager: offlineModelManagerForTesting(),
            asrBackend: { FakeAsrBackend() }
        )!
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// THE REPRO: saturate the cooperative pool with blocked voice lookups, then
    /// require the service's unrelated start path (the bounded-capture-restart
    /// path) to finish anyway. Red on main — every pool worker is parked inside
    /// the blocking lookup — green once resolution leaves the pool.
    @MainActor
    func test_poolSaturatedByBlockedVoiceLookups_startPathStillFinishes() async {
        let session = FakeAudioSessionControlling()
        session.outputs = [port(.bluetoothA2DP, uid: "bt-out")]
        session.inputs = [port(.bluetoothHFP, uid: "bt-mic")]
        session.available = [port(.bluetoothHFP, uid: "bt-mic")]

        synthesizer = BlockingVoiceSynthesizer()
        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)
        let service = makeService(session, engine: engine)

        // Enough in-flight warm-ups to park the whole pool (assembly fires one
        // itself on the launch path; these are the concurrent pile-up).
        let saturation = 10
        let warmUps = (0..<saturation).map { _ in
            Task.detached(priority: .userInitiated) {
                await engine.warmUp(language: "en")
            }
        }

        // Give the detached lookups a moment to park every worker.
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertGreaterThanOrEqual(
            synthesizer.totalLookups, saturation,
            "precondition: every saturation warm-up is parked inside its lookup"
        )

        // THE UNRELATED AWAIT: the start path must not depend on pool
        // availability that voice resolution has consumed.
        BlockingVoiceSynthesizer.emit("startIfAllowed begin, parked=\(synthesizer.totalLookups), labels=\(synthesizer.queueLabels)")
        service.startIfAllowed()
        await waitUntil(timeout: 5) { service.isListening }
        BlockingVoiceSynthesizer.emit("start path done, isListening=\(service.isListening)")
        XCTAssertTrue(
            service.isListening,
            "a pool full of blocked voice lookups must not stall the capture start path"
        )

        synthesizer.releaseAll()
        for task in warmUps { await task.value }
    }

    /// Sharing pin (red-first): two warm-ups for the same language reach the
    /// engine's voice lookup ONCE — the second call joins the first's in-flight
    /// lookup instead of issuing its own.
    @MainActor
    func test_concurrentWarmUps_sameLanguage_shareOneLookup() async {
        synthesizer = BlockingVoiceSynthesizer(blockLimit: 5)

        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)
        let first = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        // Let the first lookup actually start before the second joins.
        try? await Task.sleep(for: .milliseconds(200))
        let second = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await first.value }
            group.addTask { await second.value }
            await group.waitForAll()
        }
        XCTAssertEqual(
            synthesizer.lookups(for: "en"), 1,
            "two warm-ups for the same language must share one in-flight voice lookup"
        )
        synthesizer.releaseAll()
    }

    /// QUEUE INVARIANT (required red-first, no environment variable): the voice
    /// lookup must never run on a global cooperative-pool queue — that is the
    /// invariant the fix exists for (BK 578: all 10 cooperative workers held by
    /// blocked lookups starved the route-acquisition await). On main the lookup
    /// runs on `com.apple.root.user-initiated-qos.cooperative` and fails here;
    /// once resolution runs on its own serial queue it passes.
    @MainActor
    func test_voiceLookup_doesNotRunOnACooperativePoolQueue() async {
        synthesizer = BlockingVoiceSynthesizer()
        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)
        let task = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        try? await Task.sleep(for: .milliseconds(300))
        precondition(synthesizer.totalLookups >= 1, "the lookup must have started")
        for label in synthesizer.queueLabels {
            XCTAssertFalse(
                label.contains(".cooperative"),
                "voice lookup ran on cooperative pool queue \(label) — it must run on the engine's own serial queue"
            )
        }
        synthesizer.releaseAll()
        await task.value
    }
}
