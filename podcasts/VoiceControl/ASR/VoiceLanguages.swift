import Foundation

/// The phone's voice languages, the one answer to "which language is voice in", and the one
/// capability the supported set depends on.
///
/// Below iOS 26 there is no usable Apple translation session (`TranslationSession(installedSource:)`
/// needs iOS 26 — see docs/specs/arch/ios.md), so a translating language (zh/ja/ko/yue) counts as
/// **not supported on that phone**: nothing downloads at launch and step 1 takes the
/// unsupported-language path (spec ruling). The translation gate and Apple's sheet apply only
/// when the platform can translate.
///
/// `canTranslate` is a parameter with `platformCanTranslate` as its default everywhere, so tests
/// can exercise the below-26 behaviour without a mutable global.
enum VoiceLanguages {
    /// The speech matrix: the languages the ASR backends cover.
    static let all = ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"]
    /// The languages whose speech is not English and must be translated before the English-only
    /// router.
    static let translating: Set<String> = ["zh", "ja", "ko", "yue"]

    /// Whether THIS OS can translate: Apple's `TranslationSession(installedSource:)` is iOS 26+.
    /// Read-only; the one capability check the supported set depends on.
    static var platformCanTranslate: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    /// The voice languages THIS phone can run: all eight when the platform can translate, else
    /// without the translating four.
    static func supported(canTranslate: Bool = platformCanTranslate) -> [String] {
        canTranslate ? all : all.filter { !translating.contains($0) }
    }

    /// Whether this phone can run voice in `languageCode`. Region/script variants are compared on
    /// their primary subtag (`zh-Hans` → `zh`); the voice languages themselves are bare codes.
    static func isSupported(_ languageCode: String, canTranslate: Bool = platformCanTranslate) -> Bool {
        supported(canTranslate: canTranslate).contains(primary(languageCode))
    }

    static func primary(_ languageCode: String) -> String {
        let lower = languageCode.lowercased()
        return lower.split(separator: "-").first.map(String.init) ?? lower
    }

    /// Language code → the app's localization folder. Chinese lives in zh-Hans; Cantonese has
    /// its own yue.lproj; traditional-script tags (zh-Hant, zh-TW, zh-HK, zh-MO) read the
    /// Traditional set and every other zh reads Simplified.
    static func lprojName(for languageCode: String) -> String {
        switch languageCode {
        case "zh-Hant", "zh-TW", "zh-HK", "zh-MO": return "zh-Hant"
        case "yue": return "yue"
        default:
            if languageCode.hasPrefix("zh") { return "zh-Hans" }
            return languageCode
        }
    }

    /// The one answer to "which language is voice in": the offer's chosen language when there is
    /// one, else the phone's own language; `"en"` when the phone reports none. Used by the ASR
    /// backend, the translation gate, the download plan and the settings surface so they cannot
    /// disagree. Spoken lines and the TTS warm-up do NOT read this: they use
    /// `SpokenTemplateResolver.spokenLocalization()` / `spokenLanguage()`, which map the same
    /// chosen language onto an `.lproj` bundle name (`zh` → `zh-Hans`).
    static func current(chosenVoiceLanguage: String? = OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage,
                        appLanguage: String? = Locale.current.language.languageCode?.identifier) -> String {
        chosenVoiceLanguage ?? appLanguage ?? "en"
    }

    /// The one effective-language resolution with the ASR's semantics: the onboarding choice
    /// wins when THIS phone can run it (a choice this OS cannot run is ignored, not a blocker),
    /// otherwise the system language; `"en"` when neither is reportable. The assembly's backend
    /// resolution and the Settings row's disabled state both read this, so they cannot drift.
    static func effective(chosenVoiceLanguage: String?,
                          systemLanguage: String?,
                          canTranslate: Bool = platformCanTranslate) -> String {
        if let chosen = chosenVoiceLanguage, !chosen.isEmpty,
           isSupported(chosen, canTranslate: canTranslate) {
            return primary(chosen)
        }
        if let system = systemLanguage, !system.isEmpty {
            return primary(system)
        }
        return "en"
    }
}
