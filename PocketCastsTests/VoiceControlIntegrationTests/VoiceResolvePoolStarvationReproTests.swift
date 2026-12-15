import AVFoundation
import XCTest
@testable import podcasts

/// RED-FIRST suite for the voice-lookup cooperative-pool stall (BK 537/558/563/578;
/// first captured stacks in BK 578's `stall-sample-7809.log`). The mechanism: the
/// voice lookup reaches the system speech service synchronously. Placing that call
/// on the cooperative pool (`Task.detached(priority: .userInitiated)`, as main does)
/// parks one pool worker per in-flight lookup; enough lookups hold the whole pool,
/// and then NO async work that needs a worker can run. That is what hung the BK 578
/// test run: the test's own `Task.sleep`-based wait stopped resuming. It is also a
/// production hazard: the app's own `Task.sleep` timers (for example
/// `SystemSilenceScheduler.schedule` and about ten other call sites under
/// `podcasts/VoiceControl`) depend on the same pool, so blocked lookups could delay
/// them too.
///
/// The synthesizer protocol offers the lookup SYNCHRONOUSLY
/// (`lookUpVoice(language:)`); the engine owns where it runs. These tests pin that
/// placement:
///
/// 1. Sharing — two warm-ups for one language reach the lookup once.
/// 2. Queue invariant — the lookup never runs on a `com.apple.root.*.cooperative`
///    queue. Red on main (engine hops to the pool); green once the engine runs the
///    lookup on its own serial queue.
/// 3. End-to-end starvation — under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`
///    (set only in `VoiceResolveStarvationStrict.xctestplan`, which is the only
///    place this test runs), the real warmUp path holds every pool worker and the
///    start path can never finish. The deadline is an `XCTestExpectation` polled by
///    a main-queue `Timer` with `wait(for:timeout:)`: the run loop keeps serving on
///    the main thread even with the pool starved (the 578 sample shows exactly
///    that), so a regression fails by its own deadline, not by the runner's.
///
/// Every blocked lookup is gate-owned and released in teardown, so nothing parked
/// outlives the test that parked it.
@MainActor
final class VoiceResolvePoolStarvationReproTests: XCTestCase {

    /// Stands in for the system speech service's voice lookup. The lookup is
    /// synchronous and blocking, placed by the engine — on main that is the
    /// cooperative pool; after the fix, the engine's own serial queue. The test
    /// owns every gate and must release them all before returning.
    final class BlockingVoiceSynthesizer: SpeechSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        private var gates: [DispatchSemaphore] = []
        private(set) var lookupsByLanguage: [String: Int] = [:]
        private(set) var queueLabels: [String] = []
        /// Safety net; the test still releases explicitly in teardown.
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

        func lookUpVoice(language: String) -> AVSpeechSynthesisVoice? {
            let label = String(cString: __dispatch_queue_get_label(nil), encoding: .utf8) ?? "?"
            lock.lock()
            lookupsByLanguage[language, default: 0] += 1
            queueLabels.append(label)
            let gate = DispatchSemaphore(value: 0)
            gates.append(gate)
            lock.unlock()
            BlockingVoiceSynthesizer.emit("lookup enter lang=\(language) queue=\(label)")
            _ = gate.wait(timeout: .now() + blockLimit)
            return nil
        }

        /// Unbuffered stderr: survives a test-runner kill, unlike stdout.
        nonisolated(unsafe) static let err = FileHandle.standardError
        nonisolated(unsafe) static let emitLock = NSLock()
        nonisolated static func emit(_ line: String) {
            emitLock.lock(); defer { emitLock.unlock() }
            err.write(Data(("[ReproProbe] " + line + "\n").utf8))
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
        _ session: FakeAudioSessionControlling
    ) -> VoiceControlService {
        VoiceControlAssembly().buildVoiceControlService(
            audioSession: session,
            capture: SucceedingCapture(),
            inference: FakeLfmInference(),
            modelManager: offlineModelManagerForTesting(),
            audioFeedbackRenderer: AssembledServiceStubbing.stubRenderer(),
            asrBackend: { FakeAsrBackend() }
        )!
    }

