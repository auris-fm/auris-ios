import AVFoundation
import Combine
import XCTest
@testable import podcasts

/// The gate state as the logs write it. `$gateState` emits in willSet, so a sink that reads
/// `service.gateState` would record the PREVIOUS value; format the emitted one instead.
private func describe(_ state: GateState) -> String {
    switch state {
    case .off(let reason): return "off(\(reason))"
    case .listening(let mode): return "listening(\(mode))"
    }
}

/// A capture double that records every start it is asked for, so a test can prove the
/// microphone is never opened — not merely that the gate's starting value looks blocked.
private final class OnboardingRecordingCapture: NativeAudioCapture {
    private(set) var startCount = 0
    init() { super.init(session: FakeCaptureAudioSession()) }
    override func start() throws { startCount += 1 }
}

/// Merlin's onboarding run opened the microphone before any model existed: the gate
/// walked off(noContext) → off(noMicrophone) → **listening(wakeWord)** → voiceNotReady →
/// off(setupNotReady). The fix starts `modelsReady` blocked, and these controls hold the
/// property at the level a user experiences it — through the SERVICE and the GATE, not by
/// reading one starting value.
final class OnboardingMicGateTests: XCTestCase {

    private func port(_ type: AVAudioSession.Port, uid: String) -> AudioPort {
        AudioPort(portType: type, uid: uid)
    }

    /// A fresh install (no models on disk, so the router never becomes ready) must never
    /// acquire the microphone: no capture start, and no `listening` gate state at any point
    /// while the service is armed and its gate re-evaluates.
    @MainActor
    func test_aFreshInstallNeverStartsCaptureAndNeverReachesListening() async throws {
        let capture = OnboardingRecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let service = VoiceControlAssembly()
            .buildVoiceControlService(
                ttsEngine: StubTtsEngine(),
                audioSession: FakeAudioSessionControlling(),
                conditionMonitor: monitor,
                capture: capture,
                inference: FakeLfmInference(),
                modelManager: offlineModelManagerForTesting(),
                asrBackend: { FakeAsrBackend() }
            )!
        XCTAssertFalse(monitor.setup.isReady, "premise: a fresh install has no verified models")

        var gateStates: [String] = []
        let observer = service.$gateState.sink { state in
            gateStates.append(describe(state))
        }
        defer { observer.cancel() }

        service.startIfAllowed()
        // Let the arming pipeline run: preload, the router's refusal, and the gate's
        // re-evaluation for the model readiness the service reports.
        try await Task.sleep(nanoseconds: 1_500_000_000)

        XCTAssertEqual(capture.startCount, 0,
                       "a fresh install must never open the microphone")
        XCTAssertFalse(gateStates.contains { $0.contains("listening") },
                       "the gate must never reach listening before models are ready; saw \(gateStates)")
    }

