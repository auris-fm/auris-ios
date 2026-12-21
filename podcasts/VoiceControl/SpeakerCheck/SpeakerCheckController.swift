import Foundation

/// Orchestrates the same-speaker check during one grace period: it owns the
/// reference (SpeakerCheckReference's rules) and the engine, and answers one
/// decision per wake-negative follow-up.
///
/// The model is loaded when grace OPENS (not at the first follow-up), so the
/// one-time load stays out of the check. Every failure is an ERROR, and an
/// error PROCEEDS: a failed check must never cost the wearer a command.
final class SpeakerCheckController {
    private let engineProvider: () -> SpeakerEmbeddingEngine?
    /// The score of an utterance against the reference. The default is the
    /// engine's cosine similarity; tests inject their own.
    private let score: (SpeakerEmbeddingEngine?, [Float], [Float]) -> Float?
    /// One embedding over complete audio. The default is the engine's single
    /// pass; tests inject their own.
    private let embed: (SpeakerEmbeddingEngine?, [Float]) -> [Float]?

    private var engine: SpeakerEmbeddingEngine?
    private(set) var reference = SpeakerCheckReference()

    init(
        engineProvider: @escaping () -> SpeakerEmbeddingEngine?,
        score: @escaping (SpeakerEmbeddingEngine?, [Float], [Float]) -> Float? = { engine, reference, utterance in
            engine != nil ? SpeakerEmbeddingEngine.cosineSimilarity(reference, utterance) : nil
        },
        embed: @escaping (SpeakerEmbeddingEngine?, [Float]) -> [Float]? = { engine, audio in
            engine?.embedding(for: audio)
        }
    ) {
        self.engineProvider = engineProvider
        self.score = score
        self.embed = embed
    }

    /// Grace opened: load the model now, outside any check's critical path.
    /// A model that fails to load leaves the engine nil — every check is then
    /// an ERROR, which proceeds.
    func graceOpened() {
        engine = engineProvider()
    }

    /// Grace ended (timeout, route change, backgrounding, privacy closure):
    /// the reference is dropped and the engine released.
    func graceEnded() {
        reference.graceEnded()
        engine = nil
    }

    /// A wake-positive utterance closed. Outside grace it OPENS grace; during
    /// grace it replaces the reference. Under the same rules either way —
    /// enough speech freezes its embedding, a bare "Auris" makes it pending.
    func openerClosed(speechSeconds: Double, audio: [Float]) {
        let embedding = embed(engine, audio) ?? []
        reference.openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    /// A wake-positive utterance closed DURING grace: replaces the reference.
    func wakePositiveDuringGraceClosed(speechSeconds: Double, audio: [Float]) {
        reference.wakePositiveDuringGrace(speechSeconds: speechSeconds, audio: audio, embedding: embed(engine, audio) ?? [])
    }

    /// A wake-negative follow-up closed. Answers the decision; the caller drops
    /// the utterance on `.differentSpeaker` (before routing, without resetting
    /// the grace deadline) and proceeds on every other answer.
    func checkFollowUp(speechSeconds: Double, audio: [Float], threshold: Float) -> SpeakerCheckDecision {
        // Pending reference: accept unchecked, and append this follow-up's
        // audio; once the joined audio holds enough speech, ONE embedding over
        // the joined audio freezes the reference and the audio is released.
        if reference.isPending {
            var decision: SpeakerCheckDecision = .sameSpeaker
            reference.followUpAppendedWhilePending(speechSeconds: speechSeconds, audio: audio) { accepted in
                if accepted { decision = .sameSpeaker }
            }
            if reference.isReadyForJoinedEmbedding, let joined = reference.joinedAudioForEmbedding() {
                let embedding = embed(engine, joined) ?? []
                reference.freezeFromJoinedAudio(joined, embedding: embedding)
            }
            return decision
        }
        // Frozen reference: score against it. A missing score (engine failure,
        // nil embedding) is an ERROR, which proceeds.
        guard let referenceEmbedding = reference.frozenEmbedding,
              let utteranceEmbedding = embed(engine, audio),
              let value = score(engine, referenceEmbedding, utteranceEmbedding) else {
            return .error
        }
        return SpeakerCheckDecision.forScore(value, threshold: threshold, speechSeconds: speechSeconds)
    }

    var referenceIsPending: Bool { reference.isPending }
    var referenceIsFrozen: Bool { reference.isFrozen }
}
