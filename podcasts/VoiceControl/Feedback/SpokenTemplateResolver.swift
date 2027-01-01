import Foundation

/// Resolves spoken response templates from VoiceTemplates.strings.
///
/// Each template key maps to a format string with `%@` placeholders.
/// Call `resolve(_:_:)` with the key and positional arguments to produce
/// a localized spoken string.
class SpokenTemplateResolver {
    private let tableName = "VoiceTemplates"
    /// The localization actually selected for the user's locale, exposed so tests
    /// can assert the *bundle choice* rather than a translation that may not exist
    /// (PR #19 review).
    private(set) var resolvedLocalization: String?
    private let mainBundle: Bundle
    /// The bundle holding the **user's own** locale, or nil when the app has no
    /// resources for it.
    private let localeBundle: Bundle?
    /// The localization of `localeBundle`, captured ONCE in `init` (an injected
    /// `.lproj` bundle is tagged from the bundle itself). A fall-through tags with
    /// this immutable value, never with state a chosen-language path may have
    /// overwritten — a stale tag after a choice change.
    private let localeLocalization: String?

    /// - Parameter localeBundle: injectable for tests; defaults to the bundle for
    ///   the current language, discovered explicitly so a missing translation can
    ///   be *detected* rather than silently falling back to the base language.
    ///   An injected bundle is tagged from the bundle itself: a bundle loaded
    ///   from an `.lproj` directory IS that localization (`en.lproj` → "en").
    ///
    /// When the user CHOSE a voice language (onboarding language offer; nil until then),
    /// spoken lines resolve in that language rather than the phone's own locale
    /// (onboarding spec: a phone in Italian with voice set to English hears the English
    /// line). Injectable for tests; production reads the onboarding choice store.
    private let chosenVoiceLanguageProvider: () -> String?

    init(mainBundle: Bundle = .main, localeBundle: Bundle? = nil, locale: Locale = .current,
         chosenVoiceLanguageProvider: @escaping () -> String? = { OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage }) {
        self.mainBundle = mainBundle
        self.chosenVoiceLanguageProvider = chosenVoiceLanguageProvider
        if let localeBundle {
            self.localeBundle = localeBundle
            // `preferredLocalizations` cannot name an injected bundle: an `.lproj`
            // directory has no Info.plist or nested `.lproj`, so it answers the
            // user's preference or the development region, not the folder's
            // language (an en-preferred host reports "en" for a zh-Hans bundle).
            let localization: String? = localeBundle.bundleURL.pathExtension == "lproj"
                ? localeBundle.bundleURL.deletingPathExtension().lastPathComponent
                : nil
            self.localeLocalization = localization
            self.resolvedLocalization = localization
        } else {
            // A hyphenated tag (zh-Hans, pt-BR) never matches its own `.lproj` by
            // full identifier alone, so the candidates are the full tag, then
            // language-script, then the bare language — all drawn from the user's
            // locale, never from the app's preferred localizations (a broad
            // fallback would return the default English bundle and speak it to an
            // unsupported non-English user — PR #19 review).
            let tag = locale.identifier.replacingOccurrences(of: "_", with: "-")
            let language = locale.language.languageCode?.identifier
            let script = locale.language.script?.identifier
            // Only candidates **from the user's own locale**: a broad
            // `preferredLocalizations` fallback would happily return the app's
            // default English bundle for an unsupported non-English locale, which
            // is the base-language speech the rule forbids (PR #19 review).
            let scriptTag: String? = {
                guard let language, let script else { return nil }
                return "\(language)-\(script)"
            }()
            let names = [tag, scriptTag, language].compactMap { $0 }
            let match = names
                .lazy
                .compactMap { name -> (String, Bundle)? in
                    guard let path = mainBundle.path(forResource: name, ofType: "lproj"),
                          let bundle = Bundle(path: path) else { return nil }
                    return (name, bundle)
                }
                .first
            self.resolvedLocalization = match?.0
            self.localeLocalization = match?.0
            self.localeBundle = match?.1
        }
    }

