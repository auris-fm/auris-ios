import Foundation
import PocketCastsUtils

/// Orchestrates the same-speaker check during one grace period: it owns the
/// reference (`SpeakerCheckReference`'s rules) and the engine, and decides one
/// wake-negative follow-up.
///
/// Confinement: every method runs on ONE serial queue. The window hooks come
/// from the main thread and the checks come from the engine's processing
/// paths, so the controller hops them onto `queue` itself rather than trusting
/// its two callers to agree.
///
/// The model is loaded when grace OPENS (not at the first follow-up), so the
/// one-time load stays out of the check. Every failure is an ERROR, and an
/// error PROCEEDS: a failed check must never cost the wearer a command.
final class SpeakerCheckController {
    /// Answers an embedding over complete audio; nil when none could be taken.
    typealias Embedder = ([Float]) async -> [Float]?

    private let queue = DispatchQueue(label: "fm.auris.speaker-check")
    /// Loads the model. Called when grace opens and, if that load failed, again
    /// with the opener's audio instead of freezing a reference we cannot make.
    private let loadEngine: () async -> EmbeddingPass?
    private let embed: Embedder
    private let score: ([Float], [Float]) -> Float?
    private let queueKey = DispatchSpecificKey<Void>()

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
        queue.setSpecific(key: queueKey, value: ())
    }

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return try body() }
        return try queue.sync(execute: body)
    }

    /// The async form: every await inside happens INSIDE the serial queue, so
    /// the load and the embedding can never interleave with another mutation.
    private func syncAsync<T: Sendable>(_ body: @escaping @Sendable () async -> T) async -> T {
        guard DispatchQueue.getSpecific(key: queueKey) == nil else { return await body() }
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            queue.async { [box = ContinuationBox(continuation)] in
                Task {
                    let value = await body()
                    box.resume(value)
                }
            }
        }
    }

    /// Grace opened: load the model now, outside any check's critical path. A
    /// model that fails to load leaves the engine nil — every check is then an
    /// ERROR, which proceeds. A load still RUNNING is not a failure: the opener's
    /// embedding waits for it rather than launching a second one.
    func graceOpened() {
        Task { [weak self] in
            guard let self else { return }
            await self.load()
        }
    }

    /// One load at a time, whoever asks for it (grace opening, the opener's
    /// embedding, a follow-up after a failed load). Store and mutation both
    /// happen on the queue, so a concurrent caller can only ever observe a
    /// half-done load through that same queue.
    private func load() async {
        if let _ = engine { return }
        if loadTask == nil {
            loadTask = Task { [loadEngine] in await loadEngine() }
        }
        let loaded = await loadTask?.value
        loadTask = nil
        engine = loaded
        if loaded == nil {
            FileLog.shared.addMessage("[VoicePipeline] speaker check: model unavailable, checks will proceed")
        }
    }

    private var loadTask: Task<EmbeddingPass?, Never>?

    /// Grace ended (timeout, route change, backgrounding, privacy closure): the
    /// reference is dropped and the engine released.
    func graceEnded() {
        Task { [weak self] in
            self?.sync {
                self?.reference.graceEnded()
                self?.engine = nil
            }
        }
    }

    /// Answers the embedding of a closed wake-positive utterance and records it
    /// as the reference. The caller does not wait: the model load and the
    /// embedding contention never delay a turn.
    func openerClosed(speechSeconds: Double, audio: [Float]) {
        Task { [weak self] in
            guard let self else { return }
            let embedding = await self.syncAsync { await self.embedding(for: audio) }
            self.sync { self.reference.openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding) }
        }
    }

    /// A wake-positive utterance closed DURING grace: replaces the reference.
    func wakePositiveDuringGraceClosed(speechSeconds: Double, audio: [Float]) {
        Task { [weak self] in
            guard let self else { return }
            let embedding = await self.syncAsync { await self.embedding(for: audio) }
            self.sync { self.reference.wakePositiveDuringGrace(speechSeconds: speechSeconds, audio: audio, embedding: embedding) }
        }
    }

    /// Answers the decision for a closed wake-negative follow-up. The caller
    /// answers `.error` (which proceeds) if this does not return in time.
    ///
    /// Under 1.2 s of speech the utterance is not checked and costs no
    /// embedding. A reference that is pending (bare opener, or an opener whose
    /// embedding failed) takes the utterance's audio and speech time without a
    /// check, and freezes ONE embedding once the joined audio holds enough.
    func checkFollowUp(speechSeconds: Double, audio: [Float], threshold: Float) async -> SpeakerCheckDecision {
        await syncAsync { [weak self] in
            guard let self else { return .error }
            return await self.decide(speechSeconds: speechSeconds, audio: audio, threshold: threshold)
        }
    }

    private func decide(speechSeconds: Double, audio: [Float], threshold: Float) async -> SpeakerCheckDecision {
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

    /// One embedding pass over complete audio. A load that failed at grace open
    /// is retried here ONCE per utterance — the opener's own audio is the best
    /// moment for it — and a reference is never frozen on a nil result.
    private func embedding(for audio: [Float]) async -> [Float]? {
        if engine == nil {
            await syncAsync { await self.load() }
        }
        // A failed load is an ERROR, never a reason to skip the embedder: the
        // injected (and test) embedder answers without a model, and the real one
        // is handed its own engine through `SpeakerCheckEngineBox`.
        return await embed(audio)
    }

    var referenceIsPending: Bool { sync { reference.isPending } }
    var referenceIsFrozen: Bool { sync { reference.isFrozen } }
    var openerEmbeddingFailed: Bool { sync { reference.openerEmbeddingFailed } }
}

/// Lets a continuation be resumed from inside a task started on the serial
/// queue without capturing it twice.
private final class ContinuationBox<T: Sendable>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, Never>?
    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
    func resume(_ value: T) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
