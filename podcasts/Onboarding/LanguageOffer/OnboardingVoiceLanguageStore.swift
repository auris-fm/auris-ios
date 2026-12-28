import Foundation

/// The store for the voice language a user chose on a phone whose own language has no
/// voice support. Injectable override for tests; UserDefaults-backed in the app.
protocol OnboardingVoiceLanguageStoring {
    var chosenVoiceLanguage: String? { get }
    func choose(_ language: String)
}

final class OnboardingVoiceLanguageStore: OnboardingVoiceLanguageStoring {
    static let shared = OnboardingVoiceLanguageStore()
    static let defaultsKey = "onboarding.chosenVoiceLanguage"

    private let defaults: UserDefaults

    /// Inject a `UserDefaults` suite for tests; production reads the standard suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var chosenVoiceLanguage: String? {
        defaults.string(forKey: Self.defaultsKey)
    }

    func choose(_ language: String) {
        defaults.set(language, forKey: Self.defaultsKey)
    }
}
