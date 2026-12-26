/// A spoken line: the text and the language that localization actually wrote it
/// in, chosen together where the text is chosen. Carrying the language on the
/// line keeps the renderer from guessing it — a Chinese line on an en device
/// reaches TTS as zh, not as the device locale.
struct SpokenLine: Equatable {
    let text: String
    let language: String

    var isEmpty: Bool { text.isEmpty }
}

enum VoiceResponse: Equatable {
    case silent
    case earcon(EarconId)
    case spoken(SpokenLine)
    case combined(earcon: EarconId, spoken: SpokenLine)
}
