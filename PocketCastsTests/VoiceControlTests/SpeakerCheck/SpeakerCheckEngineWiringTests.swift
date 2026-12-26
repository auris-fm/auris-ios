import XCTest
import PocketCastsUtils
@testable import podcasts

private final class ContinuousWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .notDetected(confidence: 0.1)
    }

    func release() {}
}

private final class StubAsrBackend: AsrBackend {
    let result: AsrResult
    let canTranslate = false
    /// Runs inside `transcribe` before the result is handed back: the test's own
    /// controllable completion. A scenario that needs something to have happened
    /// before ASR completes (the same-speaker check's verdict, above all) holds
    /// ASR HERE rather than hoping the host is fast enough.
    private let beforeCompleting: (() async -> Void)?

    init(result: AsrResult, canTranslate: Bool, beforeCompleting: (() async -> Void)? = nil) {
        self.result = result
        self.beforeCompleting = beforeCompleting
    }

    private func completing() async -> AsrResult {
        if let beforeCompleting { await beforeCompleting() }
        return result
    }

    func ensureReady() async -> Result<Void, Error> { .success(()) }

    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
        await completing()
    }

    func transcribe(samples: [Float], sampleRateHz: Int,
                    modelUsed: @escaping (VoiceSharingContributionEncoder.ModelRef?, Bool) -> Void) async -> AsrResult {
        await completing()
    }

    var requiredModel: ModelSpec {
        ModelSpec(
            id: "stub",
            files: [ModelFile(url: URL(fileURLWithPath: "/dev/null"), filename: "stub", sha256: nil)],
            targetDir: "stub"
        )
    }

    var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }

    func release() {}
}

