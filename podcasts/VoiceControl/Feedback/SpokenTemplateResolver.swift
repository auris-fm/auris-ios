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
            if localeBundle.bundleURL.pathExtension == "lproj" {
                self.resolvedLocalization = localeBundle.bundleURL.deletingPathExtension().lastPathComponent
            } else {
                self.resolvedLocalization = nil
            }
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
    func resolveForUserLocale(_ key: String) -> SpokenLine {
        // The sinks keep one resolver for the app's lifetime, so the choice is
        // read (and its bundle built) when a line is resolved: a language chosen
        // after launch changes the very next line.
        if let chosen = chosenVoiceLanguageProvider() {
            let name = VoiceLanguages.lprojName(for: chosen)
            if let path = mainBundle.path(forResource: name, ofType: "lproj"),
               let bundle = Bundle(path: path) {
                resolvedLocalization = name
                return Self.line(key, in: bundle, table: tableName, language: name)
            }
            // A choice the bundle can't serve falls through to the user's locale,
            // which itself never falls back to English.
        }
        guard let localeBundle else { return SpokenLine(text: "", language: "") }
        return Self.line(key, in: localeBundle, table: tableName, language: resolvedLocalization ?? "")
    }

    private static func line(_ key: String, in bundle: Bundle, table: String, language: String) -> SpokenLine {
        let sentinel = "\u{0}missing"
        let format = bundle.localizedString(forKey: key, value: sentinel, table: table)
        guard format != sentinel, format != key, !format.isEmpty else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: format, language: language)
    }

    /// Resolve a template key with the given format arguments.
    /// - Parameters:
    ///   - key: The template key (e.g. "effects.set_speed")
    ///   - args: Positional format arguments interpolated into the template
    /// - Returns: The resolved line, or an empty line if the key is not found
    func resolve(_ key: String, _ args: CVarArg...) -> SpokenLine {
        let format = NSLocalizedString(key, tableName: tableName, bundle: .main, value: "", comment: "")
        guard !format.isEmpty, format != key else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: String(format: format, arguments: args), language: currentLocalization)
    }

    /// Convenience: resolve a template without arguments.
    func resolve(_ key: String) -> SpokenLine {
        let format = NSLocalizedString(key, tableName: tableName, bundle: .main, value: "", comment: "")
        guard !format.isEmpty, format != key else { return SpokenLine(text: "", language: "") }
        return SpokenLine(text: format, language: currentLocalization)
    }

    /// The localization the main-bundle table lookup actually uses — the same
    /// choice `NSLocalizedString` above makes — so the tag always names the
    /// language of the text it travels with.
    private var currentLocalization: String { Self.appLocalization }

    /// The app's own localization — the language every spoken line is written
    /// in. The one place this is decided; warm-up and tagging share it.
    static var appLocalization: String {
        Bundle.main.preferredLocalizations.first ?? "en"
    }

    /// Wraps text that is not a template (an episode or podcast title): its
    /// language is the app's own localization, the language the surrounding
    /// spoken lines use.
    func rawTextLine(_ text: String) -> SpokenLine {
        SpokenLine(text: text, language: currentLocalization)
    }
}
