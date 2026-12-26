import XCTest
@testable import podcasts

final class SpokenTemplateResolverTests: XCTestCase {

    private let resolver = SpokenTemplateResolver()

    func test_resolve_effectsSetSpeed() {
        let result = resolver.resolve("effects.set_speed", 1.5).text
        // Template: "%gx speed" → "1.5x speed"
        XCTAssertTrue(result.contains("1.5"))
        XCTAssertTrue(result.contains("speed"))
    }

    func test_resolve_sleepSet() {
        let result = resolver.resolve("sleep.set", 30).text
        XCTAssertTrue(result.contains("30"))
        XCTAssertTrue(result.contains("Sleep timer"))
    }

    func test_resolve_playbackPlaying() {
        let result = resolver.resolve("playback.playing", "Test Episode").text
        XCTAssertTrue(result.contains("Test Episode"))
    }

    func test_resolve_positionCurrent() {
        let result = resolver.resolve("position.current", 2, 30).text
        XCTAssertTrue(result.contains("2"))
        XCTAssertTrue(result.contains("30"))
    }

    func test_resolve_chapterJumpedToIndex() {
        let result = resolver.resolve("chapter.jumped_to_index", 3).text
        XCTAssertTrue(result.contains("3"))
    }

    func test_resolve_missingKey_returnsEmpty() {
        let result = resolver.resolve("nonexistent.key").text
        XCTAssertTrue(result.isEmpty)
    }

    func test_resolve_noArgKey() {
        let result = resolver.resolve("chapter.next").text
        XCTAssertFalse(result.isEmpty)
    }

    func test_resolve_volumeCurrent() {
        let result = resolver.resolve("volume.current", 75).text
        XCTAssertTrue(result.contains("75"))
    }

    func test_resolve_queueContents() {
        let result = resolver.resolve("queue.contents", 5, "Ep1, Ep2, Ep3").text
        XCTAssertTrue(result.contains("5"))
        XCTAssertTrue(result.contains("Ep1"))
    }

    func test_resolve_bookmarkList() {
        let result = resolver.resolve("bookmark.list", 3, "B1, B2, B3").text
        XCTAssertTrue(result.contains("3"))
        XCTAssertTrue(result.contains("B1"))
    }

    func test_resolve_generalDownloaded() {
        let result = resolver.resolve("general.downloaded").text
        XCTAssertFalse(result.isEmpty)
    }

    func test_resolve_datePublished() {
        let result = resolver.resolve("date.published", "Jul 2, 2026").text
        XCTAssertTrue(result.contains("Jul 2, 2026"))
    }

    /// The line carries the language of the localization that produced it, so the
    /// renderer speaks it without consulting the device locale.
    func test_resolveForUserLocale_carriesTheLanguageTag() {
        let resolver = SpokenTemplateResolver(locale: Locale(identifier: "zh-Hans"))
        let line = resolver.resolveForUserLocale("cloud_error_internal_error")
        XCTAssertEqual(line.language, "zh-Hans")
        XCTAssertEqual(line.text, "抱歉，我刚才没能回答这个问题。请再试一次。")
    }

    /// A main-bundle resolution tags the line with the localization the table
    /// lookup actually used — on the en test host, "en".
    func test_resolve_carriesTheTableLocalization() {
        XCTAssertEqual(resolver.resolve("chapter.next").language, "en")
    }

    /// An INJECTED bundle is tagged from the bundle itself: a bundle loaded from
    /// an `.lproj` directory IS that localization — `en.lproj` → "en", `yue.lproj`
    /// → "yue", the hyphenated `fr-CA.lproj` → "fr-CA". Without this, injected
    /// lines carried an empty tag and full-line equality failed for them. A
    /// non-`.lproj` bundle carries no tag, which is correct: the fallback
    /// `?? Bundle.main` sites only run when the `.lproj` is missing.
    func test_injectedBundleLinesCarryTheirLocalization() throws {
        let app = Bundle.main
        for name in ["en", "yue", "fr-CA"] {
            let bundle = try XCTUnwrap(app.path(forResource: name, ofType: "lproj").flatMap(Bundle.init(path:)), "\(name).lproj missing")
            let resolver = SpokenTemplateResolver(localeBundle: bundle)
            XCTAssertEqual(resolver.resolvedLocalization, name, "\(name).lproj must tag as \(name)")
        }
        let en = try XCTUnwrap(app.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:)), "en.lproj missing")
        let enResolver = SpokenTemplateResolver(localeBundle: en)
        XCTAssertEqual(
            enResolver.resolveForUserLocale("cloud_error_connection_lost").language,
            "en",
            "the tag must reach the line — that is where the renderer reads it"
        )
        let notLproj = SpokenTemplateResolver(localeBundle: Bundle(for: SpokenTemplateResolver.self))
        XCTAssertNil(notLproj.resolvedLocalization)
    }
}

