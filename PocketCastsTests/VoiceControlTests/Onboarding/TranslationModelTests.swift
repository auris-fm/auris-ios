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

/// The translation model a zh/ja/ko/yue phone needs before voice works (onboarding spec,
/// "Model download – Translation model"): voice stays blocked until it is installed, and the
/// gate's readiness is where that shows up.
final class TranslationModelTests: XCTestCase {

    override func tearDown() {
        VoiceLanguages.canTranslate = VoiceLanguages.platformCanTranslate
        super.tearDown()
    }

    func test_onlyTheNonEnglishSpeechLanguagesNeedATranslationModel() {
        for language in ["zh", "ja", "ko", "yue"] {
            XCTAssertTrue(TranslationModel.isNeeded(languageCode: language), language)
        }
        XCTAssertTrue(TranslationModel.isNeeded(languageCode: "zh-Hans"),
                      "a script-tagged Chinese language is the zh voice language")
        XCTAssertTrue(TranslationModel.isNeeded(languageCode: "zh-Hant"))
        for language in ["en", "de", "es", "fr", "it", "ru"] {
            XCTAssertFalse(TranslationModel.isNeeded(languageCode: language), language)
        }
    }

    func test_voiceIsBlockedOnlyWhenALanguageNeedsTheModelAndItIsNotInstalled() {
        XCTAssertTrue(TranslationModel.blocksVoice(languageCode: "zh", installed: false))
        XCTAssertFalse(TranslationModel.blocksVoice(languageCode: "zh", installed: true))
        XCTAssertFalse(TranslationModel.blocksVoice(languageCode: "en", installed: false),
                       "an English phone never translates, so a missing model never blocks it")
    }

    func test_theRowNamesTheLanguage() {
        XCTAssertFalse(TranslationModel.displayName(for: "zh").isEmpty)
        XCTAssertFalse(TranslationModel.displayName(for: "ja").isEmpty)
        XCTAssertEqual(TranslationModel.displayName(for: "yue"), TranslationModel.displayName(for: "zh"),
                       "Cantonese has no separate Apple Translation language and is named as 中文")
    }

    /// A zh phone whose router is ready still stays blocked while Apple's translation model is
    /// not installed — no capture starts — and the moment it is installed and re-checked, the
    /// same service reaches listening.
    @MainActor
    func test_aTranslatingPhoneStaysBlockedUntilItsTranslationModelIsInstalled() async throws {
        let capture = OnboardingRecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: .bluetoothA2DP, uid: "bt-out")]
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.selectionTakesEffect = true
        let installed = Locked(false)
        let service = VoiceControlAssembly()
            .buildVoiceControlService(
                ttsEngine: StubTtsEngine(),
                audioSession: session,
                conditionMonitor: monitor,
                capture: capture,
                inference: FakeLfmInference(),
                modelManager: offlineModelManagerForTesting(),
                asrBackend: { FakeAsrBackend() },
                translationReady: { _ in installed.get() },
                voiceLanguage: { "zh" }
            )!

        var gateStates: [String] = []
        let observer = service.$gateState.sink { state in
            gateStates.append(describe(state))
        }
        defer { observer.cancel() }

        service.startIfAllowed()
        let blocked = await waitUntilOrFalse(timeout: 5) {
            monitor.setup.modelsReady == .blocked(reason: TranslationModel.notInstalledReason)
        }
        XCTAssertTrue(blocked, "the ready router alone must not admit voice on a zh phone without its translation model")
        XCTAssertEqual(capture.startCount, 0, "the microphone is never opened while the translation model is missing")
        XCTAssertFalse(gateStates.contains { $0.contains("listening") }, "saw \(gateStates)")

        // Apple's sheet installed it; the next check sees it and voice works.
        installed.set(true)
        service.translationModelChanged()
        let reached = await waitUntilOrFalse(timeout: 5) {
            gateStates.contains { $0.contains("listening") }
        }
        XCTAssertTrue(reached, "once installed and re-checked the gate must reach listening; saw \(gateStates)")
    }

    /// Below iOS 26 there is no usable translation session, so a zh phone counts as not supported
    /// there: the gate never reports a missing translation model (spec ruling) and the service is
    /// not blocked by one.
    @MainActor
    func test_aPlatformThatCannotTranslate_neverReportsAMissingTranslationModel() async throws {
        VoiceLanguages.canTranslate = false
        let capture = OnboardingRecordingCapture()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: .bluetoothA2DP, uid: "bt-out")]
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.available = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bt-mic")]
        session.selectionTakesEffect = true
        let service = VoiceControlAssembly()
            .buildVoiceControlService(
                ttsEngine: StubTtsEngine(),
                audioSession: session,
                conditionMonitor: monitor,
                capture: capture,
                inference: FakeLfmInference(),
                modelManager: offlineModelManagerForTesting(),
                asrBackend: { FakeAsrBackend() },
                translationReady: { _ in false },
                voiceLanguage: { "zh" }
            )!

        service.startIfAllowed()
        let allowed = await waitUntilOrFalse(timeout: 5) {
            monitor.setup.modelsReady == .allowed
        }
        XCTAssertTrue(allowed, "the ready router admits voice once — no translation model to wait for")
        XCTAssertNotEqual(monitor.setup.modelsReady, .blocked(reason: TranslationModel.notInstalledReason),
                          "a phone that cannot translate must never be blocked on a translation model")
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