/// The engine wiring of the same-speaker check: a wake-negative grace follow-up
/// is compared with the opener BEFORE anything routes, and a different speaker
/// is dropped silently — no routing, no unroutable earcon, no grace reset.
final class SpeakerCheckEngineWiringTests: XCTestCase {
    /// Records every line FileLog emits while the test runs, through the same
    /// attach seam production's uploader reads.
    private final class LoggedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func attach() {
            FileLog.shared.attach { [weak self] _, _, message in
                guard let self else { return }
                self.lock.lock(); self.lines.append(message); self.lock.unlock()
            }
        }
        func contains(_ needle: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return lines.contains { $0.contains(needle) }
        }
    }

    /// Legal review (spec PR 414): no speaker-check decision may be logged —
    /// debug logs upload to staging. Synthetic input drives every path that
    /// used to write a "speaker check" line: a different-speaker drop, a check
    /// still running at ASR completion, and a failed model load. Nothing may
    /// reach the log (and via the analytics test, the track stream).
    func test_noSpeakerCheckPath_logsADecision() async {
        let logged = LoggedLines()
        logged.attach()

        // (a) different-speaker drop.
        let dropController = await makeController(score: { 0.05 })
        let dropBackend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                         beforeCompleting: verdictBeforeASRCompletes(dropController))
        let dropEngine = makeEngine(backend: dropBackend, controller: dropController)
        dropEngine.onRoutingInput = { [weak dropEngine] input in dropEngine?.recognitionRoutingReturned(utteranceId: input.utteranceId); return true }
        await process(dropEngine, utterance(), speechSeconds: 2.0)

        // (b) check still running at ASR completion.
        let entered = Started()
        let blocking = BlockingFollowUpPass(entered: entered)
        let slowController = SpeakerCheckController(loadEngine: { blocking })
        slowController.graceOpened()
        slowController.openerClosed(speechSeconds: 2.0,
                                    audio: [Float](repeating: 0.1, count: FixedScoreModel.referenceLength))
        let slowBackend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                         beforeCompleting: { await entered.wait(within: speakerCheckWait) })
        let slowEngine = makeEngine(backend: slowBackend, controller: slowController)
        slowEngine.onRoutingInput = { [weak slowEngine] input in slowEngine?.recognitionRoutingReturned(utteranceId: input.utteranceId); return true }
        await process(slowEngine, utterance(), speechSeconds: 2.0)
        blocking.release()

        /// Signals when the stub load has actually run, so the test can wait
        /// for the controller's queued events to be applied before asserting.
        final class LoadSignal: @unchecked Sendable {
            private let lock = NSLock()
            private var called = false
            func mark() { lock.lock(); called = true; lock.unlock() }
            func wasCalled() -> Bool { lock.lock(); defer { lock.unlock() }; return called }
        }

        // (c) failed model load — and wait for it: graceOpened/openerClosed only
        // submit to the controller's stream, so the assertion must wait until the
        // load stub has run (and an isolated follow-up call proves the queue
        // drained).
        let loadRan = LoadSignal()
        let failingController = SpeakerCheckController(loadEngine: { () -> FixedScoreModel? in
            loadRan.mark()
            return nil
        })
        failingController.graceOpened()
        failingController.openerClosed(speechSeconds: 2.0, audio: [Float](repeating: 0.1, count: FixedScoreModel.referenceLength))
        await awaitCondition("the failed load ran") { loadRan.wasCalled() }
        let drainProbe = Answer()
        failingController.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: drainProbe))
        await awaitAnswer(drainProbe)

        // Positive control: the recorder would see a line if one were written —
        // a silently-empty recorder must not pass this test.
        FileLog.shared.addMessage("[VoicePipeline] sentinel-control")
        XCTAssertTrue(logged.contains("sentinel-control"), "the recorder must see written lines")

        XCTAssertFalse(logged.contains("speaker check"),
                       "no speaker-check decision may reach the log, got one")
    }

    /// The engine's own segmenter never runs when a test calls
    /// `processUtterance` directly, so the test stands in for it end to end: it
    /// starts capture (which is what registers an utterance's session) with an
    /// audio session that touches no hardware, and it hands over the duration
    /// the segmenter would have measured when the segment closed.
    private func makeEngine(
        backend: StubAsrBackend,
        controller: SpeakerCheckController?
    ) -> VoiceAsrEngine {
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(session: SilentCaptureSession()),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: stoppedWindow(),
            translationStage: nil
        )
        engine.listeningMode = .continuous
        engine.speakerCheckController = controller
        engine.start()
        return engine
    }

    /// Drives one closed utterance the way the segmenter does: the speech
    /// duration and the audio arrive together, in the order a close produces.
    private func process(_ engine: VoiceAsrEngine, _ audio: [Float], speechSeconds: Double) async {
        await engine.processUtterance(audio, speechSeconds: speechSeconds)
    }

    /// A grace window that does not start a clock: these tests decide the
    /// window's state themselves, and a live timer would expire the window under
    /// a slow simulator, changing what is being tested.
    private func stoppedWindow() -> GracePeriodSignal {
        let grace = GracePeriodSignal(timeout: 3_600)
        grace.onCommandRecognized()
        return grace
    }

    private func makeController(score: @escaping () -> Float) async -> SpeakerCheckController {
        let controller = SpeakerCheckController(loadEngine: { FixedScoreModel(score: score) })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: [Float](repeating: 0.1, count: 16_000 * 2))
        // The reference must exist before the engine sees an utterance: a probe
        // check is queued behind the opener, and its answer is read the way
        // production reads answers (on a pending reference it appends an empty
        // chunk and zero seconds, changing nothing a later check reads).
        let probe = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: probe))
        await awaitAnswer(probe)
        return controller
    }

    /// Holds ASR's completion until the utterance's same-speaker check has its
    /// verdict. The controller answers its events in the order they were
    /// submitted, so a probe submitted from inside `transcribe` — after the check
    /// the engine started — is answered strictly AFTER that check: once the
    /// probe's answer is in, the check's is too. That is what makes "the verdict
    /// is known before ASR completes" hold on a loaded host, with no timer and no
    /// production seam.
    private func verdictBeforeASRCompletes(_ controller: SpeakerCheckController) -> () async -> Void {
        { [controller] in
            let probe = Answer()
            controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: probe))
            await awaitAnswer(probe)
        }
    }

    /// Two seconds of speech: long enough to be CHECKED (the 1.2 s minimum), and
    /// deliberately a different length from the opener's so the model stub can
    /// tell a follow-up from the reference.
    private func utterance() -> [Float] {
        [Float](repeating: 0.05, count: 16_000 * 2 - 400)
    }

    func test_aDifferentSpeaker_isDroppedBeforeRouting_silently() async {
        let controller = await makeController(score: { 0.05 })
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                     beforeCompleting: verdictBeforeASRCompletes(controller))
        let engine = makeEngine(backend: backend, controller: controller)
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, [], "a stranger's words never reach a provider")
        XCTAssertEqual(unroutable, 0, "the drop is SILENT: no earcon, no playback change")
    }

    func test_onlyCheckedUtterances_takeTheCheckPath_withoutAnalytics() async {
        let droppingController = await makeController(score: { 0.05 })
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                     beforeCompleting: verdictBeforeASRCompletes(droppingController))
        let engine = makeEngine(backend: backend, controller: droppingController)
        await process(engine, utterance(), speechSeconds: 2.0) // different speaker → checked and dropped

        let uncheckedController = await makeController(score: { 0.9 })
        let uncheckedBackend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                              beforeCompleting: verdictBeforeASRCompletes(uncheckedController))
        let unchecked = makeEngine(backend: uncheckedBackend, controller: uncheckedController)
        await process(unchecked, [Float](repeating: 0.05, count: 16_000), speechSeconds: 1.0)
        // No assertion on a count any more: the analytics hook is gone (spec
        // PR 414). The checked paths still run — proven by the drop/routing
        // asserts in the neighbouring tests and by the analytics sweep
        // upstream of the engine.
    }

    /// A check STARTED for an utterance whose turn exits before ASR (an empty
    /// utterance here) is abandoned at that exit — silently.
    func test_aCheckAbandonedByAnEarlyExit_isSilent() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        await process(engine, [], speechSeconds: 2.0) // the empty-utterance guard returns
    }

    func test_theWearer_stillRoutes() async {
        let controller = await makeController(score: { 0.9 })
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                     beforeCompleting: verdictBeforeASRCompletes(controller))
        let engine = makeEngine(backend: backend, controller: controller)
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { routed.append("<unroutable>") }
        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, ["pause"])
    }

    /// The spec's deadline, end to end: a check STILL RUNNING when ASR completes
    /// counts as an error — the wearer's command proceeds as if the check did not
    /// exist, and the check is cancelled (it answers nothing later and never
    /// counts as a drop).
    func test_aCheckStillRunningWhenASRCompletes_proceedsAndIsCancelled() async {
        let entered = Started()
        let blocking = BlockingFollowUpPass(entered: entered)
        let controller = SpeakerCheckController(loadEngine: { blocking })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0,
                                audio: [Float](repeating: 0.1, count: FixedScoreModel.referenceLength))
        // ASR completes as soon as the check has entered its follow-up pass —
        // never after it has answered (it is held there): the check is provably
        // still running at the deadline. The wait is timed: a check that never
        // enters fails the test instead of hanging the suite.
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                     beforeCompleting: { await entered.wait(within: speakerCheckWait) })
        let engine = makeEngine(backend: backend, controller: controller)
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { routed.append("<unroutable>") }

        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, ["pause"], "a slow check must not cost the wearer a command")
        blocking.release()
    }

    func test_aFailedModelLoad_proceedsAsIfTheCheckDidNotExist() async {
        // One engine per test: the routing-return fence is keyed on the capture
        // session, so a second engine in the same test would be fenced out.
        let controller = SpeakerCheckController(loadEngine: { nil })
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false,
                                     beforeCompleting: verdictBeforeASRCompletes(controller))
        let engine = makeEngine(backend: backend, controller: controller)
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { routed.append("<unroutable>") }
        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, ["pause"], "a failed check must not cost the wearer a command")
    }

    func test_aWakeNegativeUtteranceOutsideGrace_isNeverChecked() async {
        // The check exists but grace is NOT active: the wake gate drops the
        // utterance before the check could run — and the controller's reference
        // is untouched (recorded by seeding then re-checking through a fresh
        // controller the wiring never consulted).
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let grace = stoppedWindow()
        grace.deactivateForTesting(trigger: "privacy") // closed
        let controller = await makeController(score: { 0.05 })
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(session: SilentCaptureSession()),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: nil
        )
        engine.listeningMode = .wakeWord
        engine.speakerCheckController = controller
        engine.start()
        var routed = 0
        var unroutable = 0
        engine.onRoutingInput = { _ in
            routed += 1
            XCTFail("nothing routes without a wake and without grace")
            return true
        }
        engine.onUnroutable = { unroutable += 1 }
        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(unroutable, 0, "a wake-negative drop outside grace is silent: nothing was asked")
        XCTAssertEqual(routed, 0)
        // The reference is untouched, and the proof is what the next check
        // ANSWERS: an intact frozen reference scores the stranger 0.05 — a
        // different speaker — while a reference the wiring had reset or dropped
        // would accept the same utterance unchecked.
        let probe = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: probe))
        await awaitAnswer(probe)
        let check = SpeakerCheckKickoff.start(
            enabled: true, speechSeconds: 2.0, audio: utterance(), controller: controller)
        // `decisionAtDeadline()` CANCELS the check when it reads no answer, so it is
        // called exactly once — and only after a probe queued BEHIND this check has
        // answered: the controller is FIFO, so the probe's answer proves this check's
        // answer is in (a busy CI host would otherwise flake on a poll).
        let settled = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: settled))
        await awaitAnswer(settled)
        let verdict = check?.decisionAtDeadline() ?? .error
        XCTAssertEqual(verdict, .differentSpeaker, "the wiring never touched the reference")
        check?.cancel()
    }
}

