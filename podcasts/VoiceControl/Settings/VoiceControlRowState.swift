import Foundation

/// The Settings → Voice Control row's state (voice-control-core.md, core PR 480): the row is
/// always listed, and is disabled with one localized line naming why where the voice language
/// has no supported speech recognition on this platform version.
///
/// The language read here is the voice language in use, resolved with the ASR's own semantics
/// (`VoiceLanguages.current`) and checked against the ASR's own matrix
/// (`AsrBackendSelector.supports` / `hasBackend(forLanguage:)`), so the row and speech
/// recognition cannot drift apart. A Chinese iOS 18 phone that chose English in onboarding
/// gets an enabled row, because voice works there.
enum VoiceControlRowState: Equatable {
    case enabled
    /// Disabled and does not open. `reasonLanguage` is the voice language in use (primary
    /// subtag); `needsNewerOS` is true when a backend exists for the language but this OS
    /// version cannot run it (zh/ja/ko/yue below iOS 26 — Apple's translation session needs
    /// iOS 26).
    case disabled(reasonLanguage: String, needsNewerOS: Bool)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    /// The single check the row and the speech recognition both read. With no language at
    /// all, `VoiceLanguages.current` falls back to `"en"`, so the row shows enabled while
    /// the ASR backend fails closed; no such input occurs in production.
    static func resolve(chosenVoiceLanguage: String?,
                        appLanguage: String?,
                        canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> VoiceControlRowState {
        let language = VoiceLanguages.current(chosenVoiceLanguage: chosenVoiceLanguage,
                                              appLanguage: appLanguage,
                                              canTranslate: canTranslate)
        if AsrBackendSelector.supports(locale: Locale(identifier: language), canTranslate: canTranslate) {
            return .enabled
        }
        // Needs a newer OS: a backend exists for the language but this platform cannot run it.
        let needsNewerOS = AsrBackendSelector.hasBackend(forLanguage: language) && !canTranslate
        return .disabled(reasonLanguage: language, needsNewerOS: needsNewerOS)
    }

    /// The localized line shown under the disabled row, in `uiLocale` (the app's UI language,
    /// `.current` in production): names the reason — the language has no speech recognition at
    /// all, or, when a newer OS is the cause, which iOS version it needs.
    func line(uiLocale: Locale = .current) -> String {
        guard case .disabled(let language, let needsNewerOS) = self else { return "" }
        let name = Self.displayName(for: language, uiLocale: uiLocale)
        if needsNewerOS {
            return L10n.voiceControlNotAvailableNeedsOs(name)
        }
        return L10n.voiceControlNotAvailable(name)
    }

    /// The language's name in the UI language ("Chinese", "Italian", …).
    static func displayName(for languageCode: String, uiLocale: Locale = .current) -> String {
        let code = VoiceLanguages.primary(languageCode)
        return uiLocale.localizedString(forLanguageCode: code)
            ?? Locale(identifier: "en").localizedString(forLanguageCode: code)
            ?? languageCode
    }
}
