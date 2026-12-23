import XCTest
@testable import podcasts

/// One voice-language resolver and one capability check for the supported set:
/// the ASR backend, the translation gate and the launch download plan all read these.
final class VoiceLanguagesTests: XCTestCase {

    override func tearDown() {
        VoiceLanguages.canTranslate = VoiceLanguages.platformCanTranslate
        super.tearDown()
    }

    func test_current_isTheChosenLanguageElseThePhones() {
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: "en", appLanguage: "it"), "en",
                       "an Italian phone that chose English is in English")
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: nil, appLanguage: "de"), "de",
                       "no choice: the phone's own language")
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: nil, appLanguage: nil), "en")
    }

    func test_supportedOnAPlatformThatCanTranslate_isTheWholeMatrix() {
        VoiceLanguages.canTranslate = true
        XCTAssertEqual(VoiceLanguages.supported, ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"])
        for code in ["en", "zh", "ja", "ko", "yue", "de", "es", "fr", "zh-Hans", "fr-CA"] {
            XCTAssertTrue(VoiceLanguages.isSupported(code), code)
        }
        XCTAssertFalse(VoiceLanguages.isSupported("it"))
        XCTAssertFalse(VoiceLanguages.isSupported("ru"))
    }

    /// Below iOS 26 there is no usable translation session, so the translating four count as
    /// not supported on that phone: the offer lists only the languages it can run, nothing
    /// downloads for zh/ja/ko/yue, and the gate never reports a missing translation model.
    func test_belowIOS26_theTranslatingLanguagesAreNotSupported() {
        VoiceLanguages.canTranslate = false
        XCTAssertEqual(VoiceLanguages.supported, ["en", "de", "es", "fr"])
        for code in ["zh", "ja", "ko", "yue", "zh-Hans"] {
            XCTAssertFalse(VoiceLanguages.isSupported(code), code)
        }
        XCTAssertTrue(VoiceLanguages.isSupported("en"))
        XCTAssertFalse(TranslationModel.blocksVoice(languageCode: "zh", installed: false, canTranslate: false),
                       "a language the phone cannot run never blocks on a missing translation model")
        XCTAssertTrue(TranslationModel.blocksVoice(languageCode: "zh", installed: false, canTranslate: true))
        XCTAssertFalse(OnboardingVoicePlanProvider.isVoiceLanguage("zh"),
                       "nothing downloads for a language this phone cannot run")
        XCTAssertTrue(OnboardingVoicePlanProvider.isVoiceLanguage("de"))
    }

    @MainActor
    func test_offerOnAPhoneThatCannotTranslate_leavesTheTranslatingFourOut() {
        VoiceLanguages.canTranslate = false
        XCTAssertEqual(VoiceLanguageOfferModel.offerLanguages, ["en", "de", "es", "fr"])
    }

    func test_lprojName_mapsChineseScriptsAndCantonese() {
        XCTAssertEqual(VoiceLanguages.lprojName(for: "zh-Hant"), "zh-Hant")
        XCTAssertEqual(VoiceLanguages.lprojName(for: "zh-TW"), "zh-Hant")
        XCTAssertEqual(VoiceLanguages.lprojName(for: "yue"), "yue")
        XCTAssertEqual(VoiceLanguages.lprojName(for: "zh"), "zh-Hans")
        XCTAssertEqual(VoiceLanguages.lprojName(for: "zh-Hans"), "zh-Hans")
        XCTAssertEqual(VoiceLanguages.lprojName(for: "fr"), "fr")
    }

    // MARK: Choice store

    func test_voiceLanguageStore_roundTripsThroughDefaults() {
        let suite = UserDefaults(suiteName: "voice-languages-tests")!
        suite.removePersistentDomain(forName: "voice-languages-tests")
        let store = OnboardingVoiceLanguageStore(defaults: suite)
        XCTAssertNil(store.chosenVoiceLanguage)
        store.choose("fr")
        XCTAssertEqual(store.chosenVoiceLanguage, "fr")
    }
}
