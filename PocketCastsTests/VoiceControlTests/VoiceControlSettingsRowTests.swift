import XCTest
@testable import podcasts

/// Voice-control-core.md (core PR 480): Settings → Voice Control is always listed. Where the
/// effective voice language (the onboarding choice if one is made, else the system language —
/// the same resolution the ASR reads) has no supported speech recognition on this platform
/// version, the row is shown disabled with one line saying why, and does not open.
final class VoiceControlSettingsRowTests: XCTestCase {

    // MARK: The effective-language check the row reads

    /// Red: the row must read the same language the ASR does — the onboarding choice wins over
    /// the system language, so a Chinese iOS 18 phone that chose English has working voice and
    /// must get an enabled row.
    func test_theRowReadsTheChosenLanguageNotJustTheSystemLanguage() {
        let state = VoiceControlRowState.resolve(
            chosenVoiceLanguage: "en",
            appLanguage: "zh",
            canTranslate: false
        )
        XCTAssertEqual(state, .enabled, "English was chosen in onboarding and works on iOS 18")
    }

    /// Red: no choice, unsupported system language on this OS → disabled with the reason.
    func test_anUnsupportedLanguageOnThisOSIsDisabledWithTheReason() {
        let state = VoiceControlRowState.resolve(
            chosenVoiceLanguage: nil,
            appLanguage: "zh",
            canTranslate: false
        )
        XCTAssertEqual(state, .disabled(reasonLanguage: "zh", needsNewerOS: true))
        XCTAssertFalse(state.isEnabled)
    }

    /// A language with no speech recognition at all on any OS (Italian) — disabled, and the
    /// reason names the language rather than an OS requirement.
    func test_aLanguageWithNoSpeechRecognitionAtAllIsDisabledWithoutAnOSRequirement() {
        let state = VoiceControlRowState.resolve(
            chosenVoiceLanguage: nil,
            appLanguage: "it",
            canTranslate: true
        )
        XCTAssertEqual(state, .disabled(reasonLanguage: "it", needsNewerOS: false))
    }

    /// Supported language on this OS — enabled, whatever the choice.
    func test_aSupportedLanguageIsEnabled() {
        for language in ["en", "de", "es", "fr"] {
            XCTAssertEqual(
                VoiceControlRowState.resolve(chosenVoiceLanguage: nil, appLanguage: language, canTranslate: false),
                .enabled
            )
        }
        XCTAssertEqual(
            VoiceControlRowState.resolve(chosenVoiceLanguage: nil, appLanguage: "zh", canTranslate: true),
            .enabled,
            "zh on iOS 26 is supported"
        )
    }

    /// A choice outside the matrix is ignored (the ASR does the same): the system language
    /// decides.
    func test_aChoiceOutsideTheMatrixIsIgnored() {
        let state = VoiceControlRowState.resolve(
            chosenVoiceLanguage: "it",
            appLanguage: "zh",
            canTranslate: false
        )
        XCTAssertEqual(state, .disabled(reasonLanguage: "zh", needsNewerOS: true))
    }

    /// No system language reported at all falls back to "en" — the same default the ASR uses.
    func test_noReportedLanguageFallsBackToEnglish() {
        XCTAssertEqual(
            VoiceControlRowState.resolve(chosenVoiceLanguage: nil, appLanguage: nil, canTranslate: false),
            .enabled
        )
    }

    // MARK: The Settings row itself

    /// Red: the row is always visible now, whatever the locale.
    @MainActor
    func test_theVoiceControlRowIsAlwaysVisible() {
        for locale in ["en", "zh", "ar", "ru", "pt", "nl"] {
            XCTAssertTrue(SettingsViewController.TableRow.voiceControl.isVisible(locale: Locale(identifier: locale)),
                          "\(locale): the row is always listed")
        }
    }

    /// The settings row uses the effective language: enabled for a supported one, disabled with
    /// the reason for an unsupported one. The choice and the OS capability are injected — the
    /// device's store and iOS version must not decide the outcome.
    @MainActor
    func test_theRowIsDisabledForAnUnsupportedSystemLanguage() {
        let disabled = SettingsViewController.TableRow.voiceControl.rowState(locale: Locale(identifier: "ar"),
                                                                           chosenVoiceLanguage: nil,
                                                                           canTranslate: true)
        XCTAssertEqual(disabled, .disabled(reasonLanguage: "ar", needsNewerOS: false))
        let enabled = SettingsViewController.TableRow.voiceControl.rowState(locale: Locale(identifier: "en"),
                                                                          chosenVoiceLanguage: nil,
                                                                          canTranslate: false)
        XCTAssertEqual(enabled, .enabled)
    }

    // MARK: The disabled line's copy

    /// The line names the language, in the app's UI language (injected, so the test does not
    /// depend on the machine), and (only when the language needs a newer OS) says which.
    func test_theDisabledLineNamesTheLanguageAndTheRequirement() {
        let needsOS = VoiceControlRowState.disabled(reasonLanguage: "zh", needsNewerOS: true).line(uiLocale: Locale(identifier: "en"))
        XCTAssertTrue(needsOS.contains("Chinese"), needsOS)
        XCTAssertTrue(needsOS.contains("iOS 26"), needsOS)

        let noOS = VoiceControlRowState.disabled(reasonLanguage: "it", needsNewerOS: false).line(uiLocale: Locale(identifier: "en"))
        XCTAssertTrue(noOS.contains("Italian"), noOS)
        XCTAssertFalse(noOS.contains("iOS 26"), "Italian has no speech recognition on any iOS version")
    }

    /// The Korean templates take `%@를`: every language name substituted there ends in 어, so
    /// the `%@를` particle is always the right one and the generic `을(를)` form never appears.
    func test_koreanDisabledLineTemplatesUseTheRightParticle() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let file = repoRoot.appendingPathComponent("podcasts/ko.lproj/Localizable.strings")
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(contents.contains("\"%@를 사용할 수 없습니다.\""), "voice_control_not_available uses %@를")
        XCTAssertTrue(contents.contains("이 iOS 버전에서는 %@를 사용할 수 없습니다."), "voice_control_not_available_needs_os uses %@를")
        XCTAssertFalse(contents.contains("%@을(를)"), "no generic 을(를) particle left in the Korean file")
    }
}
