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

    /// - Parameter localeBundle: injectable for tests; defaults to the bundle for
    ///   the current language, discovered explicitly so a missing translation can
    ///   be *detected* rather than silently falling back to the base language.
    /// When the user CHOSE a voice language (onboarding language offer; nil until then),
    /// spoken lines resolve in that language rather than the phone's own locale
    /// (onboarding spec: a phone in Italian with voice set to English hears the English
    /// line). Injectable for tests; production reads the onboarding choice store.
    private let chosenVoiceLanguageProvider: () -> String?

    init(mainBundle: Bundle = .main, localeBundle: Bundle? = nil, locale: Locale = .current,
         chosenVoiceLanguageProvider: @escaping () -> String? = { OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage }) {
        self.mainBundle = mainBundle
        self.chosenVoiceLanguageProvider = chosenVoiceLanguageProvider
        // A chosen voice language wins over the user's own locale: a phone in Italian
        // with voice set to English hears the English line (onboarding spec ruling).
        // `localeBundle` stays the seam for the no-choice case.
        if let localeBundle {
            self.localeBundle = localeBundle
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
            self.localeBundle = match?.1
        }
    }

    private static func line(_ key: String, in bundle: Bundle, table: String) -> String {
        let sentinel = "\u{0}missing"
        let format = bundle.localizedString(forKey: key, value: sentinel, table: table)
        guard format != sentinel, format != key, !format.isEmpty else { return "" }
        return format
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
    func resolveForUserLocale(_ key: String) -> String {
        // The sinks keep one resolver for the app's lifetime, so the choice is
        // read (and its bundle built) when a line is resolved: a language chosen
        // after launch changes the very next line.
        if let chosen = chosenVoiceLanguageProvider() {
            let name = OnboardingConversationStrings.lprojName(for: chosen)
            if let path = mainBundle.path(forResource: name, ofType: "lproj"),
               let bundle = Bundle(path: path) {
                resolvedLocalization = name
                return Self.line(key, in: bundle, table: tableName)
            }
            // A choice the bundle can't serve falls through to the user's locale,
            // which itself never falls back to English (PR #19 review).
        }
        guard let localeBundle else { return "" }
        return Self.line(key, in: localeBundle, table: tableName)
    }

    /// Resolve a template key with the given format arguments.
    /// - Parameters:
    ///   - key: The template key (e.g. "effects.set_speed")
    ///   - args: Positional format arguments interpolated into the template
    /// - Returns: The resolved string, or "" if the key is not found
    func resolve(_ key: String, _ args: CVarArg...) -> String {
        let format = NSLocalizedString(key, tableName: tableName, bundle: .main, value: "", comment: "")
        guard !format.isEmpty, format != key else { return "" }
        return String(format: format, arguments: args)
    }

    /// Convenience: resolve a template without arguments.
    func resolve(_ key: String) -> String {
        let format = NSLocalizedString(key, tableName: tableName, bundle: .main, value: "", comment: "")
        guard !format.isEmpty, format != key else { return "" }
        return format
    }
}