    /// Resolves a template **only when the user's own locale has a translation**.
    ///
    /// Returns "" when that locale has no entry — including when the base
    /// language does — because the channel here is speech and has no affordance
    /// for a language the user doesn't read: an English sentence spoken to a
    /// Korean user conveys nothing while occupying the channel that should be
    /// signalling failure. Callers fall back to the error earcon, which reads as
    /// "that didn't work" in every language (spec ruling, 2026-09-24).
    ///
    /// Revisit when translations are added: the moment a user's locale carries
    /// the key, this returns it and the earcon stops being used.
    /// Resolves a template with format arguments, only when the user's own locale has it.
    func resolveForUserLocale(_ key: String, args: [CVarArg]) -> SpokenLine {
        let line = resolveForUserLocale(key)
        guard !line.text.isEmpty, !args.isEmpty else { return line }
        return SpokenLine(text: String(format: line.text, arguments: args), language: line.language)
    }

    func resolveForUserLocale(_ key: String) -> SpokenLine {
        // The sinks keep one resolver for the app's lifetime, so the choice is
        // read (and its bundle built) when a line is resolved: a language chosen
        // after launch changes the very next line.
        if let chosen = chosenVoiceLanguageProvider() {
            let name = VoiceLanguages.lprojName(for: chosen)
            if let bundle = Self.tableBundle(name, in: mainBundle) {
                resolvedLocalization = name
                return Self.line(key, in: bundle, table: tableName, language: name)
            }
            // A choice the bundle can't serve falls through to the user's locale,
            // which itself never falls back to English.
        }
        guard let localeBundle else { return SpokenLine(text: "", language: "") }
        return Self.line(key, in: localeBundle, table: tableName, language: localeLocalization ?? "")
    }

