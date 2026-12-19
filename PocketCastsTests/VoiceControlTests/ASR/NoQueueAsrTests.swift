import XCTest
@testable import podcasts

/// No-queue: an utterance that ends while another one's recognition is in flight
/// never starts ASR and is never processed later. Utterances arrive through the
/// engine's production emission path (`beginUtteranceProcessing`, the body the
/// segmenter's `onUtterance` runs), so the boundary and barge-in cases here see
/// exactly what a second spoken utterance sees on device.
final class NoQueueAsrTests: XCTestCase {

    /// Transcription suspends until the test releases it, so the first utterance's
    /// recognition is genuinely in flight when the second one arrives.
    private final class GatedAsrBackend: AsrBackend {
        let result: AsrResult
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private(set) var transcribeCalls = 0

        init(result: AsrResult) { self.result = result }

        var requiredModel: ModelSpec { ModelSpec(id: "gated", files: [], targetDir: "gated") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func release() {}

        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            lock.lock(); transcribeCalls += 1; lock.unlock()
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released {
                    lock.unlock()
                    c.resume()
                    return
                }
                continuations.append(c)
                lock.unlock()
            }
            return result
        }

        private var released = false
        func releaseAll() {
            lock.lock()
            released = true
            let pending = continuations
            continuations = []
            lock.unlock()
            pending.forEach { $0.resume() }
        }
    }

    private func makeEngine(backend: AsrBackend, wake: WakeWordDetectorProtocol) -> VoiceAsrEngine {
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: NativeVadSegmenter(),
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: wake,
            gracePeriodSignal: grace,
            translationStage: nil
        )
        engine.listeningMode = .continuous
        return engine
    }

    private func waitUntil(_ deadline: Date, _ condition: () -> Bool) -> Bool {
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// BOUNDARY: the second utterance ends while the first is still in
    /// recognition. It is dropped — never transcribed, never routed — and because
    /// it is wake-positive it renders exactly one ERROR on top of the WAKE_WORD
    /// cue its own segment already played.
    func test_secondUtterance_whileRecognitionInFlight_droppedWithError() async throws {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub())

        let lock = NSLock()
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { input in
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }
        engine.onUnroutable = { lock.lock(); unroutable += 1; lock.unlock() }

        let first = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be in recognition before the second arrives"
        )

        let second = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return unroutable == 1
            },
            "the wake-positive drop must render exactly one ERROR"
        )
        backend.releaseAll()
        await first
        await second
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must complete routing"
        )

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(unroutable, 1, "exactly one ERROR for the dropped wake-positive capture")
        XCTAssertEqual(backend.transcribeCalls, 1, "the second utterance must never start ASR")
        XCTAssertEqual(routed, ["pause"], "only the first utterance reaches the router")
    }

    /// The complement: once routing has returned — the cloud answer is pending in
    /// the service — the slot is free, so a barge-in utterance reaches ASR and the
    /// router normally. The busy window never covers the answer wait.
    func test_utteranceAfterRoutingReturned_reachesAsr() async {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub())

        let lock = NSLock()
        var routed: [String] = []
        engine.onRoutingInput = { input in
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }

        let first = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        backend.releaseAll()
        await first
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must have handed off to routing"
        )

        let second = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        backend.releaseAll()
        await second
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause", "pause"]
            },
            "the barge-in utterance must reach ASR and the router"
        )
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(backend.transcribeCalls, 2)
    }

    /// BARGE-IN DROP: a wake-negative follow-up (grace active) that ends while
    /// recognition is in flight is dropped SILENTLY — nothing was asked, so no
    /// ERROR.
    func test_wakeNegativeUtterance_whileRecognitionInFlight_droppedSilently() async throws {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let engine = makeEngine(backend: backend, wake: ContinuousWakeStub())

        let lock = NSLock()
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { input in
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }
        engine.onUnroutable = { lock.lock(); unroutable += 1; lock.unlock() }

        let first = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be in recognition before the second arrives"
        )

        let second = engine.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        // Give the second utterance every chance to (wrongly) reach ASR.
        backend.releaseAll()
        await first
        await second
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must complete routing"
        )

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(unroutable, 0, "a wake-negative drop is silent — nothing was asked")
        XCTAssertEqual(backend.transcribeCalls, 1, "the follow-up must never start ASR")
        XCTAssertEqual(routed, ["pause"], "only the first utterance reaches the router")
    }
}

private final class DetectingWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .detected(confidence: 0.9, completionSample: 250 * 16)
    }
    func release() {}
}

private final class ContinuousWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .notDetected(confidence: 0.1)
    }
    func release() {}
}
