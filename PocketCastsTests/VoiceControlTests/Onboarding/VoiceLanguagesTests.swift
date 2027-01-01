import XCTest
@testable import podcasts

/// One voice-language resolver and one capability check for the supported set:
/// the ASR backend, the translation gate and the launch download plan all read these.
final class VoiceLanguagesTests: XCTestCase {

    func test_current_isTheChosenLanguageElseThePhones() {
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: "en", appLanguage: "it"), "en",
                       "an Italian phone that chose English is in English")
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: nil, appLanguage: "de"), "de",
                       "no choice: the phone's own language")
        XCTAssertEqual(VoiceLanguages.current(chosenVoiceLanguage: nil, appLanguage: nil), "en")
    }

    /// The one effective-language resolution the ASR and the Settings row share: the onboarding
    /// choice wins when THIS phone can run it; a choice this OS cannot run is ignored (not a
    /// blocker); otherwise the system language; "en" when neither is reportable.
    func test_effective_followsTheAsrSemantics() {
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: "en", systemLanguage: "zh", canTranslate: false), "en")
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: "zh", systemLanguage: "en", canTranslate: false), "en",
                       "a choice this OS cannot run is ignored: the system language decides")
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: "zh-Hans", systemLanguage: "en", canTranslate: true), "zh")
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: "it", systemLanguage: "de", canTranslate: true), "de",
                       "a choice outside the matrix is ignored")
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: nil, systemLanguage: "de", canTranslate: true), "de")
        XCTAssertEqual(VoiceLanguages.effective(chosenVoiceLanguage: nil, systemLanguage: nil, canTranslate: true), "en")
    }

    func test_supportedOnAPlatformThatCanTranslate_isTheWholeMatrix() {
        XCTAssertEqual(VoiceLanguages.supported(canTranslate: true), ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"])
        for code in ["en", "zh", "ja", "ko", "yue", "de", "es", "fr", "zh-Hans", "fr-CA"] {
            XCTAssertTrue(VoiceLanguages.isSupported(code, canTranslate: true), code)
        }
        XCTAssertFalse(VoiceLanguages.isSupported("it", canTranslate: true))
        XCTAssertFalse(VoiceLanguages.isSupported("ru", canTranslate: true))
    }

    /// Below iOS 26 there is no usable translation session, so the translating four count as
    /// not supported on that phone: the offer lists only the languages it can run, nothing
    /// downloads for zh/ja/ko/yue, and the gate never reports a missing translation model.
    func test_belowIOS26_theTranslatingLanguagesAreNotSupported() {
        XCTAssertEqual(VoiceLanguages.supported(canTranslate: false), ["en", "de", "es", "fr"])
        for code in ["zh", "ja", "ko", "yue", "zh-Hans"] {
            XCTAssertFalse(VoiceLanguages.isSupported(code, canTranslate: false), code)
        }
        XCTAssertTrue(VoiceLanguages.isSupported("en", canTranslate: false))
        XCTAssertFalse(TranslationModel.blocksVoice(languageCode: "zh", installed: false, canTranslate: false),
                       "a language the phone cannot run never blocks on a missing translation model")
        XCTAssertTrue(TranslationModel.blocksVoice(languageCode: "zh", installed: false, canTranslate: true))
        XCTAssertFalse(OnboardingVoicePlanProvider.isVoiceLanguage("zh", canTranslate: false),
                       "nothing downloads for a language this phone cannot run")
        XCTAssertTrue(OnboardingVoicePlanProvider.isVoiceLanguage("de", canTranslate: false))
    }

    @MainActor
    func test_offerOnAPhoneThatCannotTranslate_leavesTheTranslatingFourOut() {
        XCTAssertEqual(VoiceLanguageOfferModel.offerLanguages(canTranslate: false), ["en", "de", "es", "fr"])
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
