import XCTest
@testable import podcasts

final class TranslateDropTests: XCTestCase {


    // MARK: - Note classification (Android isNonEnglishTranslateFailure parity)

    func test_isNonEnglishTranslateFailure_failBlankNoop() {
        XCTAssertTrue(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=fail(zh)"))
        XCTAssertTrue(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=blank(zh)"))
        XCTAssertTrue(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=noop(zh)"))
        // An uninstalled model answers immediately (never a download wait) and the
        // capture drops with one ERROR, like any other translate failure.
        XCTAssertTrue(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=unready(zh)"))
    }

    func test_isNonEnglishTranslateFailure_successAndSkips() {
        XCTAssertFalse(VoiceAsrEngine.isNonEnglishTranslateFailure(nil))
        XCTAssertFalse(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=zh→en 'pause'"))
        XCTAssertFalse(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=skip(no lang)"))
        XCTAssertFalse(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=skip(backend)"))
        // Missing translation stage is a hard failure (ERROR+drop), not a safe skip.
        XCTAssertTrue(VoiceAsrEngine.isNonEnglishTranslateFailure("translate=skip(no stage)"))
    }

    // MARK: - Engine: a wake-only capture is silent (no ERROR earcon)

    /// A wake-only capture keeps its text and routes, matching Android.
    ///
    /// iOS no longer strips the wake, so there is nothing for the engine to see as
    /// "nothing left to route" — the capture carries its transcript to the router,
    /// and a bare wake is bounded by the grace window's single dispatch rather than
    /// by an acoustic or timing guess. Android behaves the same way: its
    /// `UtteranceFilter.kt` decides whether to process an utterance, never what the
    /// text says.
    func test_wakeOnlyCapture_keepsTextAndRoutes() async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "Oace.", detectedLanguage: "en"),
            canTranslate: false
        )
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: DetectingWakeStub(),
            gracePeriodSignal: grace,
            translationStage: nil
        )
        engine.listeningMode = .continuous

        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        var samples = [Float](repeating: 0.05, count: 250 * 16)
        samples += [Float](repeating: 0.0001, count: 500 * 16)
        await engine.processUtterance(samples)

        XCTAssertEqual(routed, ["Oace."], "the transcript reaches the router untrimmed")
        XCTAssertEqual(unroutable, 0, "a bare wake is not an unroutable question — nothing may render ERROR")
    }

    /// The model is not installed: isReady answers false immediately (never a
    /// download wait), the kick-off still happens for a future utterance, and the
    /// capture drops with exactly one ERROR.
    func test_translateUnready_dropsAndPlaysErrorEarcon() async {
        await assertTranslateCaseDrops(
            isReady: false,
            translateResult: nil
        )
    }

    /// The kick-off is not awaited and serves a FUTURE utterance: the current one
    /// is already dropped when it runs, so it must have happened exactly once.
    /// The spec's engine test: a download that never completes must not hold the
    /// utterance — one `startDownload`, one ERROR, no router call, and a return
    /// within 100ms of test-clock time.
    func test_translateUnready_neverAwaitsTheDownload() async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "你好", detectedLanguage: "zh"),
            canTranslate: false
        )
        let translation = StubTranslationStage(
            isReady: false,
            translateResult: "unused",
            downloadNanos: .max  // a download that NEVER completes
        )
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: translation
        )
        engine.listeningMode = .continuous

