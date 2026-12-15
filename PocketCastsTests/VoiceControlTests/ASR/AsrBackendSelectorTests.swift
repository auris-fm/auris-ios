import XCTest
@testable import podcasts

final class AsrBackendSelectorTests: XCTestCase {

    func test_select_english_returnsSenseVoice() {
        let selector = AsrBackendSelector()
        let backend = selector.select(locale: Locale(identifier: "en_US"))
        XCTAssertTrue(backend is SenseVoiceBackend)
    }

    func test_select_cjkLocales_returnSenseVoice() {
        let selector = AsrBackendSelector()
        for localeCode in ["zh", "ja", "ko", "yue", "zh_CN"] {
            let backend = selector.select(locale: Locale(identifier: localeCode))
            XCTAssertTrue(backend is SenseVoiceBackend, "Locale \(localeCode) should route to SenseVoice")
        }
    }

    func test_select_deEsFr_returnCanaryFlash() {
        let selector = AsrBackendSelector()
        for localeCode in ["de", "es", "fr"] {
            let backend = selector.select(locale: Locale(identifier: localeCode))
            XCTAssertTrue(backend is CanaryFlashBackend, "Locale \(localeCode) should route to CanaryFlash")
            let canary = backend as? CanaryFlashBackend
            XCTAssertEqual(canary?.srcLang, localeCode, "Canary srcLang should be the locale")
        }
    }

    func test_select_unsupportedLocale_returnsNil() {
        let selector = AsrBackendSelector()
        for localeCode in ["ar", "ru", "pt"] {
            let backend = selector.select(locale: Locale(identifier: localeCode))
            XCTAssertNil(backend, "Locale \(localeCode) should surface unsupported (no Whisper product route)")
        }
    }

    func test_select_noLanguageCode_returnsNil() {
        let selector = AsrBackendSelector()
        // Empty identifier has no language code — must not default to "en"/SenseVoice.
        let locale = Locale(identifier: "")
        XCTAssertNil(locale.language.languageCode, "precondition: empty Locale has no language code")
        XCTAssertNil(
            selector.select(locale: locale),
            "Locale without language code must be unsupported, not SenseVoice"
        )
    }

    func test_assembly_resolveAsrBackend_unsupportedFailsClosed() {
        let assembly = VoiceControlAssembly()
        XCTAssertNil(assembly.resolveAsrBackend(locale: Locale(identifier: "ar")))
        XCTAssertNil(assembly.resolveAsrBackend(locale: Locale(identifier: "ru")))
        XCTAssertTrue(assembly.resolveAsrBackend(locale: Locale(identifier: "en_US")) is SenseVoiceBackend)
        XCTAssertTrue(assembly.resolveAsrBackend(locale: Locale(identifier: "de")) is CanaryFlashBackend)
    }

    /// The Settings row gates its visibility on this exact check, so a supported locale
    /// must show the row's precondition and an unsupported one must hide it (spec matrix:
    /// zh/ja/ko/yue/en/de/es/fr only). The locale is injected — the device language must
    /// not decide the outcome.
    func test_supports_matchesTheSelectionMatrix() {
        for supported in ["en", "zh", "ja", "ko", "yue", "de", "es", "fr", "zh_CN", "fr_CA"] {
            XCTAssertTrue(AsrBackendSelector.supports(locale: Locale(identifier: supported)), "expected supported: \(supported)")
        }
        for unsupported in ["ar", "ru", "pt", "nl", ""] {
            XCTAssertFalse(AsrBackendSelector.supports(locale: Locale(identifier: unsupported)), "expected unsupported: \(unsupported)")
        }
    }
}