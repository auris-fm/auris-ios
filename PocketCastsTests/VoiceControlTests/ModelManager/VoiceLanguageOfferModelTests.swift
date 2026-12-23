import XCTest
@testable import podcasts

/// The unsupported-language offer is the production caller of
/// `OnboardingVoiceLanguageStore.choose(_:)`: choosing a language writes the
/// choice and starts that language's download exactly once (onboarding spec,
/// "The app says so in one line and offers…").
@MainActor
final class VoiceLanguageOfferModelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "voice-language-offer-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private var starts: [String] = []

    private func makeModel(phoneLanguage: String = "it", canTranslate: Bool = true) -> VoiceLanguageOfferModel {
        let store = OnboardingVoiceLanguageStore(defaults: defaults)
        return VoiceLanguageOfferModel(
            phoneLanguage: phoneLanguage,
            store: store,
            canTranslate: canTranslate,
            startDownload: { [weak self] language in
                self?.starts.append(language)
            }
        )
    }

    func test_unsupportedPhone_showsTheOffer() {
        let model = makeModel(phoneLanguage: "it")
        XCTAssertTrue(model.showsOffer, "a phone whose language has no voice support is offered the 8 languages")
        XCTAssertEqual(VoiceLanguageOfferModel.offerLanguages(), ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"])
    }

    func test_supportedPhone_orExistingChoice_hidesTheOffer() {
        XCTAssertTrue(!makeModel(phoneLanguage: "zh").showsOffer)
        defaults.set("en", forKey: OnboardingVoiceLanguageStore.defaultsKey)
        XCTAssertFalse(makeModel(phoneLanguage: "it").showsOffer,
                       "once a choice exists the offer is done")
    }

    /// Below iOS 26 a translating language is not supported on the phone (spec ruling): a zh
    /// phone sees the offer, listing only the languages this phone can run — without
    /// zh/ja/ko/yue.
    func test_zhPhoneBelowIOS26_showsTheOfferWithoutTheTranslatingFour() {
        let model = makeModel(phoneLanguage: "zh", canTranslate: false)
        XCTAssertTrue(model.showsOffer, "zh is not supported below iOS 26, so the offer shows")
        XCTAssertEqual(model.offerLanguages, ["en", "de", "es", "fr"])
        let ja = makeModel(phoneLanguage: "ja", canTranslate: false)
        XCTAssertTrue(ja.showsOffer)
        XCTAssertEqual(ja.offerLanguages, ["en", "de", "es", "fr"])
    }

    func test_choosing_writesTheChoice_andStartsOneDownload() {
        let model = makeModel()
        model.choose("en")
        XCTAssertEqual(defaults.string(forKey: OnboardingVoiceLanguageStore.defaultsKey), "en")
        XCTAssertEqual(self.starts, ["en"], "exactly one download starts")
        XCTAssertFalse(model.showsOffer)
        model.choose("en")
        XCTAssertEqual(self.starts, ["en"], "choosing again does not start a second download")
    }

    func test_choosingADifferentLanguage_afterAChoice_doesNotRestart() {
        let model = makeModel()
        model.choose("en")
        model.choose("de")
        XCTAssertEqual(self.starts, ["en"], "the offer is once: a later choice never starts another download")
        XCTAssertEqual(defaults.string(forKey: OnboardingVoiceLanguageStore.defaultsKey), "en",
                       "the stored choice stays the first one")
    }
}

// MARK: Recognition follows the choice

extension VoiceLanguageOfferModelTests {
    /// Models, recognition and spoken lines all follow the choice.
    /// An Italian phone with English chosen must get a working backend, not
    /// "unsupported locale it".
    @MainActor
    func test_assemblyResolution_italianPhoneWithEnglishChosen_buildsSenseVoiceBackend() {
        let assembly = VoiceControlAssembly()
        let backend = assembly.resolveAsrBackend(
            locale: Locale(identifier: "it_IT"),
            chosenLanguageProvider: { "en" }
        )
        XCTAssertTrue(backend is SenseVoiceBackend, "English chosen must select SenseVoice, got \(String(describing: backend))")
    }

    @MainActor
    func test_assemblyResolution_noChoice_keepsPhoneLocaleSemantics() {
        let assembly = VoiceControlAssembly()
        XCTAssertNil(assembly.resolveAsrBackend(
            locale: Locale(identifier: "it_IT"),
            chosenLanguageProvider: { nil }
        ), "an Italian phone with no choice stays unsupported")

        let german = assembly.resolveAsrBackend(
            locale: Locale(identifier: "it_IT"),
            chosenLanguageProvider: { "de" }
        )
        XCTAssertTrue(german is CanaryFlashBackend, "German chosen must select Canary Flash, got \(String(describing: german))")
    }

    @MainActor
    func test_assemblyResolution_unsupportedChoice_isIgnored() {
        let assembly = VoiceControlAssembly()
        XCTAssertNil(assembly.resolveAsrBackend(
            locale: Locale(identifier: "it_IT"),
            chosenLanguageProvider: { "it" }
        ), "a choice outside the voice matrix must not enable voice")
    }
}
