import SwiftUI

/// The unsupported-language offer (onboarding spec): the app says in one line
/// that voice isn't supported in the phone's language, and offers to use voice
/// in one of the 8 supported languages. Choosing one writes the choice and
/// starts that language's download, once. This is the production caller of
/// `OnboardingVoiceLanguageStore.choose(_:)`.
@MainActor
final class VoiceLanguageOfferModel: ObservableObject {
    /// The languages this phone can run voice in (all eight on iOS 26+; below it, without the
    /// translating four).
    static func offerLanguages(canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> [String] {
        VoiceLanguages.supported(canTranslate: canTranslate)
    }

    /// The languages this phone can run voice in, as its offer lists them.
    var offerLanguages: [String] { Self.offerLanguages(canTranslate: canTranslate) }

    /// Native language names for the buttons ("English", "中文"…), so the offer
    /// reads in the language being offered, whatever the phone's own language.
    static func displayName(for languageCode: String) -> String {
        Locale(identifier: languageCode).localizedString(forLanguageCode: languageCode)
            ?? Locale.current.localizedString(forLanguageCode: languageCode)
            ?? languageCode
    }

    /// Localized in every UI language the app ships:
    /// the offer is shown to people whose phone language has no voice support,
    /// but the app UI may well be in their language.
    static var offerLine: String {
        NSLocalizedString("onboarding_voice_offer_line",
                          tableName: nil,
                          bundle: .main,
                          value: "Voice isn't supported in your language yet. You can use voice in one of these languages:",
                          comment: "Unsupported-language onboarding offer")
    }

    private let store: OnboardingVoiceLanguageStoring
    private let startDownload: (String) -> Void
    private let canTranslate: Bool
    private var downloadStarted = false
    @Published private(set) var showsOffer: Bool

    init(phoneLanguage: String = Locale.current.language.languageCode?.identifier ?? "",
         store: OnboardingVoiceLanguageStoring = OnboardingVoiceLanguageStore.shared,
         canTranslate: Bool = VoiceLanguages.platformCanTranslate,
         startDownload: @escaping (String) -> Void = { language in
             Task { @MainActor in OnboardingDownloadStatus.shared.startForChosenLanguage(language) }
         }) {
        self.store = store
        self.canTranslate = canTranslate
        self.startDownload = startDownload
        let chosen = store.chosenVoiceLanguage
        let phoneSupported = Self.offerLanguages(canTranslate: canTranslate).contains(phoneLanguage)
        self.showsOffer = (chosen == nil) && !phoneSupported
    }

    func choose(_ language: String) {
        guard !downloadStarted else { return }
        downloadStarted = true
        store.choose(language)
        showsOffer = false
        startDownload(language)
    }
}

struct VoiceLanguageOfferView: View {
    @EnvironmentObject var theme: Theme
    @ObservedObject var model: VoiceLanguageOfferModel

    var body: some View {
        if model.showsOffer {
            VStack(spacing: 12) {
                Text(VoiceLanguageOfferModel.offerLine)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(theme.primaryText02)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(nil)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                    ForEach(model.offerLanguages, id: \.self) { language in
                        Button(VoiceLanguageOfferModel.displayName(for: language)) {
                            model.choose(language)
                        }
                        .buttonStyle(RoundedButtonStyle(theme: theme))
                        .font(.system(size: 15, weight: .medium))
                    }
                }
            }
            .padding(.horizontal, 15)
        }
    }
}
