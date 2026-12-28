import Foundation

/// The platform translation model a voice session needs on phones whose speech is not English
/// (`zh`, `ja`, `ko`, `yue`): without it the session has nothing to translate through, so voice
/// stays blocked until it is installed (onboarding spec, "Model download – Translation model").
enum TranslationModel {
    /// The gate's blocked reason on `modelsReady` while the translation model is missing.
    static let notInstalledReason = "translation_not_installed"

    /// Whether a phone whose voice language is `languageCode` needs a translation model at all.
    static func isNeeded(languageCode: String) -> Bool {
        VoiceLanguages.translating.contains(VoiceLanguages.primary(languageCode))
    }

    /// Whether the voice gate must stay closed: the platform can translate, the language needs a
    /// translation model, and the platform does not have it installed. The one decision the gate
    /// and Settings share. Below iOS 26 a translating language is not supported at all
    /// (`VoiceLanguages.platformCanTranslate`), so it never blocks with a missing model.
    static func blocksVoice(languageCode: String, installed: Bool, canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> Bool {
        canTranslate && isNeeded(languageCode: languageCode) && !installed
    }

    /// The language's name for "Needs <language> translation", in that language: the row names
    /// the language the person speaks, not the app's interface language. Cantonese is not a
    /// separate Apple Translation language and is named as 中文.
    static func displayName(for languageCode: String) -> String {
        let code = VoiceLanguages.primary(languageCode) == "yue" ? "zh" : VoiceLanguages.primary(languageCode)
        return Locale(identifier: code).localizedString(forLanguageCode: code)
            ?? Locale.current.localizedString(forLanguageCode: code)
            ?? code
    }
}
