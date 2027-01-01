import Foundation

/// The pending answer phrases (`voice-intents.md` > Multi-Turn and Confirmation): the utterances
/// that are an answer to a pending confirmation question, whatever language the user spoke.
///
/// The check runs on the ENGLISH routing text (`routerTranscript`), so one list covers every
/// supported language. Both apps use the table unchanged; a phrase is added in the spec, never on
/// one platform. Normalise the utterance and each entry the same way (lowercase, trim, remove
/// punctuation), then require a WHOLE-utterance exact match.
enum PendingAnswerPhrases {
    /// Affirmation.
    static let affirmation: Set<String> = ["yes", "yeah", "yep", "sure", "ok", "okay", "confirm", "go ahead", "do it"]
    /// Refusal.
    static let refusal: Set<String> = ["no", "nope", "don't", "do not"]
    /// Cancellation.
    static let cancellation: Set<String> = ["cancel", "stop", "never mind", "forget it", "start over"]

    private static let all: Set<String> = affirmation.union(refusal).union(cancellation)

    /// The table normalised the same way the utterance is, so `don't` matches `dont` and `don't.` alike.
    private static let normalized: Set<String> = Set(all.map(normalize))

    private static let punctuationAndSymbols = try! NSRegularExpression(pattern: "[\\p{P}\\p{S}]")
    private static let whitespaceRuns = try! NSRegularExpression(pattern: "\\s+")

    /// Lowercase, trim, and remove punctuation — applied identically to the utterance and to every
    /// table entry, so the comparison is a whole-utterance exact match on the normalised form.
    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        let range = NSRange(lowered.startIndex..., in: lowered)
        let withoutPunctuation = punctuationAndSymbols.stringByReplacingMatches(in: lowered, range: range, withTemplate: "")
        let range2 = NSRange(withoutPunctuation.startIndex..., in: withoutPunctuation)
        let collapsed = whitespaceRuns.stringByReplacingMatches(in: withoutPunctuation, range: range2, withTemplate: " ")
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when the whole (normalised) utterance is one of the pending answer phrases.
    static func isPendingAnswerPhrase(_ routerTranscript: String) -> Bool {
        normalized.contains(normalize(routerTranscript))
    }
}
