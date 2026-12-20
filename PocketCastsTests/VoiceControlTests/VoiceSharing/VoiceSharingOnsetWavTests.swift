@testable import podcasts
import AVFAudio
import PocketCastsUtils
import XCTest

/// The clip that is actually SHARED, byte for byte, through the REAL segmenter.
///
/// The spec keeps speech from onset, within a five-second bound. Both properties are only real if
/// they hold on the bytes the sink writes, so these controls drive `NativeVadSegmenter` with a
/// DISTINCT pre-roll value and MIXED delivery sizes — the shape that exposes an onset recomputed
/// from each cumulative total instead of measured once — and compare the WAV's samples exactly.
private final class OnsetStubBackend: AsrBackend {
    func ensureReady() async -> Result<Void, Error> { .success(()) }
    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
        AsrResult(text: "", detectedLanguage: nil)
    }
    var requiredModel: ModelSpec {
        ModelSpec(id: "stub", files: [], targetDir: NSTemporaryDirectory())
    }
    var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
    func release() {}
}

/// Reports a POSITIVE wake verdict: the keep conditions require one, and these controls are about
/// the audio the sharing path keeps, not about the detector's answer.
private final class OnsetDetectedWake: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .detected(confidence: 1, completionSample: samples.count)
    }
    func release() {}
}

final class VoiceSharingOnsetWavTests: XCTestCase {
    private var root: URL!

    /// Values chosen so an accidental sample from either region is unmistakable.
    private let preRollValue: Float = 0.02
    private let speechValue: Float = -0.5
    private let frame = 320

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("onset-wav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    /// Drives the REAL engine → segmenter → collector → sink → queue chain and returns the samples
    /// of the WAV published for the segment, or nil when nothing was kept.
    private func sharedSamples(onsetPrefixFrames: Int, speechSamples: Int) throws -> [Float]? {
        // One directory per call: a single test drives several segments, and a leftover folder
        // from an earlier one would make a refused publication look accepted.
        let root = self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let queue = VoiceSharingQueue(
            root: root,
            localDay: { "2026-12-20" },
            canKeep: { _, _ in true },
            chargeKeep: { _, _ in true },
            accountForPublication: { "account-a" },
            ownerForPublication: { "account-a" })
        let sink = VoiceSharingDirectSink(
            queue: queue,
            isEnabled: { true },
            encoderProvenance: {
                VoiceSharingContributionEncoder.Provenance(
                    platform: "ios", appVersion: "9.0", build: "1000", captureSessionID: "gen-A",
                    models: .init(vad: nil, wakeword: nil, asr: nil, translation: nil, router: nil),
                    conversionVersion: "v1")
            },
            // The engine's stubbed detector reports nothing; the keep conditions are proven
            // elsewhere and are not what these controls assert.
            keepConditions: { _ in nil },
            requestUploadDrain: {})
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { true },
            outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { VoiceSharingEnrollmentStore.State() },
            epochProvider: { "epoch-1" }, sessionIdentity: { "gen-A" },
            selectedInputPort: {
                VoiceSharingCollector.SelectedInput(
                    port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1")
            },
            currentOwner: { "account-a" },
            sink: { event in
                let done = DispatchSemaphore(value: 0)
                Task { await sink.handle(event); done.signal() }
                _ = done.wait(timeout: .now() + 10)
            })
        collector.deliversSynchronouslyForTesting = true

        // A segmenter that confirms quickly, and no silence timeout: the segment is closed by the
        // collector at the end of this method, so no wall clock is involved.
        let segmenter = NativeVadSegmenter(threshold: 0.1, silenceTimeoutMs: -1, minSpeechFrames: 2)
        let engine = VoiceAsrEngine(
            capture: SucceedingCapture(), segmenter: segmenter,
            backend: OnsetStubBackend(), signalFilter: SignalFilter(),
            wakeWordDetector: OnsetDetectedWake(),
            gracePeriodSignal: GracePeriodSignal(), translationStage: nil)
        engine.contributionCollector = collector
        XCTAssertTrue(engine.start(), "premise: engine started")
        defer { engine.stop(keepSession: false) }
        let feed = try XCTUnwrap(engine.captureCallbackForTesting, "premise: capture is delivering")

        // DISTINCT pre-roll: held while speech is unconfirmed, so it sits ahead of onset and must
        // never reach the clip.
        for _ in 0..<onsetPrefixFrames {
            feed([Float](repeating: preRollValue, count: frame))
        }
        // MIXED delivery sizes: a 640-sample frame, then 320s. An onset recomputed from each
        // cumulative total slides on this shape and keeps the wrong samples.
        var fed = 0
        var useBig = true
        while fed < speechSamples {
            let width = useBig ? frame * 2 : frame
            let n = min(width, speechSamples - fed)
            feed([Float](repeating: speechValue, count: n))
            fed += n
            useBig.toggle()
        }
        // The keep conditions require a POSITIVE wake verdict on the event. This harness drives the
        // engine with no model, so the verdict is stated explicitly — what is under test here is the
        // AUDIO the sharing path keeps.
        let context = collector.currentCaptureContextForTesting
        if let context {
            collector.engineReported(
                stage: "wake",
                outcome: .init(state: "completed", reason: nil, decision: "detected"),
                context: context)
        }
        _ = collector.speechCompleted([Float](repeating: speechValue, count: 0), context: context)

        let folders = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
        guard let folder = folders.first,
              let wav = try? Data(contentsOf: root.appendingPathComponent(folder)
                .appendingPathComponent("audio.wav")) else { return nil }
        return stride(from: 44, to: wav.count - 1, by: 2).map { offset in
            let raw = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self) }
            return Float(Int16(littleEndian: raw)) / 32_768
        }
    }

    /// The kept clip is the SPEECH and nothing else: no pre-roll sample appears, and every speech
    /// sample the segmenter delivered after onset is present, in order.
    func test_sharedClipIsSpeechFromOnsetExactly() throws {
        let speechSamples = 8_000
        let clip = try XCTUnwrap(sharedSamples(onsetPrefixFrames: 2, speechSamples: speechSamples),
                                 "premise: a clip was kept")
        XCTAssertFalse(clip.contains(preRollValue),
                       "the held pre-roll never appears in the shared clip")
        XCTAssertTrue(clip.contains(speechValue), "premise: speech is in the clip")
        XCTAssertEqual(clip.count, speechSamples,
                       "the clip is exactly the speech, sample for sample — a prefix measured "
                       + "from each cumulative total loses or adds samples here")
    }

    /// The five-second bound is on the SEGMENT: 80,000 speech samples are kept and fit the byte
    /// ceiling; one more is discarded outright.
    func test_theBoundIsFiveSecondsOfSpeech() throws {
        let bound = VoiceSharingCollector.maxRetainedSamples
        XCTAssertEqual(bound, 80_000, "premise: the bound is five seconds at 16 kHz")
        let exactly = try XCTUnwrap(sharedSamples(onsetPrefixFrames: 2, speechSamples: bound),
                                    "exactly five seconds of speech is kept")
        XCTAssertEqual(exactly.count, bound)
        XCTAssertLessThanOrEqual(exactly.count * 2 + 44,
                                 VoiceSharingContributionEncoder.maximumWavBytes)
        XCTAssertNil(try sharedSamples(onsetPrefixFrames: 2, speechSamples: bound + 1),
                     "one sample over the bound is discarded, never truncated")
    }
}

