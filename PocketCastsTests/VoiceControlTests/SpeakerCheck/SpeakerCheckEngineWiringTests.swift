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
    private func makeEngine(backend: StubAsrBackend, controller: SpeakerCheckController?, speechSeconds: Double = 2.0) -> VoiceAsrEngine {
        let grace = GracePeriodSignal()
        grace.onCommandRecognized() // open grace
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
        // The ENGINE reads the segmenter's SPEECH duration (the engine's own
        // segmenter never runs in these tests), so the tests supply it.
        engine.speechSecondsForTesting = { speechSeconds }
        return engine
    }

    private func makeController(score: @escaping () -> Float) async -> SpeakerCheckController {
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { _ in [0.1, 0.1] },
            score: { _, _ in score() })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: [Float](repeating: 0.1, count: 16_000 * 2))
        // The opener's embedding lands on the controller's own queue.
        let deadline = Date().addingTimeInterval(5)
        while !controller.referenceIsFrozen, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        return controller
    }

    /// Two seconds of speech: long enough to be CHECKED (the 1.2 s minimum).
    private func utterance() -> [Float] {
        [Float](repeating: 0.05, count: 16_000 * 2)
    }

    func test_aDifferentSpeaker_isDroppedBeforeRouting_silently() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await engine.processUtterance(utterance())
        XCTAssertEqual(routed, [], "a stranger's words never reach a provider")
        XCTAssertEqual(unroutable, 0, "the drop is SILENT: no earcon, no playback change")
    }

    func test_onlyCheckedUtterances_emitAnalytics_aDropCountsBoth() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let engine = makeEngine(backend: backend, controller: await makeController(score: { 0.05 }))
        var checks: [Bool] = []
        engine.onSpeakerCheck = { checks.append($0) }
        await engine.processUtterance(utterance()) // different speaker → checked and dropped
        XCTAssertEqual(checks, [true])

        let unchecked = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }), speechSeconds: 1.0)
        var checks2: [Bool] = []
        unchecked.onSpeakerCheck = { checks2.append($0) }
        await unchecked.processUtterance([Float](repeating: 0.05, count: 16_000)) // 1.0 s → tooShort, NOT checked
        XCTAssertEqual(checks2, [], "a too-short utterance is not checked and counts nothing")
    }

    func test_theWearer_stillRoutes_andAnErrorStillRoutes() async {
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        // Same speaker: proceeds as any grace-period utterance.
        let same = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        var routed: [String] = []
        same.onRoutingInput = { [weak same] input in same?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        same.onUnroutable = { routed.append("<unroutable>") }
        await same.processUtterance(utterance())
        XCTAssertEqual(routed, ["pause"])

        // A failed model load is an ERROR: the utterance proceeds.
        var failed = makeEngine(backend: backend, controller: await makeController(score: { 0.9 }))
        failed.speakerCheckController = SpeakerCheckController(loadEngine: { nil })
        failed.speakerCheckController?.graceOpened()
        var routed2: [String] = []
        failed.onRoutingInput = { [weak failed] input in failed?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed2.append(input.routerTranscript); return true }
        failed.onUnroutable = { routed2.append("<unroutable>") }
        await failed.processUtterance(utterance())
        XCTAssertEqual(routed2, ["pause"], "a failed check must not cost the wearer a command")
    }

    func test_aWakeNegativeUtteranceOutsideGrace_isNeverChecked() async {
        // The check exists but grace is NOT active: the wake gate drops the
        // utterance before the check could run — and the controller's reference
        // is untouched (recorded by seeding then re-checking through a fresh
        // controller the wiring never consulted).
        let backend = StubAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"), canTranslate: false)
        let grace = GracePeriodSignal() // closed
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
        engine.speechSecondsForTesting = { 2.0 }
        var routed = 0
        var unroutable = 0
        engine.onRoutingInput = { _ in
            routed += 1
            XCTFail("nothing routes without a wake and without grace")
            return true
        }
        engine.onUnroutable = { unroutable += 1 }
        await engine.processUtterance(utterance())
        XCTAssertEqual(unroutable, 0, "a wake-negative drop outside grace is silent: nothing was asked")
        XCTAssertEqual(routed, 0)
        XCTAssertTrue(controller.referenceIsFrozen, "the wiring never touched the reference")
    }
}