/// A model whose follow-up embedding never answers until the test releases it,
/// so a check is STILL RUNNING when the turn's ASR completes. The opener's
/// embedding (the reference length) answers at once.
private final class BlockingFollowUpPass: EmbeddingPass, @unchecked Sendable {
    private let entered: Started
    private let lock = NSLock()
    private var released = false

    init(entered: Started) { self.entered = entered }

    func embedding(_ audio: [Float]) -> [Float]? {
        guard audio.count != FixedScoreModel.referenceLength else { return [1, 0] }
        entered.signal()
        // A framework pass cannot be interrupted: the test releases it, and the
        // timeout only keeps a failure from hanging the suite.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !isReleased {
            Thread.sleep(forTimeInterval: 0.01)
        }
        return [0, 1]
    }

    private var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }
}

/// A model whose embeddings score exactly the value the test chooses: the
/// cosine of two equal-length vectors that encode the score as an angle, chosen
/// so the controller's own scoring separates same from different.
private final class FixedScoreModel: EmbeddingPass, @unchecked Sendable {
    private let score: () -> Float

    init(score: @escaping () -> Float) { self.score = score }

    func embedding(_ audio: [Float]) -> [Float]? {
        // The reference is the x axis; a follow-up is placed at the angle whose
        // cosine is the chosen score. The two are told apart by the audio the
        // opener is opened with (`referenceLength`), not by call order.
        guard audio.count == Self.referenceLength else {
            let angle = Double(acos(max(-1, min(1, Double(score())))))
            return [Float(cos(angle)), Float(sin(angle))]
        }
        return [1, 0]
    }

    /// The audio the opener of these tests is opened with.
    static let referenceLength = 16_000 * 2
}

/// A capture audio session that configures nothing: an engine started in a test
/// must not reconfigure or activate the simulator's audio.
final class SilentCaptureSession: CaptureAudioSession {
    func configureForCapture() throws {}
    func restorePlaybackCategory() {}
    func setActive(_ active: Bool, notifyOthers: Bool) throws {}
    var currentSampleRate: Double { 16_000 }
}
