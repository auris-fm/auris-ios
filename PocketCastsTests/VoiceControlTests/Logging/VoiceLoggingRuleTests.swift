import AVFoundation
import PocketCastsUtils
import XCTest
@testable import podcasts

/// The logging rule (voice-control-core.md, Logging): no app log, in any build, includes text
/// the user spoke or typed. A local voice turn writes its routing lines — the ASR line, the
/// classified name, the routed intent — and none of the words the recogniser returned.
///
/// Red on the pre-#227 tree: the ASR line, the classified label and the routed intent all
/// interpolated the transcript, so `spoken` appeared in the collected log lines.
final class VoiceLoggingRuleTests: XCTestCase {

    /// What the recogniser returns for the turn. A sentence a routing line must never carry.
    private static let spoken = "play the secret words episode"

    /// Ready immediately, returns `spoken` unchanged — no model, no network.
    private final class FixedTextBackend: AsrBackend, @unchecked Sendable {
        let text: String

        init(text: String) { self.text = text }

        var requiredModel: ModelSpec { ModelSpec(id: "fixed", files: [], targetDir: "fixed") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            AsrResult(text: text, detectedLanguage: "en")
        }
        func release() {}
    }

    /// Collects the lines the app logs, on whatever thread logged them.
    private final class CapturedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []

        func attach() {
            FileLog.shared.attach { [weak self] _, _, message in
                guard let self else { return }
                lock.lock(); lines.append(message); lock.unlock()
            }
        }

        var all: [String] {
            lock.lock(); defer { lock.unlock() }
            return lines
        }

        func contains(_ needle: String) -> Bool {
            all.contains { $0.contains(needle) }
        }
    }

    override func tearDown() {
        // A receiver can only be added, never removed; the closures above hold their collector
        // weakly, so the lines of one test never reach another's assertions.
        super.tearDown()
    }

    /// Waits for a condition with a bounded poll, so an unmet premise FAILS rather than hangs.
    @MainActor
    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    @MainActor
    func test_aLocalVoiceTurn_logsItsRoutingLines_andNoneOfTheSpokenText() async throws {
        let log = CapturedLines()
        log.attach()

        let inference = FakeLfmInference()
        inference.classifyLabel = "no_match:" // classified, and nothing to run: the "intent none" route
        let backend = FixedTextBackend(text: Self.spoken)
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("logging_rule_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)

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
            asrBackend: { backend }
        ) else {
            XCTFail("the assembly built no service, so this control proves nothing")
            return
        }

        service.startIfAllowed()
        let listening = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(listening, "premise: the service is listening")
        let routerReady = await waitUntil(timeout: 20) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "premise: the intent router is ready")

        // The SERVICE's engine, the same seam production ASR uses; a wake opens the turn.
        let engine = service.asrEngineForTesting
        let installedWake = engine.onWakeWordDetected
        XCTAssertNotNil(installedWake, "the service must install onWakeWordDetected")
        installedWake?()

        await engine.processUtterance([Float](repeating: 0.01, count: 1600))

        let routed = await waitUntil(timeout: 15) {
            log.contains("[VoicePipeline] cloud escalation (reason=")
        }
        XCTAssertTrue(routed, "the turn never reached a routing outcome; lines=\(log.all)")

        let lines = log.all
        XCTAssertTrue(lines.contains { $0.contains("[VoicePipeline] asr ") && $0.contains("ut=") },
                      "the ASR routing line must still be written; lines=\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("[VoicePipeline] cloud escalation (reason=no_match)") },
                      "the routing outcome line must still be written; lines=\(lines)")
        XCTAssertFalse(lines.contains { $0.contains(Self.spoken) },
                       "the spoken text reached the log: \(lines.filter { $0.contains(Self.spoken) })")
        XCTAssertFalse(lines.contains { $0.contains("secret words") },
                       "part of the spoken text reached the log")
    }

    /// The intent's log name carries the tool and action — never its argument values, which
    /// are the user's own words (a bookmark title, a chapter title, the cloud request).
    func test_intentLogName_carriesNoArgumentText() {
        let title = "my private bookmark title"
        XCTAssertEqual(VoiceAnalytics.logName(of: BookmarkIntent.add(title: title)), "bookmark.add")
        XCTAssertEqual(VoiceAnalytics.logName(of: ChapterIntent.byTitle(title)), "chapter.by_title")
        XCTAssertEqual(VoiceAnalytics.logName(of: PlaybackIntent.pause), "playback.pause")
        let cloudRoute = CloudRouteIntent(request: title, tier: .free, latency: LatencyHandle())
        XCTAssertEqual(VoiceAnalytics.logName(of: cloudRoute), "cloud_route")
        XCTAssertFalse(VoiceAnalytics.logName(of: BookmarkIntent.add(title: title)).contains(title))
        XCTAssertFalse(VoiceAnalytics.logName(of: cloudRoute).contains(title))
    }
}