    /// THE POOL-STARVATION PROBE. Runs only under
    /// `VoiceResolveStarvationStrict.xctestplan` (`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`,
    /// which holds the pool to its nominal width; without it the pool grows under
    /// blocking and the starvation never shows locally). Deliberately synchronous:
    /// its deadline must not depend on Swift concurrency, because the regression
    /// it guards against starves exactly that. The main thread's run loop keeps
    /// serving while the pool is starved — the BK 578 sample shows exactly that —
    /// so the timers below fire and `wait(for:timeout:)` returns.
    ///
    /// Mechanism we have actually seen (BK 578): blocking lookups parked every
    /// cooperative worker, and then an ordinary async job — the hung test's own
    /// `Task.sleep` wait — never ran again. This test reproduces exactly that:
    /// park the pool through the real warmUp path, then start one ordinary pool
    /// job and wait for it by expectation.
    @MainActor
    func test_poolSaturatedByBlockedVoiceLookups_ordinaryAsyncWorkStillRuns() {
        synthesizer = BlockingVoiceSynthesizer()
        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)

        // Park every cooperative worker through the real warmUp path. The
        // engine is @MainActor, so the spawns hop through main — which is free
        // here: this test method returns into `wait(for:)`, whose run loop
        // services the main queue, so the spawns proceed and their lookups park.
        // On the red placement every warm-up issues its OWN lookup, each parked
        // on a cooperative worker; on the fixed placement the warm-ups share one
        // in-flight lookup on the engine's own queue and the pool stays free.
        let warmUps = (0..<10).map { _ in
            Task.detached(priority: .userInitiated) {
                await engine.warmUp(language: "en")
            }
        }

        // Park gate: on the red placement entries reach 10 (one parked worker
        // each). On the fixed placement the warm-ups share one in-flight lookup
        // and entries plateau at 1 — that plateau also releases the gate, with
        // the verdict below still honest: the pool job must run either way, and
        // only the red placement can starve it.
        var parkedCount = 0
        var parkedAt = Date()
        let parked = expectation(description: "voice lookups parked (pool saturated, or shared on the engine's queue)")
        parked.assertForOverFulfill = false
        let parkTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            let now = self.synthesizer.totalLookups
            if now >= 10 || (now == parkedCount && now >= 1 && Date().timeIntervalSince(parkedAt) >= 1.0) {
                parked.fulfill()
            }
            if now != parkedCount {
                parkedCount = now
                parkedAt = Date()
            }
        }
        wait(for: [parked], timeout: 10)
        parkTimer.invalidate()
        BlockingVoiceSynthesizer.emit(
            "pool probe begin, parked=\(synthesizer.totalLookups), labels=\(synthesizer.queueLabels.count)"
        )

        // One ordinary pool job: on the red placement every worker is parked
        // inside a blocked lookup, so this job never runs and the wait below
        // times out — the shape BK 578 hung in.
        let ran = expectation(description: "an ordinary pool job runs despite parked lookups")
        Task(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(10))
            ran.fulfill()
        }
        wait(for: [ran], timeout: 10)

        synthesizer.releaseAll()
    }

    /// SHARING (red-first): two warm-ups for the same language reach the engine's
    /// voice lookup ONCE — the second call joins the first's in-flight lookup
    /// instead of issuing its own.
    @MainActor
    func test_concurrentWarmUps_sameLanguage_shareOneLookup() async {
        synthesizer = BlockingVoiceSynthesizer(blockLimit: 30)

        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)
        let first = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        // Let the first lookup actually start before the second joins.
        try? await Task.sleep(for: .milliseconds(200))
        let second = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        // Give the second a moment to join (or, on main, to issue its own
        // lookup), then release: no test waits out the blocking limit.
        try? await Task.sleep(for: .milliseconds(300))
        synthesizer.releaseAll()
        await first.value
        await second.value
        XCTAssertEqual(
            synthesizer.lookups(for: "en"), 1,
            "two warm-ups for the same language must share one in-flight voice lookup"
        )
    }

    /// QUEUE INVARIANT (required red-first, no environment variable): the voice
    /// lookup must never run on a global cooperative-pool queue — that is the
    /// invariant whose violation starved the route-acquisition await (BK 578:
    /// all 10 cooperative workers held by blocked lookups). Red on main, where
    /// the engine hops the lookup to the pool; green once the engine runs the
    /// lookup on its own serial queue.
    @MainActor
    func test_voiceLookup_doesNotRunOnACooperativePoolQueue() async {
        synthesizer = BlockingVoiceSynthesizer()
        let engine = AVSpeechTtsEngine(synthesizer: synthesizer)
        let task = Task.detached(priority: .userInitiated) {
            await engine.warmUp(language: "en")
        }
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThanOrEqual(
            synthesizer.totalLookups, 1,
            "the lookup must have started"
        )
        guard synthesizer.totalLookups >= 1 else {
            synthesizer.releaseAll()
            await task.value
            return
        }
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
