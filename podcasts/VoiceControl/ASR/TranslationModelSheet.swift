import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// Asks Apple to install the translation model a voice session needs on a phone whose speech is
/// not English (`zh`, `ja`, `ko`, `yue`). Apple downloads its translation models only through its
/// own sheet, shown by a SwiftUI `translationTask` host — the app cannot download one itself
/// (`AppleTranslationTranslator.startDownload` is a no-op). The sheet appears right after
/// onboarding step 2 (only when the microphone was granted); if it is dismissed, Settings →
/// Voice Control's "Needs <language> translation" row opens it again.
///
/// Changing `request` (a fresh id per ask) is what re-runs the task and re-presents the sheet.
@available(iOS 18.0, *)
struct TranslationModelSheetHost: View {
    let languageCode: String
    let request: UUID
    /// The task finished (the sheet was confirmed, cancelled, or the model was already there).
    let onFinished: () -> Void

    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .onAppear(perform: makeConfiguration)
            .onChange(of: request) { _, _ in makeConfiguration() }
            .translationTask(configuration) { session in
                // `prepareTranslation` is what shows Apple's download sheet for a language pair
                // that is not installed yet; it returns at once when the model is already there.
                _ = try? await session.prepareTranslation()
                await MainActor.run { onFinished() }
            }
    }

    private func makeConfiguration() {
        let source = Locale.Language(identifier: languageCode.lowercased() == "yue" ? "zh" : languageCode)
        configuration = TranslationSession.Configuration(
            source: source,
            target: Locale.Language(identifier: "en")
        )
    }
}
