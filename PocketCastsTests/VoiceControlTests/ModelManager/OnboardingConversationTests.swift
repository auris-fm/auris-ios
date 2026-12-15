import XCTest
@testable import podcasts

/// The step-2 conversation card's wording and language resolution: the spoken onboarding
/// lines follow the chosen voice language, not the app language.
final class OnboardingConversationTests: XCTestCase {
    // MARK: Language resolution

    func test_unsupportedAppLanguage_withChosenVoiceLanguage_linesFollowChoice() {
        // The red test: an Italian phone whose user chose English shows English lines.
        let language = OnboardingConversationLanguageResolver.lineLanguage(
            appLanguage: "it", chosenVoiceLanguage: "en"
        )
        XCTAssertEqual(language, "en")
    }

    func test_regionSubtaggedAppLanguage_mapsToItsVoiceLanguage() {
        // A zh-Hans phone must get zh lines (and agree with the download's language
        // resolution, which uses the bare language code), not fall back to English.
        XCTAssertEqual(OnboardingConversationLanguageResolver.lineLanguage(appLanguage: "zh-Hans", chosenVoiceLanguage: nil), "zh")
        XCTAssertEqual(OnboardingConversationLanguageResolver.lineLanguage(appLanguage: "pt-BR", chosenVoiceLanguage: nil), "en")
    }

    func test_unsupportedAppLanguage_noChoice_fallsBackToEnglish() {
        let language = OnboardingConversationLanguageResolver.lineLanguage(
            appLanguage: "it", chosenVoiceLanguage: nil
        )
        XCTAssertEqual(language, "en")
    }

    func test_supportedAppLanguage_noChoice_usesAppLanguage() {
        XCTAssertEqual(OnboardingConversationLanguageResolver.lineLanguage(appLanguage: "de", chosenVoiceLanguage: nil), "de")
        XCTAssertEqual(OnboardingConversationLanguageResolver.lineLanguage(appLanguage: "ja", chosenVoiceLanguage: nil), "ja")
    }

    func test_unsupportedChosenLanguage_isIgnored_appLanguageWinsIfSupported() {
        XCTAssertEqual(
            OnboardingConversationLanguageResolver.lineLanguage(appLanguage: "fr", chosenVoiceLanguage: "ru"),
            "fr"
        )
    }

    func test_voiceLanguages_matchThePlanBackends() {
        // Same 8 voice languages the download plan and gate know about.
        XCTAssertEqual(
            Set(OnboardingConversationLanguageResolver.voiceSupportedLanguages),
            ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"]
        )
    }

    // MARK: Wording per line language (website i18n, copied into Localizable.strings)

    func test_englishStrings_carryTheWebsiteWording() {
        let strings = OnboardingConversationStrings(languageCode: "en")
        XCTAssertEqual(strings.tabsLabel, "What you can ask")
        XCTAssertEqual(strings.youLabel, "You:")
        XCTAssertEqual(strings.aurisLabel, "Auris:")
        XCTAssertEqual(strings.item(for: .ask)?.request, "“Auris, how long does a habit take to stick?”")
        XCTAssertEqual(strings.item(for: .ask)?.reply, "About two months, she says. Not 21 days.")
        XCTAssertEqual(strings.item(for: .jump)?.request, "“Auris, go back to the part about mornings.”")
        XCTAssertEqual(strings.item(for: .jump)?.reply, "Here’s where she gets to mornings.")
        XCTAssertEqual(strings.item(for: .find)?.request, "“Auris, play something on ancient Rome.”")
        XCTAssertEqual(strings.item(for: .find)?.reply, "Here’s one on Roman roads.")
        XCTAssertEqual(strings.item(for: .find)?.episode, "Roman roads")
        XCTAssertTrue(strings.playerAt.contains("%@"))
    }

    func test_chineseStrings_resolveForBothZhAndYue() {
        // zh and yue resolve to the Chinese wording (the site has one zh file).
        XCTAssertEqual(OnboardingConversationStrings(languageCode: "zh").tabsLabel,
                       OnboardingConversationStrings(languageCode: "yue").tabsLabel)
        XCTAssertNotEqual(OnboardingConversationStrings(languageCode: "zh").tabsLabel, "What you can ask")
    }

    func test_japaneseStrings_areNotEnglish() {
        let strings = OnboardingConversationStrings(languageCode: "ja")
        XCTAssertEqual(strings.item(for: .ask)?.tabTitle, "聞く")
        XCTAssertNotEqual(strings.tabsLabel, "What you can ask")
    }

    func test_eachTabHasFullContent_inEveryVoiceLanguage() {
        for language in OnboardingConversationLanguageResolver.voiceSupportedLanguages {
            let strings = OnboardingConversationStrings(languageCode: language)
            for tab in OnboardingConversationTab.allCases {
                let item = strings.item(for: tab)
                XCTAssertNotNil(item, "\(language)/\(tab) missing")
                XCTAssertFalse(item?.tabTitle.isEmpty ?? true, "\(language)/\(tab) empty title")
                XCTAssertFalse(item?.request.isEmpty ?? true, "\(language)/\(tab) empty request")
                XCTAssertFalse(item?.reply.isEmpty ?? true, "\(language)/\(tab) empty reply")
                XCTAssertEqual(item?.episode == nil, tab != .find, "\(language)/\(tab) episode placement")
            }
            XCTAssertTrue(strings.playerAt.contains("%@"), "\(language) playerAt template")
        }
    }

    func test_unknownLanguage_fallsBackToAppLanguageWithoutCrashing() {
        // An unknown code misses its lproj, so strings resolve from the app's own
        // localization (same as lineLanguage's app-language fallback step).
        let appLanguage = Locale.current.language.languageCode?.identifier ?? "en"
        let strings = OnboardingConversationStrings(languageCode: "xx")
        XCTAssertEqual(strings.tabsLabel, OnboardingConversationStrings(languageCode: appLanguage).tabsLabel)
    }

    // MARK: Choice store

    func test_voiceLanguageStore_roundTripsThroughDefaults() {
        let suite = UserDefaults(suiteName: "onboarding-conversation-tests")!
        suite.removePersistentDomain(forName: "onboarding-conversation-tests")
        let store = OnboardingVoiceLanguageStore(defaults: suite)
        XCTAssertNil(store.chosenVoiceLanguage)
        store.choose("fr")
        XCTAssertEqual(store.chosenVoiceLanguage, "fr")
    }
}

