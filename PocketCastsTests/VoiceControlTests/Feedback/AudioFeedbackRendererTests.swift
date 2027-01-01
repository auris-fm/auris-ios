import AVFoundation
import XCTest
@testable import podcasts

@MainActor
final class AudioFeedbackRendererTests: XCTestCase {

    func test_earconResponse_playsEarcon() {
        let earconPlayer = MockEarconPlayer()
        let renderer = AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: MockTtsEngine(), ducker: NoOpDucker())
        renderer.render(.earcon(.success))
        XCTAssertTrue(pumpUntil { earconPlayer.didPlay(.success) })
        XCTAssertTrue(earconPlayer.didPlay(.success))
    }

    func test_spokenResponse_speaksText() {
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: MockEarconPlayer(), ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.render(.spoken(SpokenLine(text: "Playing at 1.5x", language: "en")))
        XCTAssertTrue(pumpUntil { ttsEngine.lastSpokenText != nil })
        XCTAssertEqual(ttsEngine.lastSpokenText, "Playing at 1.5x")
    }

    /// The line's language travels WITH the line, decided where the text is
    /// chosen (the zh-Hans template bundle), so the renderer uses the response's
    /// language — never the device locale. A Chinese line on an en device must
    /// reach TTS as zh.
    func test_spokenResponse_languageComesFromTheLine_notTheDeviceLocale() {
        let templates = SpokenTemplateResolver(locale: Locale(identifier: "zh-Hans"))
        let line = templates.resolveForUserLocale("cloud_error_internal_error")
        XCTAssertFalse(line.isEmpty)
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: MockEarconPlayer(), ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.render(.spoken(line))
        XCTAssertTrue(pumpUntil { ttsEngine.lastSpokenText != nil })
        XCTAssertEqual(ttsEngine.lastSpokenText, "抱歉，我刚才没能回答这个问题。请再试一次。")
        XCTAssertEqual(ttsEngine.lastLanguage, "zh-Hans")
    }

    func test_silentResponse_doesNothing() {
        let earconPlayer = MockEarconPlayer()
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.render(.silent)
        XCTAssertNil(earconPlayer.lastPlayed)
        XCTAssertNil(ttsEngine.lastSpokenText)
    }

    func test_playEarcon_playsTheCue() {
        let earconPlayer = MockEarconPlayer()
        let renderer = AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: MockTtsEngine(), ducker: NoOpDucker())
        renderer.playEarcon(.listeningStart)
        XCTAssertTrue(pumpUntil { earconPlayer.didPlay(.listeningStart) })
        XCTAssertTrue(earconPlayer.didPlay(.listeningStart))
    }

    func test_combinedResponse_playsEarconAndSpeaks() {
        let earconPlayer = MockEarconPlayer()
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.render(.combined(earcon: .success, spoken: SpokenLine(text: "Done", language: "en")))
        XCTAssertTrue(pumpUntil { earconPlayer.didPlay(.success) && ttsEngine.lastSpokenText != nil })
        XCTAssertTrue(earconPlayer.didPlay(.success))
        XCTAssertEqual(ttsEngine.lastSpokenText, "Done")
    }

    func test_newRenderCancelsPrevious() async {
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: MockEarconPlayer(), ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.render(.spoken(SpokenLine(text: "First", language: "en")))
        renderer.render(.spoken(SpokenLine(text: "Second", language: "en")))
        try? await Task.sleep(nanoseconds: 100_000_000)
        // Second should have cancelled first; cancel should have been called
        XCTAssertTrue(ttsEngine.wasCancelled)
    }

    func test_release_releasesBothEngines() {
        let earconPlayer = MockEarconPlayer()
        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: ttsEngine, ducker: NoOpDucker())
        renderer.release()
        XCTAssertTrue(earconPlayer.wasReleased)
        XCTAssertTrue(ttsEngine.wasReleased)
    }

    /// Pumps the main run loop until `condition` holds. The renderer's render
    /// task is scheduled on the main run loop, and XCTest's wait(for:) does not
    /// reliably advance it, so tests pump directly.
    @discardableResult
    private func pumpUntil(_ condition: () -> Bool, timeout: TimeInterval = 6.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }
}

// MARK: - Mocks

private final class MockEarconPlayer: EarconPlayer {
    var lastPlayed: EarconId?
    var didPlay: [EarconId] = []
    var wasReleased = false

