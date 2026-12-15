import Foundation

/// One tab of the onboarding conversation card (spec step 2): a spoken request, Auris's
/// reply and a player row — "Ask", "Jump" and "Find".
enum OnboardingConversationTab: String, CaseIterable, Equatable {
    case ask, jump, find
}

/// The card's wording, resolved per LINE language — the chosen voice language, not the
/// app language (an Italian phone that chose English shows English lines). Source of the
/// wording: the website i18n (`site/i18n/*.toml`), copied into Localizable.strings.
struct OnboardingConversationStrings: Equatable {
    let youLabel: String
    let aurisLabel: String
    let tabsLabel: String
    /// "Episode at %@" — one %@ placeholder for the position.
    let playerAt: String
    let items: [OnboardingConversationTab: OnboardingConversationItem]

    static let englishFallback = OnboardingConversationStrings(languageCode: "en")

    init(languageCode: String) {
        let bundle: Bundle
        if let path = Bundle.main.path(forResource: Self.lprojName(for: languageCode), ofType: "lproj"),
           let b = Bundle(path: path) {
            bundle = b
        } else {
            bundle = Bundle.main
        }
        func text(_ key: String, _ fallback: String) -> String {
            bundle.localizedString(forKey: key, value: fallback, table: nil)
        }
        let english = Bundle.main.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init) ?? Bundle.main
        func enText(_ key: String) -> String {
            english.localizedString(forKey: key, value: "", table: nil)
        }
        self.youLabel = text("onboarding_card_label_you", enText("onboarding_card_label_you"))
        self.aurisLabel = text("onboarding_card_label_auris", enText("onboarding_card_label_auris"))
        self.tabsLabel = text("onboarding_card_tabs_label", enText("onboarding_card_tabs_label"))
        self.playerAt = text("onboarding_card_player_at", enText("onboarding_card_player_at"))
        var items: [OnboardingConversationTab: OnboardingConversationItem] = [:]
        for tab in OnboardingConversationTab.allCases {
            items[tab] = OnboardingConversationItem(
                tabTitle: text("onboarding_card_tab_\(tab.rawValue)", enText("onboarding_card_tab_\(tab.rawValue)")),
                request: text("onboarding_card_\(tab.rawValue)_request", enText("onboarding_card_\(tab.rawValue)_request")),
                reply: text("onboarding_card_\(tab.rawValue)_reply", enText("onboarding_card_\(tab.rawValue)_reply")),
                episode: tab == .find
                    ? text("onboarding_card_find_episode", enText("onboarding_card_find_episode"))
                    : nil
            )
        }
        self.items = items
    }

    func item(for tab: OnboardingConversationTab) -> OnboardingConversationItem? {
        items[tab]
    }

    /// Voice language → the app's localization folder. Chinese lives in zh-Hans; Cantonese
    /// has its own yue.lproj (the website wording has no separate yue file, so it carries
    /// the Chinese text).
    /// Traditional-script tags (zh-Hant, zh-TW, zh-HK, zh-MO) pick the Traditional set;
    /// every other zh picks Simplified (spec ruling, 2026-12-15).
    static func lprojName(for languageCode: String) -> String {
        switch languageCode {
        case "zh-Hant", "zh-TW", "zh-HK", "zh-MO": return "zh-Hant"
        case "yue": return "yue"
        default:
            // Any other zh region/script variant (zh-CN, zh-SG…) reads Simplified.
            if languageCode.hasPrefix("zh") { return "zh-Hans" }
            return languageCode
        }
    }
}

struct OnboardingConversationItem: Equatable {
    let tabTitle: String
    let request: String
    let reply: String
    /// Only "Find" names an episode ("Roman roads").
    let episode: String?
}

/// Which language the onboarding lines use: the chosen voice language when one was picked
/// (a phone whose own language has no voice support picks one in the offer), otherwise the
/// app language when it has voice support, otherwise English.
enum OnboardingConversationLanguageResolver {
    static let voiceSupportedLanguages = ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"]

    static func lineLanguage(appLanguage: String, chosenVoiceLanguage: String?) -> String {
        if let chosen = chosenVoiceLanguage, voiceSupportedLanguages.contains(chosen) {
            return chosen
        }
        // Region and script subtags (zh-Hans, pt-BR) never match the voice list; the
        // voice languages are bare codes, so compare on the primary subtag.
        let primary = appLanguage.split(separator: "-").first.map(String.init) ?? appLanguage
        if voiceSupportedLanguages.contains(primary) {
            // Keep the full tag for Chinese so the script survives (a zh-Hant phone
            // gets the Traditional card lines, not Simplified); other voice
            // languages are bare codes.
            return primary == "zh" ? appLanguage : primary
        }
        return "en"
    }
}

/// The store for the voice language a user chose on a phone whose own language has no
/// voice support. Injectable override for tests; UserDefaults-backed in the app.
protocol OnboardingVoiceLanguageStoring {
    var chosenVoiceLanguage: String? { get }
    func choose(_ language: String)
}

final class OnboardingVoiceLanguageStore: OnboardingVoiceLanguageStoring {
    static let shared = OnboardingVoiceLanguageStore()
    static let defaultsKey = "onboarding.chosenVoiceLanguage"

    private let defaults: UserDefaults

    /// Inject a `UserDefaults` suite for tests; production reads the standard suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var chosenVoiceLanguage: String? {
        defaults.string(forKey: Self.defaultsKey)
    }

    func choose(_ language: String) {
        defaults.set(language, forKey: Self.defaultsKey)
    }
}
