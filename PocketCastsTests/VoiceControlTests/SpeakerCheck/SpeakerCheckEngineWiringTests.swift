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
    /// `processUtterance` directly, so the test drives the close itself: the
    /// speech duration and the utterance arrive together.
    private func makeEngine(
        backend: StubAsrBackend,
        controller: SpeakerCheckController?,
        speechSeconds: Double = 2.0
    ) -> (VoiceAsrEngine, () async -> Void) {
        let grace = stoppedWindow()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: nil
        )
        engine.listeningMode = .continuous
        engine.speakerCheckController = controller
        return (engine, {
            await engine.installSpeechSecondsForTesting(speechSeconds)
        })
    }

    /// Drives one closed utterance the way the segmenter does: the speech
    /// duration and the audio arrive together, on one main-actor hop.
    private func process(_ engine: VoiceAsrEngine, _ audio: [Float], speechSeconds: Double) async {
        // The engine fences a turn on the CAPTURE session, which only a running
        // capture sets; these tests inject no microphone, so they state the one
        // session the utterances belong to.
        engine.adoptTestCaptureSession()
        await engine.installSpeechSecondsForTesting(speechSeconds)
        await engine.processUtterance(audio)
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
        let model = FakePass()
        let controller = SpeakerCheckController(
            loadEngine: { model },
            embed: { _ in [0.1, 0.1] },
            score: { _, _ in score() })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: [Float](repeating: 0.1, count: 16_000 * 2))
        return controller
    }

    /// Two seconds of speech: long enough to be CHECKED (the 1.2 s minimum).
    private func utterance() -> [Float] {
        [Float](repeating: 0.05, count: 16_000 * 2)
    }

    func test_aDifferentSpeaker_isDroppedBeforeRouting_silently() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let (engine, _) = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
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
        let (engine, _) = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
        var checks: [Bool] = []
        engine.onSpeakerCheck = { checks.append($0) }
        await process(engine, utterance(), speechSeconds: 2.0) // different speaker → checked and dropped
        XCTAssertEqual(checks, [true])

        let (unchecked, _) = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        var checks2: [Bool] = []
        unchecked.onSpeakerCheck = { checks2.append($0) }
        await process(unchecked, [Float](repeating: 0.05, count: 16_000), speechSeconds: 1.0)
        XCTAssertEqual(checks2, [], "a too-short utterance is not checked and counts nothing")
    }

    func test_theWearer_stillRoutes() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let (engine, _) = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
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
        let (engine, _) = makeEngine(backend: backend, controller: SpeakerCheckController(loadEngine: { nil }))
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
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: nil
        )
        engine.listeningMode = .wakeWord
        engine.speakerCheckController = controller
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
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen, "the wiring never touched the reference")
    }
}

private final class FakePass: EmbeddingPass {
    func embedding(_ audio: [Float]) -> [Float]? { [0.1, 0.1] }
}