// MARK: Chosen voice language → real lproj

extension SpokenTemplateResolverTests {
    /// Bare voice-language codes must land on the bundles that actually carry the
    /// templates: zh has no zh.lproj — the mapping sends it to zh-Hans. Runs against
    /// the app's real bundle; the Italian locale is the phone that chose a voice
    /// language other than its own.
    func test_everyChosenVoiceLanguage_resolvesItsOwnLine_overAnItalianPhone() {
        for language in ["en", "zh", "ja", "ko", "yue", "de", "es", "fr"] {
            let resolver = SpokenTemplateResolver(
                locale: Locale(identifier: "it_IT"),
                chosenVoiceLanguageProvider: { language }
            )
            let line = resolver.resolveForUserLocale("general.sign_in_required")
            XCTAssertFalse(line.isEmpty, "\(language) chosen must resolve its own template")
            XCTAssertNotNil(resolver.resolvedLocalization, "\(language) chosen must land on a bundle")
        }
    }

    func test_chosenZh_resolvesTheZhHansBundle_notThePhoneLocale() {
        let resolver = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { "zh" }
        )
        XCTAssertFalse(resolver.resolveForUserLocale("general.sign_in_required").isEmpty)
        XCTAssertEqual(resolver.resolvedLocalization, "zh-Hans")
    }

    /// The sinks hold one resolver for the app's lifetime; a choice made after
    /// launch must change the very next line, so the provider is read at
    /// resolve time, not in init.
    func test_changingTheChoice_changesTheNextResolvedLine() {
        var chosen: String?
        let resolver = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { chosen }
        )
        XCTAssertTrue(resolver.resolveForUserLocale("general.sign_in_required").isEmpty,
                      "no choice yet: the Italian phone has no Italian templates")
        chosen = "en"
        XCTAssertEqual(resolver.resolveForUserLocale("general.sign_in_required").text,
                       "Sign in to ask about episodes")
    }

    /// `resolve` (the 70-call-site path) must follow the CHOSEN voice language too:
    /// an Italian phone with voice set to English must get English text TAGGED `en`,
    /// so the renderer voices it with an English voice. Before the fix, `resolve` read
    /// the main bundle (app localization = `it`) and tagged the English fallback text
    /// `it` — English text read aloud by an Italian voice.
    func test_resolve_followsTheChosenVoiceLanguage_notTheHostLocale() {
        let resolver = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { "en" }
        )
        let line = resolver.resolve("chapter.next")
        XCTAssertFalse(line.isEmpty, "a chosen language must resolve its template")
        XCTAssertEqual(line.language, "en", "the tag must name the language of the text")
        XCTAssertEqual(line.text, resolver.resolve("chapter.next").text,
                       "text and tag come from the same bundle")

        // A chosen language that ships its own templates routes `resolve` to
        // THAT bundle: the German line is German text tagged `de`. Pre-fix the
        // main-bundle lookup and a fixed app-localization tag would have said `en`.
        let german = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { "de" }
        ).resolve("cloud_error_limit_exceeded")
        XCTAssertEqual(german.language, "de", "resolve must follow the chosen language on its tag too")
        XCTAssertTrue(german.text.contains("Tageslimit"), "resolve must read the chosen language's table")
    }

    /// Without a choice, `resolve` still tags with the app's own localization.
    func test_resolve_withoutAChoice_keepsTheAppLocalization() {
        let resolver = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { nil }
        )
        XCTAssertEqual(resolver.resolve("chapter.next").language, SpokenTemplateResolver.appLocalization)
    }

    /// The tag the warm-up passes must be the same one `resolve` tags its lines with,
    /// so text, tag, voice and warm-up cannot disagree.
    func test_spokenLanguage_matchesTheResolveTag_forAChosenLanguage() {
        let resolver = SpokenTemplateResolver(
            locale: Locale(identifier: "it_IT"),
            chosenVoiceLanguageProvider: { "en" }
        )
        XCTAssertEqual(resolver.resolve("chapter.next").language, resolver.spokenLocalization().name)
    }
}
