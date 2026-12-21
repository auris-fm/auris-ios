import Foundation

/// The same-speaker check during one grace period
/// (recognition-pipeline.md "Same-speaker check during grace").
///
/// Auris acts only on speech from the person who opened grace. Each wake-negative
/// follow-up with at least 1.2 seconds of speech is compared with the opener's
/// voice; a different speaker is dropped BEFORE routing. The reference lives in
/// memory for one grace period only: no enrolment, nothing stored, nothing on disk.
enum SpeakerCheckDecision: Equatable {
    /// Score at or above the threshold — the utterance proceeds.
    case sameSpeaker
    /// Below the threshold — dropped silently, before routing; the grace deadline
    /// is NOT reset.
    case differentSpeaker
    /// Under 1.2 seconds of speech — not checked; proceeds.
    case tooShort
    /// Engine failure, or a check still running when ASR completed — proceeds as
    /// if the check did not exist.
    case error

    /// Minimum SPEECH for a check to be worth its errors (spec: at 1 second too
    /// many strangers pass).
    static let minimumSpeechSeconds: Double = 1.2

    var resetsGraceDeadline: Bool {
        switch self {
        case .sameSpeaker, .tooShort, .error: return true
        case .differentSpeaker: return false
        }
    }

    static func forScore(_ score: Float, threshold: Float, speechSeconds: Double) -> SpeakerCheckDecision {
        guard speechSeconds >= minimumSpeechSeconds else { return .tooShort }
        return score >= threshold ? .sameSpeaker : .differentSpeaker
    }
}

/// The opener's voice for one grace period. In memory only; dropped when grace
/// ends for any reason and on privacy closure.
///
/// Three states:
/// - **Pending** — the opener was a bare "Auris" (under 1.2 s of speech).
///   Follow-ups are accepted WITHOUT a check and their audio and speech time
///   are appended, until the joined audio holds 1.2 seconds of speech; the
///   reference is then ONE embedding over the joined audio (more audio in one
///   pass beats averaging short embeddings) and the joined audio is released.
/// - **Frozen** — one embedding; accepted follow-ups never change it, so a
///   stranger who passes once does not pull it toward their voice.
/// - Empty — before an opener, or after grace ended.
struct SpeakerCheckReference {
    private enum Contents {
        case pending(audio: [[Float]], speechSeconds: Double)
        case frozen(embedding: [Float])
        case empty
    }

    private var contents: Contents = .empty
    /// The pending opener's audio never yielded an embedding. The reference
    /// stays unusable (every check answers `.error`, which proceeds) until a
    /// wake-positive utterance replaces it or grace ends — it must never look
    /// "frozen" with an embedding that came from nothing.
    private(set) var openerEmbeddingFailed = false

    /// A wake-positive utterance opened (or re-opened) grace. Enough SPEECH
    /// freezes its embedding as the reference; a bare "Auris" starts pending.
    /// `embedding` is nil when it could not be taken, which is not a reference.
    mutating func openerOpened(speechSeconds: Double, audio: [Float], embedding: [Float]?) {
        openerEmbeddingFailed = false
        if speechSeconds >= SpeakerCheckDecision.minimumSpeechSeconds {
            if let embedding {
                contents = .frozen(embedding: embedding)
            } else {
                contents = .empty
                openerEmbeddingFailed = true
            }
        } else {
            contents = .pending(audio: [audio], speechSeconds: speechSeconds)
        }
    }

    /// A wake-positive utterance during grace replaces the reference under the
    /// same rules as an opener.
    mutating func wakePositiveDuringGrace(speechSeconds: Double, audio: [Float], embedding: [Float]?) {
        openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    /// A follow-up arrived while the reference is pending: it is accepted
    /// WITHOUT a check, and its audio and speech time join the pending ones.
    mutating func followUpAppendedWhilePending(speechSeconds: Double, audio: [Float]) {
        guard case .pending(let existingAudio, let seconds) = contents else { return }
        contents = .pending(audio: existingAudio + [audio], speechSeconds: seconds + speechSeconds)
    }

    /// The speech time held for the pending reference (the opener's plus every
    /// appended follow-up's), nil when not pending. Exposed for the rules' tests.
    var joinedSpeechSeconds: Double? {
        guard case .pending(_, let seconds) = contents else { return nil }
        return seconds
    }

    /// True when the joined pending audio holds enough speech to embed.
    var isReadyForJoinedEmbedding: Bool {
        guard case .pending(_, let seconds) = contents else { return false }
        return seconds >= SpeakerCheckDecision.minimumSpeechSeconds
    }

    /// The joined pending audio, for ONE embedding pass over all of it.
    func joinedAudioForEmbedding() -> [Float]? {
        guard case .pending(let audio, _) = contents, isReadyForJoinedEmbedding else { return nil }
        return audio.flatMap { $0 }
    }

    /// Freeze the reference from the joined audio's embedding, releasing the
    /// audio: the pending phase is over. Nil (the pass failed) leaves the
    /// reference unusable rather than frozen on nothing.
    mutating func freezeFromJoinedAudio(embedding: [Float]?) {
        if let embedding {
            contents = .frozen(embedding: embedding)
        } else {
            contents = .empty
            openerEmbeddingFailed = true
        }
    }

    var isPending: Bool {
        if case .pending = contents { return true }
        return false
    }

    var isFrozen: Bool {
        if case .frozen = contents { return true }
        return false
    }

    var frozenEmbedding: [Float]? {
        if case .frozen(let embedding) = contents { return embedding }
        return nil
    }

    /// Grace ended (timeout, route change, backgrounding, privacy closure) —
    /// the reference is dropped and its memory released.
    mutating func graceEnded() {
        contents = .empty
        openerEmbeddingFailed = false
    }
}