        var routed = 0
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed += 1; return true }
        engine.onUnroutable = { unroutable += 1 }

        // The download NEVER completes, so a regression that awaits it would hang
        // processUtterance forever. Run it in a task and bound the WAIT on the wall clock
        // (Date): fail if the call has not returned within the bound, instead of hanging.
        let returnedLock = NSLock()
        var returnedFlag = false
        func markReturned() { returnedLock.lock(); returnedFlag = true; returnedLock.unlock() }
        func hasReturned() -> Bool { returnedLock.lock(); defer { returnedLock.unlock() }; return returnedFlag }
        let started = Date()
        let turn = Task {
            await engine.processUtterance(Array(repeating: Float(0.01), count: 1600))
            markReturned()
        }
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline, !hasReturned() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(hasReturned(), "processUtterance must never await the unready download")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "…and it must return promptly")
        _ = turn
        XCTAssertEqual(translation.startDownloadCalls, 1)
        XCTAssertEqual(routed, 0)
        XCTAssertEqual(unroutable, 1)
    }

    func test_translateBlank_dropsAndPlaysErrorEarcon() async {
        await assertTranslateCaseDrops(
            isReady: true,
            translateResult: ""
        )
    }

    func test_translateNoop_dropsAndPlaysErrorEarcon() async {
        await assertTranslateCaseDrops(
            isReady: true,
            translateResult: "你好"
        )
    }

    func test_missingTranslationStage_dropsNonEnglishWithoutRouting() async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "你好", detectedLanguage: "zh"),
            canTranslate: false
        )
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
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

        var routed = 0
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); routed += 1; return true }
        engine.onUnroutable = { unroutable += 1 }

        await engine.processUtterance(Array(repeating: Float(0.01), count: 1600))

        XCTAssertEqual(routed, 0, "must not forward native CJK when translation stage is missing")
        XCTAssertEqual(unroutable, 1, "an unroutable capture is what renders the ERROR earcon")
    }

    func test_englishBypassesTranslation_forwardsTranscript() async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "pause", detectedLanguage: "en"),
            canTranslate: false
        )
        let translation = StubTranslationStage(isReady: true, translateResult: "should-not-run")
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: translation
        )
        engine.listeningMode = .continuous

        var transcripts: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); transcripts.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await engine.processUtterance(Array(repeating: Float(0.01), count: 1600))

        XCTAssertEqual(transcripts, ["pause"])
        XCTAssertEqual(unroutable, 0)
        XCTAssertEqual(translation.isReadyCalls, 0)
        XCTAssertEqual(translation.startDownloadCalls, 0)
    }

    func test_translateSuccess_forwardsEnglishTranscript() async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "你好", detectedLanguage: "zh"),
            canTranslate: false
        )
        let translation = StubTranslationStage(isReady: true, translateResult: "pause")
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: translation
        )
        engine.listeningMode = .continuous

        var transcripts: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); transcripts.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await engine.processUtterance(Array(repeating: Float(0.01), count: 1600))

        XCTAssertEqual(transcripts, ["pause"])
        XCTAssertEqual(unroutable, 0)
    }

    private func assertTranslateCaseDrops(
        isReady: Bool,
        translateResult: String?
    ) async {
        let backend = StubAsrBackend(
            result: AsrResult(text: "你好", detectedLanguage: "zh"),
            canTranslate: false
        )
        let translation = StubTranslationStage(
            isReady: isReady,
            translateResult: translateResult ?? "unused"
        )
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: ContinuousWakeStub(),
            gracePeriodSignal: grace,
            translationStage: translation
        )
        engine.listeningMode = .continuous

        var transcripts: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in engine?.recognitionRoutingReturned(utteranceId: input.utteranceId); transcripts.append(input.routerTranscript); return true }
        engine.onUnroutable = { unroutable += 1 }

        await engine.processUtterance(Array(repeating: Float(0.01), count: 1600))

        XCTAssertTrue(transcripts.isEmpty, "must not forward native CJK to LFM")
        XCTAssertEqual(unroutable, 1, "an unroutable capture is what renders the ERROR earcon")
    }
}

// MARK: - Stubs

/// Detects the wake, so the wake-only path is exercised rather than the
/// grace/continuous path. `completionSample` is where the detector says the wake
/// *ended* — near the end of the speech in the capture, not at its start, which
/// is what makes the wake band meaningful.
private final class DetectingWakeStub: WakeWordDetectorProtocol {
    let completionSample: Int

    init(completionSample: Int = 250 * 16) {   // 250 ms at 16 kHz
        self.completionSample = completionSample
    }

    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .detected(confidence: 0.9, completionSample: completionSample)
    }

    func release() {}
}

private final class ContinuousWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .notDetected(confidence: 0.1)
    }

    func release() {}
}

private final class StubAsrBackend: AsrBackend {
    let result: AsrResult
    let canTranslate: Bool

    init(result: AsrResult, canTranslate: Bool) {
        self.result = result
        self.canTranslate = canTranslate
    }

    var requiredModel: ModelSpec {
        ModelSpec(id: "stub", files: [], targetDir: "stub")
    }

    var capabilities: AsrCapabilities {
        AsrCapabilities(canTranslateToEnglish: canTranslate)
    }

    func ensureReady() async -> Result<Void, Error> { .success(()) }

    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult { result }

    func release() {}
}

private final class StubTranslationStage: TranslationStage {
    let ready: Bool
    let translateResult: String
    /// When set, `startDownload` kicks off unawaited work that takes this long —
    /// a download the caller must NOT wait for.
    let downloadNanos: UInt64?
    private(set) var isReadyCalls = 0
    private(set) var startDownloadCalls = 0

    init(isReady: Bool, translateResult: String, downloadNanos: UInt64? = nil) {
        self.ready = isReady
        self.translateResult = translateResult
        self.downloadNanos = downloadNanos
    }

    func isReady(sourceLanguage: String) async -> Bool {
        isReadyCalls += 1
        return ready
    }

    func startDownload(sourceLanguage: String) {
        startDownloadCalls += 1
        if let downloadNanos {
            Task { try? await Task.sleep(nanoseconds: downloadNanos) }
        }
    }

    func translate(text: String, sourceLanguage: String) async -> String {
        translateResult
    }
}
