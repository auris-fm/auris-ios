import Foundation

class AsrBackendSelector {

    /// Whether the spec's language matrix has an ASR backend for this locale. Pure — no
    /// backend is constructed. The Settings row gates its visibility on this same check,
    /// so unsupported languages never see a dead Voice Control entry; selection fails
    /// closed at activation time.
    static func supports(locale: Locale) -> Bool {
        guard let languageCode = locale.language.languageCode?.identifier else { return false }
        return ["zh", "ja", "ko", "yue", "en", "de", "es", "fr"].contains(languageCode)
    }

    /// Selects the ASR backend by the device's OS locale, per the spec's matrix
    /// (matches Android's `AsrBackendSelector` — no enable gate; the matrix is always live):
    /// zh/ja/ko/yue + en -> SenseVoice (native text, translated downstream);
    /// de/es/fr -> Canary Flash (native translate to English);
    /// otherwise -> nil (unsupported locale). There is no separate activation flag; the
    /// locale matrix is always live.
    func select(locale: Locale) -> AsrBackend? {
        guard Self.supports(locale: locale),
              let lang = locale.language.languageCode?.identifier else {
            return nil
        }
        let modelsRoot = modelsRootURL.path
        switch lang {
        case "zh", "ja", "ko", "yue":
            return SenseVoiceBackend(modelDir: (modelsRoot as NSString).appendingPathComponent("sensevoice-model"))
        case "de", "es", "fr":
            return CanaryFlashBackend(
                modelDir: (modelsRoot as NSString).appendingPathComponent("canary-flash-model"),
                srcLang: lang
            )
        case "en":
            return SenseVoiceBackend(modelDir: (modelsRoot as NSString).appendingPathComponent("sensevoice-model"))
        default:
            return nil
        }
    }

    // MARK: - Paths

    private var modelsRootURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Auris/Models", isDirectory: true)
    }
}
