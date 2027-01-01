import Foundation

/// The Settings → Voice Control row's state (voice-control-core.md, core PR 480): the row is
/// always listed, and is disabled with one localized line naming why where the voice language
/// has no supported speech recognition on this platform version.
///
/// The language read here is the voice language in use — the onboarding choice if one is made,
/// otherwise the system language — the SAME resolution the ASR runs in (`VoiceLanguages.current`
/// / `VoiceLanguages.isSupported`). So a Chinese iOS 18 phone that chose English in onboarding
/// gets an enabled row, because voice works there.
enum VoiceControlRowState: Equatable {
    case enabled
    /// Disabled and does not open. `reasonLanguage` is the voice language in use (primary
    /// subtag); `needsNewerOS` is true when the language is in the matrix but this OS version
    /// cannot run it (zh/ja/ko/yue below iOS 26 — Apple's translation session needs iOS 26).
    case disabled(reasonLanguage: String, needsNewerOS: Bool)

    var isEnabled: Bool {
        if case .enabled = self { return true }
        return false
    }

    /// The single check the row and the speech recognition both read.
    static func resolve(chosenVoiceLanguage: String?,
                        appLanguage: String?,
                        canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> VoiceControlRowState {
        // A choice outside the matrix is ignored: the system language decides (as the ASR does).
        let language: String
        if let chosen = chosenVoiceLanguage, !chosen.isEmpty, isInMatrix(chosen) {
            language = VoiceLanguages.primary(chosen)
        } else if let app = appLanguage, !app.isEmpty {
            language = VoiceLanguages.primary(app)
        } else {
            language = "en"
        }
        if isInMatrix(language) && VoiceLanguages.isSupported(language, canTranslate: canTranslate) {
            return .enabled
        }
        // Needs a newer OS: the language IS in the matrix but this platform cannot translate it.
        let needsNewerOS = isInMatrix(language) && !canTranslate
        return .disabled(reasonLanguage: language, needsNewerOS: needsNewerOS)
    }

    /// The localized line shown under the disabled row: names the language in the app's
    /// language, and says which iOS version is needed when that is the reason.
    var line: String {
        guard case .disabled(let language, let needsNewerOS) = self else { return "" }
        let name = Self.displayName(for: language)
        if needsNewerOS {
            return L10n.voiceControlNotAvailableNeedsOs(name)
        }
        return L10n.voiceControlNotAvailable(name)
    }

    /// The language's name in the app's own UI language ("Chinese", "Italian", …).
    static func displayName(for languageCode: String) -> String {
        let code = VoiceLanguages.primary(languageCode)
        return Locale.current.localizedString(forLanguageCode: code)
            ?? Locale(identifier: "en").localizedString(forLanguageCode: code)
            ?? languageCode
    }

    /// Whether a language is in the speech matrix at all (independent of the OS version).
    private static func isInMatrix(_ languageCode: String) -> Bool {
        VoiceLanguages.all.contains(VoiceLanguages.primary(languageCode))
    }
}
