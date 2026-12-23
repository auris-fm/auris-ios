import XCTest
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

    init(result: AsrResult, canTranslate: Bool) {
        self.result = result
    }

    func ensureReady() async -> Result<Void, Error> { .success(()) }

    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult { result }

    func transcribe(samples: [Float], sampleRateHz: Int,
                    modelUsed: @escaping (VoiceSharingContributionEncoder.ModelRef?, Bool) -> Void) async -> AsrResult {
        result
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
        for _ in 0..<4_000 {
            await Task.yield()
            if probe.read() != nil { break }
        }
        return controller
    }

    /// Two seconds of speech: long enough to be CHECKED (the 1.2 s minimum), and
    /// deliberately a different length from the opener's so the model stub can
    /// tell a follow-up from the reference.
    private func utterance() -> [Float] {
        [Float](repeating: 0.05, count: 16_000 * 2 - 400)
    }

    func test_aDifferentSpeaker_isDroppedBeforeRouting_silently() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, [], "a stranger's words never reach a provider")
        XCTAssertEqual(unroutable, 0, "the drop is SILENT: no earcon, no playback change")
    }

    func test_onlyCheckedUtterances_emitAnalytics_aDropCountsBoth() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
        var checks: [Bool] = []
        engine.onSpeakerCheck = { checks.append($0) }
        await process(engine, utterance(), speechSeconds: 2.0) // different speaker → checked and dropped
        XCTAssertEqual(checks, [true])

        let unchecked = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        var checks2: [Bool] = []
        unchecked.onSpeakerCheck = { checks2.append($0) }
        await process(unchecked, [Float](repeating: 0.05, count: 16_000), speechSeconds: 1.0)
        XCTAssertEqual(checks2, [false],
                       "a too-short utterance still counts its check — once, without a drop")
    }

    /// A check STARTED for an utterance whose turn exits before ASR (an empty
    /// utterance here) is counted at that exit, not lost: every started check
    /// counts exactly once.
    func test_aCheckAbandonedByAnEarlyExit_stillCountsOnce() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        var checks: [Bool] = []
        engine.onSpeakerCheck = { checks.append($0) }
        await process(engine, [], speechSeconds: 2.0) // the empty-utterance guard returns
        XCTAssertEqual(checks, [false], "the check was started, so the early exit counts it once")
    }

    func test_theWearer_stillRoutes() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { routed.append("<unroutable>") }
        await process(engine, utterance(), speechSeconds: 2.0)
        XCTAssertEqual(routed, ["pause"])
    }

    func test_aFailedModelLoad_proceedsAsIfTheCheckDidNotExist() async {
        // One engine per test: the routing-return fence is keyed on the capture
        // session, so a second engine in the same test would be fenced out.
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: SpeakerCheckController(loadEngine: { nil }))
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
        for _ in 0..<4_000 {
            await Task.yield()
            if probe.read() != nil { break }
        }
        let check = SpeakerCheckKickoff.start(
            enabled: true, speechSeconds: 2.0, audio: utterance(), controller: controller)
        // `decisionAtDeadline()` CANCELS the check when it reads no answer, so it is
        // called exactly once — and only after a probe queued BEHIND this check has
        // answered: the controller is FIFO, so the probe's answer proves this check's
        // answer is in (a busy CI host would otherwise flake on a poll).
        let settled = Answer()
        controller.submit(.check(speechSeconds: 0, audio: [], threshold: 0, answer: settled))
        for _ in 0..<4_000 {
            await Task.yield()
            if settled.read() != nil { break }
        }
        let verdict = check?.decisionAtDeadline() ?? .error
        XCTAssertEqual(verdict, .differentSpeaker, "the wiring never touched the reference")
        check?.cancel()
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