    private static func line(_ key: String, in bundle: Bundle, table: String, language: String) -> SpokenLine {
        let sentinel = "\u{0}missing"
        let format = bundle.localizedString(forKey: key, value: sentinel, table: table)
        guard format != sentinel, format != key, !format.isEmpty else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: format, language: language)
    }

    /// The ONE place the spoken localization is decided: the chosen voice
    /// language's `.lproj` when there is a choice and that bundle carries the
    /// VoiceTemplates table, else the app's own localization's bundle. Used for the
    /// TEXT, the language TAG, the TTS voice (through the tag) and the TTS warm-up,
    /// so they cannot disagree.
    ///
    /// A phone in Italian with voice set to English: `it.lproj` carries no
    /// `VoiceTemplates.strings`, so an un-routed main-bundle lookup would return
    /// English text tagged `it` — English read by an Italian voice. Here the chosen
    /// `en` bundle supplies both.
    static func spokenLocalization(chosen: String?,
                                   mainBundle: Bundle = .main) -> (bundle: Bundle, name: String) {
        // The chosen voice language first: its `.lproj` must also CARRY the
        // VoiceTemplates table — a bundle without it would resolve nothing (and a
        // main-bundle fallback would silently speak another language's text).
        if let chosen {
            let name = VoiceLanguages.lprojName(for: chosen)
            if let bundle = tableBundle(name, in: mainBundle) {
                return (bundle, name)
            }
            // A choice the bundle can't serve falls through to the app's own
            // localization below.
        }
        let name = appLocalization
        if let bundle = tableBundle(name, in: mainBundle) {
            return (bundle, name)
        }
        // The app's own localization carries no table (e.g. `it.lproj` ships
        // none): fall back to the bundle Foundation would use for the table, and
        // tag with THAT bundle's localization so text and tag agree.
        let fallbackName = mainBundle.developmentLocalization ?? "en"
        if let bundle = tableBundle(fallbackName, in: mainBundle) {
            return (bundle, fallbackName)
        }
        return (mainBundle, fallbackName)
    }

    /// The instance's view of the same decision, reading the live choice.
    func spokenLocalization() -> (bundle: Bundle, name: String) {
        Self.spokenLocalization(chosen: chosenVoiceLanguageProvider(), mainBundle: mainBundle)
    }

    /// The `.lproj` bundle for `name` in `mainBundle`, only when it carries the
    /// VoiceTemplates table (a `.lproj` without it resolves no template at all).
    private static func tableBundle(_ name: String, in mainBundle: Bundle) -> Bundle? {
        guard let path = mainBundle.path(forResource: name, ofType: "lproj"),
              let bundle = Bundle(path: path),
              bundle.path(forResource: "VoiceTemplates", ofType: "strings") != nil
        else { return nil }
        return bundle
    }

    /// The language tag the spoken lines will carry right now: the `name` half of
    /// `spokenLocalization(chosen:mainBundle:)`, for the TTS warm-up (the assembly
    /// has no resolver instance at that point).
    static func spokenLanguage(chosenVoiceLanguage: String? = OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage,
                               mainBundle: Bundle = .main) -> String {
        spokenLocalization(chosen: chosenVoiceLanguage, mainBundle: mainBundle).name
    }

    /// The template for `key` and the language it is written in: the spoken
    /// localization's bundle first, then — when that bundle's table does not carry
    /// the key (the non-English VoiceTemplates ship a subset) — the development
    /// localization (`en`), the same order Android's `resolveLocalized` follows.
    /// No step through `appLocalization` when a choice is set: a French phone with
    /// German voice must not hear French. The TAG follows whichever bundle supplied
    /// the text, so a fallback line is read aloud in the language it is actually
    /// written in, never by a voice of another language.
    private func resolvedTemplate(_ key: String) -> (format: String, language: String) {
        let primary = spokenLocalization()
        let primaryFormat = Self.format(key, in: primary.bundle, table: tableName)
        if !primaryFormat.isEmpty {
            return (primaryFormat, primary.name)
        }
        let development = mainBundle.developmentLocalization ?? "en"
        if development != primary.name,
           let bundle = Self.tableBundle(development, in: mainBundle) {
            let format = Self.format(key, in: bundle, table: tableName)
            if !format.isEmpty { return (format, development) }
        }
        return ("", "")
    }

    /// Resolve a template key with the given format arguments.
    /// - Parameters:
    ///   - key: The template key (e.g. "effects.set_speed")
    ///   - args: Positional format arguments interpolated into the template
    /// - Returns: The resolved line, or an empty line if the key is not found
    func resolve(_ key: String, _ args: CVarArg...) -> SpokenLine {
        let (format, language) = resolvedTemplate(key)
        guard !format.isEmpty else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: String(format: format, arguments: args), language: language)
    }

    /// Convenience: resolve a template without arguments.
    func resolve(_ key: String) -> SpokenLine {
        let (format, language) = resolvedTemplate(key)
        guard !format.isEmpty else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: format, language: language)
    }

    /// The `.lproj` candidates for an explicit language tag, in order: the full tag, then
    /// language-script (for a script-tagged language), then the bare language — the same
    /// narrowing `init` applies to the user's own locale (zh-Hant-TW → zh-Hant → zh). Drawn from
    /// the tag itself, never from the app's preferred localizations.
    static func localizationCandidates(for locale: Locale) -> [String] {
        let tag = locale.identifier.replacingOccurrences(of: "_", with: "-")
        let language = locale.language.languageCode?.identifier
        let script = locale.language.script?.identifier
        let scriptTag: String? = {
            guard let language, let script else { return nil }
            return "\(language)-\(script)"
        }()
        var names: [String] = []
        for name in [tag, scriptTag, language].compactMap({ $0 }) where !names.contains(name) {
            names.append(name)
        }
        return names
    }

    /// Resolves a template in an EXPLICIT language (e.g. the language a read-back was spoken in),
    /// against that language's own `.lproj` table only. Nil when that bundle is absent or its
    /// table has no entry for `key` — the caller decides what to do; this NEVER falls through to
    /// another language here (no silent English).
    func resolve(_ key: String, inLocalization name: String) -> SpokenLine? {
        guard let bundle = Self.tableBundle(name, in: mainBundle) else { return nil }
        let line = Self.line(key, in: bundle, table: tableName, language: name)
        return line.text.isEmpty ? nil : line
    }

    private static func format(_ key: String, in bundle: Bundle, table: String) -> String {
        let sentinel = "\u{0}missing"
        let format = bundle.localizedString(forKey: key, value: sentinel, table: table)
        guard format != sentinel, format != key, !format.isEmpty else { return "" }
        return format
    }

    /// The app's own localization — the language a spoken line falls back to
    /// when there is no chosen voice language (or the chosen bundle is absent).
    /// Decided in one place; the TTS warm-up uses `spokenLanguage(chosenVoiceLanguage:)`
    /// which consults this as its fallback.
    static var appLocalization: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    /// Wraps text that is not a template (an episode or podcast title): its
    /// language is the spoken localization's (the chosen voice language when set,
    /// else the app's own) — the same one the surrounding spoken lines use.
    func rawTextLine(_ text: String) -> SpokenLine {
        SpokenLine(text: text, language: spokenLocalization().name)
    }
}
