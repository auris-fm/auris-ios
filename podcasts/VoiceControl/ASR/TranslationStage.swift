import Foundation

/// Converts a native-language transcript to English when the source language is not
/// English and the ASR backend did not already translate.
///
/// The sole implementation is `AppleTranslationTranslator` (Apple Translation framework).
protocol TranslationStage {
    /// Whether the model for a source language is installed RIGHT NOW. Answers
    /// from state the platform already knows; it never downloads and never
    /// blocks on one.
    func isReady(sourceLanguage: String) async -> Bool

    /// Kicks off a model download for a source language WITHOUT awaiting it.
    /// The current utterance is already dropped by the time this runs; the
    /// download serves a future one.
    func startDownload(sourceLanguage: String)

    /// Translate UTF-8 text from `sourceLanguage` to English.
    func translate(text: String, sourceLanguage: String) async -> String
}
