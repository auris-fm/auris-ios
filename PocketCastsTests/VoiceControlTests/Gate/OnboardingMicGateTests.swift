import AVFoundation
import Combine
import XCTest
@testable import podcasts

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
        let observer = service.$gateState.sink { _ in
            gateStates.append(service.gateStateForTesting)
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
        let observer = service.$gateState.sink { _ in
            gateStates.append(service.gateStateForTesting)
        }
        defer { observer.cancel() }

        service.startIfAllowed()
        monitor.updateModelsReady(.allowed)

        let reached = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening") }
        }
        XCTAssertTrue(reached,
                      "with models ready the gate must reach listening; saw \(gateStates)")
        XCTAssertGreaterThan(capture.startCount, 0,
                             "reaching listening means capture actually started")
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