/// A spoken line: the text and the language that localization actually wrote it
/// in, chosen together where the text is chosen. Carrying the language on the
/// line keeps the renderer from guessing it — a Chinese line on an en device
/// reaches TTS as zh, not as the device locale.
struct SpokenLine: Equatable {
    let text: String
    let language: String
    /// THE PENDING CONFIRMATION THIS LINE READS BACK, when the line is a read-back: the
    /// `pending_id` of the record it asks the listener to confirm. An interrupted read-back
    /// cancels THAT record and no other — the listener heard this question cut off. Nil for
    /// every other spoken line (a result line, an error line, an answer).
    let pendingId: String?

    init(text: String, language: String, pendingId: String? = nil) {
        self.text = text
        self.language = language
        self.pendingId = pendingId
    }

    var isEmpty: Bool { text.isEmpty }
}

enum VoiceResponse: Equatable {
    case silent
    case earcon(EarconId)
    case spoken(SpokenLine)
    case combined(earcon: EarconId, spoken: SpokenLine)

    /// The spoken line a response carries (if any) — a read-back names its pending record here.
    var spokenLine: SpokenLine? {
        switch self {
        case .spoken(let line): return line
        case .combined(_, let line): return line
        default: return nil
        }
    }
}
