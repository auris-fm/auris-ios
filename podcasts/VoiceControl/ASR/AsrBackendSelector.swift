import Foundation

class AsrBackendSelector {

    /// The spec's language matrix — the SINGLE table. Both `supports`/`select` (activation)
    /// and the Settings row's disabled state (`VoiceControlRowState`) read it, so the two
    /// cannot drift apart.
    private enum BackendKind {
        case senseVoice
        case canaryFlash
    }

    private static let matrix: [String: BackendKind] = [
        "zh": .senseVoice, "ja": .senseVoice, "ko": .senseVoice, "yue": .senseVoice, "en": .senseVoice,
        "de": .canaryFlash, "es": .canaryFlash, "fr": .canaryFlash,
    ]

    /// Whether the matrix has an ASR backend for this locale. Pure — no backend is
    /// constructed. The Settings row no longer hides on it (voice-control-core.md: the
    /// destination is always listed, disabled with a reason where this is false), but
    /// activation still fails closed on the same check.
    static func supports(locale: Locale, canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> Bool {
        guard let languageCode = locale.language.languageCode?.identifier else { return false }
        return hasBackend(forLanguage: languageCode) && VoiceLanguages.isSupported(languageCode, canTranslate: canTranslate)
    }

    /// Whether the matrix has ANY backend for this language, whatever the OS version. Pure.
    /// The Settings row reads it to tell the two disabled reasons apart: no backend at all
    /// versus a backend this OS version cannot run.
    static func hasBackend(forLanguage languageCode: String) -> Bool {
        matrix[VoiceLanguages.primary(languageCode)] != nil
    }

    /// Selects the ASR backend by the device's OS locale, per the spec's matrix
    /// (matches Android's `AsrBackendSelector` — no enable gate; the matrix is always live):
    /// zh/ja/ko/yue + en -> SenseVoice (native text, translated downstream);
    /// de/es/fr -> Canary Flash (native translate to English);
    /// otherwise -> nil (unsupported locale). There is no separate activation flag; the
    /// locale matrix is always live.
    func select(locale: Locale, canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> AsrBackend? {
        guard let lang = locale.language.languageCode?.identifier,
              let kind = Self.matrix[lang],
              VoiceLanguages.isSupported(lang, canTranslate: canTranslate) else {
            return nil
        }
        let modelsRoot = modelsRootURL.path
        switch kind {
        case .senseVoice:
            return SenseVoiceBackend(modelDir: (modelsRoot as NSString).appendingPathComponent("sensevoice-model"))
        case .canaryFlash:
            return CanaryFlashBackend(
                modelDir: (modelsRoot as NSString).appendingPathComponent("canary-flash-model"),
                srcLang: lang
            )
        }
    }

    // MARK: - Paths

    private var modelsRootURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Auris/Models", isDirectory: true)
    }
}
