import Foundation
import PocketCastsUtils

/// Orchestrates the same-speaker check during one grace period: it owns the
/// reference (`SpeakerCheckReference`'s rules) and the model, and decides one
/// wake-negative follow-up.
///
/// An ACTOR is the confinement: the window hooks arrive on main, the checks
/// arrive on the engine's task, and every caller crosses the isolation
/// boundary by hopping onto it in arrival order. There is no lock, no queue and
/// no second place where the reference or the engine is touched.
///
/// The model is loaded when grace OPENS (not at the first follow-up), so the
/// one-time load stays out of the check. A load that has not finished by then
/// is waited for by the opener's embedding, never by a turn. Every failure is
/// an ERROR, and an error PROCEEDS: a failed check must never cost the wearer a
/// command.
actor SpeakerCheckController {
    /// Answers an embedding over complete audio; nil when none could be taken.
    typealias Embedder = ([Float]) async -> [Float]?

    /// Loads the model. Called when grace opens, and again at a wake-positive
    /// utterance if that load failed.
    private let loadEngine: () async -> EmbeddingPass?
    private let embed: Embedder
    private let score: ([Float], [Float]) -> Float?

    private var engine: EmbeddingPass?
    private var reference = SpeakerCheckReference()

    init(
        loadEngine: @escaping () async -> EmbeddingPass?,
        embed: @escaping Embedder = { audio in nil },
        score: @escaping ([Float], [Float]) -> Float? = SpeakerEmbeddingEngine.cosineSimilarity
    ) {
        self.loadEngine = loadEngine
        self.embed = embed
        self.score = score
    }

    /// Grace opened: load the model now, outside any check's critical path.
    /// A model that fails to load leaves the engine nil — every check is then an
    /// ERROR, which proceeds.
    func graceOpened() async {
        guard engine == nil else { return }
        let loaded = await loadEngine()
        guard engine == nil else { return }
        engine = loaded
        if loaded == nil {
            FileLog.shared.addMessage("[VoicePipeline] speaker check: model unavailable, checks will proceed")
        }
    }

    /// Grace ended (timeout, route change, backgrounding, privacy closure): the
    /// reference is dropped and the engine released.
    func graceEnded() {
        reference.graceEnded()
        engine = nil
    }

    /// A wake-positive utterance closed OUTSIDE grace: it is the opener, and its
    /// embedding becomes the reference. A nil embedding is never a reference.
    func openerClosed(speechSeconds: Double, audio: [Float]) async {
        let embedding = await embedding(for: audio)
        reference.openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    /// A wake-positive utterance closed DURING grace: replaces the reference
    /// under the same rules as an opener.
    func wakePositiveDuringGraceClosed(speechSeconds: Double, audio: [Float]) async {
        let embedding = await embedding(for: audio)
        reference.wakePositiveDuringGrace(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    /// Starts the decision for a closed wake-negative follow-up. The caller
    /// hands the task to `SpeakerCheckKickoff`, which reads it at ASR's
    /// completion and abandons it if it has not answered by then.
    ///
    /// Under 1.2 s of SPEECH the utterance is not checked and costs no
    /// embedding. A reference that is pending (bare opener, or an opener whose
    /// embedding failed) takes the utterance's audio and speech time unchecked
    /// and freezes ONE embedding once the joined audio holds enough.
    nonisolated func startCheck(
        speechSeconds: Double,
        audio: [Float],
        threshold: Float
    ) -> CheckTask {
        CheckTask(controller: self, speechSeconds: speechSeconds, audio: audio, threshold: threshold)
    }

    /// Answers the decision for one follow-up. Starts no load: the model belongs
    /// to the window, and a missing one is an error, not a reason to load inside
    /// a turn.
    func check(speechSeconds: Double, audio: [Float], threshold: Float) async -> SpeakerCheckDecision {
        // A check that runs past ASR's completion is cancelled by the caller; it
        // must then stop here rather than mutate the reference or start an
        // embedding nobody will read.
        if Task.isCancelled { return .error }
        if reference.isPending {
            reference.followUpAppendedWhilePending(speechSeconds: speechSeconds, audio: audio)
            guard reference.isReadyForJoinedEmbedding, let joined = reference.joinedAudioForEmbedding() else {
                return .sameSpeaker
            }
            reference.freezeFromJoinedAudio(embedding: await embedding(for: joined))
            // The follow-ups that fed the pending audio were accepted unchecked.
            return .sameSpeaker
        }
        guard speechSeconds >= SpeakerCheckDecision.minimumSpeechSeconds else { return .tooShort }
        guard let referenceEmbedding = reference.frozenEmbedding else { return .error }
        guard let utteranceEmbedding = await embedding(for: audio),
              let value = score(referenceEmbedding, utteranceEmbedding) else { return .error }
        return SpeakerCheckDecision.forScore(value, threshold: threshold, speechSeconds: speechSeconds)
    }

    /// One embedding pass over the loaded model. Nil means the pass failed,
    /// which is an error for the caller — never a reference.
    private func embedding(for audio: [Float]) async -> [Float]? {
        guard engine != nil else { return nil }
        // A cancelled check abandons its embedding; the embedder is the model's
        // own work, and the answer is no longer wanted.
        return await withTaskCancellationHandler {
            await embed(audio)
        } onCancel: {
            FileLog.shared.addMessage("[VoicePipeline] speaker check: embedding abandoned (cancelled)")
        }
    }

    // MARK: - Introspection (tests and the assembly)

    func referenceIsPending() -> Bool { reference.isPending }
    func referenceIsFrozen() -> Bool { reference.isFrozen }
    func openerEmbeddingFailed() -> Bool { reference.openerEmbeddingFailed }
}

/// The (possibly still running) check for one utterance. Its result is read at
/// ASR's completion WITHOUT waiting: a finished check answers, one still running
/// yields nil and the caller answers `.error` and cancels it.
final class CheckTask: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var result: SpeakerCheckDecision?
    private let task: Task<Void, Never>

    init(controller: SpeakerCheckController, speechSeconds: Double, audio: [Float], threshold: Float) {
        // Captured so the closure does not read `self` before every stored
        // property is set; the task itself starts after `init` returns.
        let box = Box()
        self.box = box
        task = Task { [box] in
            let value = await controller.check(
                speechSeconds: speechSeconds, audio: audio, threshold: threshold)
            let record = box
            record.finish(value)
        }
    }

    private let box: Box

    /// The answer, if there is one yet. Never waits.
    func peekResult() -> SpeakerCheckDecision? {
        box.result()
    }

    func cancel() {
        task.cancel()
    }
}

/// The shared state between the check's task and the reader that polls it.
final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: SpeakerCheckDecision?

    func finish(_ decision: SpeakerCheckDecision) {
        lock.lock(); self.decision = decision; lock.unlock()
    }

    func result() -> SpeakerCheckDecision? {
        lock.lock(); defer { lock.unlock() }
        return decision
    }
}
