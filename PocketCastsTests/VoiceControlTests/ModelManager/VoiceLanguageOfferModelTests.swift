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

    private func makeModel(phoneLanguage: String = "it") -> VoiceLanguageOfferModel {
        let store = OnboardingVoiceLanguageStore(defaults: defaults)
        return VoiceLanguageOfferModel(
            phoneLanguage: phoneLanguage,
            store: store,
            startDownload: { [weak self] language in
                self?.starts.append(language)
            }
        )
    }

    func test_unsupportedPhone_showsTheOffer() {
        let model = makeModel(phoneLanguage: "it")
        XCTAssertTrue(model.showsOffer, "a phone whose language has no voice support is offered the 8 languages")
        XCTAssertEqual(VoiceLanguageOfferModel.offerLanguages, ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"])
    }

    func test_supportedPhone_orExistingChoice_hidesTheOffer() {
        XCTAssertTrue(!makeModel(phoneLanguage: "zh").showsOffer)
        defaults.set("en", forKey: OnboardingVoiceLanguageStore.defaultsKey)
        XCTAssertFalse(makeModel(phoneLanguage: "it").showsOffer,
                       "once a choice exists the offer is done")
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
    }
}