    /// The positive case: once the router reports the models ready, the same service DOES
    /// reach listening — otherwise the fix would leave every existing install silent.
    ///
    /// The route is a headset: capture requires an `.isolated` microphone, and a service
    /// built on the simulator's built-in mic stays off(noMicrophone) no matter what the
    /// readiness says — that is a different blocker, not the one under test here.
    @MainActor
    func test_onceModelsAreReadyTheGateReachesListening() async throws {
        let capture = OnboardingRecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let session = FakeAudioSessionControlling()
        session.outputs = [port(.bluetoothA2DP, uid: "bt-out")]
        session.inputs = [port(.bluetoothHFP, uid: "bt-mic")]
        session.available = [port(.bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [port(.bluetoothHFP, uid: "bt-mic")]
        session.selectionTakesEffect = true
        let service = VoiceControlAssembly()
            .buildVoiceControlService(
                ttsEngine: StubTtsEngine(),
                audioSession: session,
                conditionMonitor: monitor,
                capture: capture,
                inference: FakeLfmInference(),
                modelManager: offlineModelManagerForTesting(),
                asrBackend: { FakeAsrBackend() }
            )!

        var gateStates: [String] = []
        let observer = service.$gateState.sink { state in
            gateStates.append(describe(state))
        }
        defer { observer.cancel() }

        service.startIfAllowed()
        // No hand-set readiness: the service's own router check reads the seeded model files
        // from disk and reports the models ready by itself.

        let reached = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening") }
        }
        XCTAssertTrue(reached,
                      "with models ready the gate must reach listening; saw \(gateStates)")
        XCTAssertGreaterThan(capture.startCount, 0,
                             "reaching listening means capture actually started")
    }

    /// The download finishes AFTER the service armed. On a fresh install the router's model
    /// check is a one-shot disk read that fails at once (`voiceNotReady`) while the ~480 MB
    /// download is still going: without the download's ready event re-running it, voice stays
    /// dead until the app is killed. This is the real path end to end — the status owner
    /// reaches Ready, posts the event, the service checks the router again against the files
    /// the plan installed, and the gate reaches listening in the same process.
    @MainActor
    func test_aDownloadThatFinishesAfterArmingMakesVoiceWorkInTheSameProcess() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("onboarding-ready-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadingModelManager(storageDir: root)
        let capture = OnboardingRecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let session = FakeAudioSessionControlling()
        session.outputs = [port(.bluetoothA2DP, uid: "bt-out")]
        session.inputs = [port(.bluetoothHFP, uid: "bt-mic")]
        session.available = [port(.bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [port(.bluetoothHFP, uid: "bt-mic")]
        session.selectionTakesEffect = true
        let service = VoiceControlAssembly()
            .buildVoiceControlService(
                ttsEngine: StubTtsEngine(),
                audioSession: session,
                conditionMonitor: monitor,
                capture: capture,
                inference: FakeLfmInference(),
                modelManager: manager,
                asrBackend: { FakeAsrBackend() }
            )!

        var gateStates: [String] = []
        let observer = service.$gateState.sink { state in
            gateStates.append(describe(state))
        }
        defer { observer.cancel() }

        service.startIfAllowed()
        let blocked = await waitUntilOrFalse(timeout: 5) {
            if case .blocked(let reason) = monitor.setup.modelsReady { return reason == "router_not_ready" }
            return false
        }
        XCTAssertTrue(blocked, "premise: with no models on disk the first check reports router_not_ready")

        // The launch plan installs the router's files and finishes: the download's ready
        // event is what tells the already-armed service to look again.
        manager.installRouterFiles()
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            cachedLfmReleaseProvider: { manager.cachedLfmRelease() },
            chosenLanguageProvider: { "en" }
        )
        let routerPlan = ModelDownloadPlan(files: [
            ModelDownloadPlan.File(
                name: "function-call/model.gguf",
                bytes: UInt64(manager.lfmModelFile.lastPathComponent.utf8.count),
                url: URL(string: "https://example.test/model.gguf")!,
                sha256: ""
            ),
        ])
        await status.startWithPlan(routerPlan, downloader: UnneededDownloader())
        XCTAssertEqual(status.state, .ready, "premise: the plan is Ready once its files are on disk")

        let reached = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening") }
        }
        XCTAssertTrue(reached,
                      "the download's ready event must let voice reach listening in the same process; saw \(gateStates)")
        XCTAssertGreaterThan(capture.startCount, 0, "reaching listening means capture actually started")
    }

    private func waitUntilOrFalse(timeout: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }
}

/// A model manager whose router files are absent until the plan installs them: the first
/// check fails the way a real fresh install does, and once the files exist the check runs the
/// production disk path (`ModelManager.ensureLfmModel`). No production seam is added — the
/// assembly already accepts `modelManager:`.
private final class DownloadingModelManager: ModelManager, @unchecked Sendable {
    private let installLock = NSLock()
    private var installed = false

    func installRouterFiles() {
        seedLfmAssetsForTestingForPositive(manager: self)
        installLock.lock(); installed = true; installLock.unlock()
    }

    override func ensureLfmModel() async -> Result<Void, Error> {
        installLock.lock()
        let ready = installed
        installLock.unlock()
        guard ready else { return .failure(ModelError.voiceNotReady) }
        return await super.ensureLfmModel()
    }
}

/// The status owner's plan-executor for a plan whose files are already on disk: it must never
/// be asked to download anything.
private struct UnneededDownloader: ModelDownloadPlanExecuting {
    func download(files: [ModelDownloadPlan.File], progress: ((Double) -> Void)?, to directory: URL) async -> Result<Void, Error> {
        .failure(ModelError.downloadFailed)
    }
}