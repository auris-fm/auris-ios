import Foundation

/// The platform translation model a voice session needs on phones whose speech is not English
/// (`zh`, `ja`, `ko`, `yue`): without it the session has nothing to translate through, so voice
/// stays blocked until it is installed (onboarding spec, "Model download – Translation model").
enum TranslationModel {
    /// Whether a phone whose voice language is `languageCode` needs a translation model at all.
    static func isNeeded(languageCode: String) -> Bool {
        SetupVoiceReadiness.needsTranslationModel(languageCode: languageCode)
    }

    /// Whether the voice gate must stay closed: the language needs a translation model and the
    /// platform does not have it installed. The one decision the gate and Settings share.
    static func blocksVoice(languageCode: String, installed: Bool) -> Bool {
        isNeeded(languageCode: languageCode) && !installed
    }

    /// The voice language: the offer's choice, else the phone's own language.
    static func voiceLanguage(defaults: UserDefaults = .standard) -> String {
        OnboardingVoiceLanguageStore(defaults: defaults).chosenVoiceLanguage
            ?? Locale.current.language.languageCode?.identifier
            ?? "en"
    }

    /// The language's name for "Needs <language> translation", in that language: the row names
    /// the language the person speaks, not the app's interface language. Cantonese is not a
    /// separate Apple Translation language and is named as the App shows it (中文).
    static func displayName(for languageCode: String) -> String {
        let code = languageCode.lowercased() == "yue" ? "zh" : languageCode
        return Locale(identifier: code).localizedString(forLanguageCode: code)
            ?? Locale.current.localizedString(forLanguageCode: code)
            ?? code
    }
}