    init() {
        // Skip actual AVAudioEngine setup for tests
        super.init(engine: AVAudioEngine())
    }

    override func hasEarcon(_ id: EarconId) -> Bool {
        true
    }

    override func play(_ id: EarconId) {
        lastPlayed = id
        didPlay.append(id)
    }

    func didPlay(_ id: EarconId) -> Bool {
        didPlay.contains(id)
    }

    override func release() {
        wasReleased = true
        super.release()
    }
}

private final class NoOpDucker: AudioSessionDucking {
    func duck() {}
    func unduck() {}
}

private final class MockTtsEngine: TtsEngineProtocol {
    var lastSpokenText: String?
    var lastLanguage: String?
    var wasWarmedUp = false
    var wasCancelled = false
    var wasReleased = false

    func warmUp(language: String) {
        wasWarmedUp = true
    }

    func speak(text: String, language: String) async -> Bool {
        lastSpokenText = text
        lastLanguage = language
        return true
    }

    func cancel() {
        wasCancelled = true
    }

    func releaseEngine() {
        wasReleased = true
    }
}


// MARK: - Chosen voice language (onboarding spec: spoken lines follow the CHOICE)

extension AudioFeedbackRendererTests {
    /// A phone in Italian with voice set to English speaks English — both the spoken
    /// TEXT (the resolver picks the chosen language's VoiceTemplates) and the TTS
    /// LANGUAGE tag the engine receives (the renderer reads the same choice).
    func testSpokenLineFollowsTheChosenVoiceLanguageOverThePhoneLocale() {
        let italianLine = "Accedi per chiedere informazioni sugli episodi"
        let italian = Self.templateBundle("general.sign_in_required", italianLine)
        let suite = UserDefaults(suiteName: "renderer-voice-choice-tests")!
        suite.removePersistentDomain(forName: "renderer-voice-choice-tests")
        let store = OnboardingVoiceLanguageStore(defaults: suite)
        store.choose("en")
        defer { suite.removePersistentDomain(forName: "renderer-voice-choice-tests") }

        let resolver = SpokenTemplateResolver(
            mainBundle: .main,
            localeBundle: italian,
            chosenVoiceLanguageProvider: { store.chosenVoiceLanguage }
        )
        let line = resolver.resolveForUserLocale("general.sign_in_required")
        XCTAssertEqual(line.text, "Sign in to ask about episodes",
                       "the sign-in line resolves in the CHOSEN voice language, not the phone locale")
        XCTAssertEqual(line.language, "en", "the line is tagged with the chosen language")

        let ttsEngine = MockTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: MockEarconPlayer(), ttsEngine: ttsEngine, ducker: NoOpDucker()
        )
        renderer.render(.spoken(line))
        XCTAssertTrue(pumpUntil { ttsEngine.lastSpokenText != nil })
        XCTAssertEqual(ttsEngine.lastSpokenText, "Sign in to ask about episodes")
        XCTAssertEqual(ttsEngine.lastLanguage, "en", "the engine is told to speak the chosen voice language")
    }

    /// The production bundle must carry the sign-in line: the sink speaks it for guest
    /// questions, and a key only present in test-injected templates plays the error earcon
    /// in every real install.
    func testTheProductionVoiceTemplatesContainTheSignInRequiredLine() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "VoiceTemplates", ofType: "strings", inDirectory: nil, forLocalization: "en"))
        let templates = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
        XCTAssertEqual(templates["general.sign_in_required"], "Sign in to ask about episodes")
    }

    /// Without a choice, behaviour is unchanged: the user's own locale resolves.
    func testSpokenLineWithoutAChoiceKeepsTheUserLocale() {
        let italianLine = "Accedi per chiedere informazioni sugli episodi"
        let italian = Self.templateBundle("general.sign_in_required", italianLine)
        let resolver = SpokenTemplateResolver(
            mainBundle: .main,
            localeBundle: italian,
            chosenVoiceLanguageProvider: { nil }
        )
        XCTAssertEqual(resolver.resolveForUserLocale("general.sign_in_required").text, italianLine)
    }

    private static func templateBundle(_ key: String, _ value: String) -> Bundle {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lproj = dir.appendingPathComponent("it.lproj")
        try? FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        let content = "\"\(key)\" = \"\(value)\";\n"
        try? content.write(to: lproj.appendingPathComponent("VoiceTemplates.strings"), atomically: true, encoding: .utf8)
        return Bundle(path: dir.path)!
    }
}
