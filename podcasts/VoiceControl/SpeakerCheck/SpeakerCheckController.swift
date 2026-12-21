import Foundation
import PocketCastsUtils

/// Orchestrates the same-speaker check during one grace period: it owns the
/// reference (`SpeakerCheckReference`'s rules) and the model, and decides one
/// wake-negative follow-up.
///
/// An ACTOR is the confinement: there is no lock, no queue, and no second place
/// where the reference or the model is touched.
///
/// An actor alone does not order the work. Every caller starts its own task, and
/// tasks reach an actor in no fixed order; inside the actor every `await` lets
/// another call run in between. So the controller keeps ONE chain: each
/// operation waits for the one before it, which is the order the events were
/// produced in. A window GENERATION closes the remaining hole — the model load
/// and an embedding pass are long waits, and anything that finishes under a
/// generation the window has since left is discarded: a load never outlives its
/// window, and an opener never writes a reference into a window that ended.
///
/// The model is loaded when grace OPENS (not at the first follow-up), so the
/// one-time load stays out of the check. The opener waits for that load; the
/// check never does. Every failure is an ERROR, and an error PROCEEDS: a failed
/// check must never cost the wearer a command.
actor SpeakerCheckController {
    /// Loads the model. Called when grace opens, and again at a wake-positive
    /// utterance if that load failed.
    private let loadEngine: @Sendable () async -> EmbeddingPass?

    private var engine: EmbeddingPass?
    private var reference = SpeakerCheckReference()
    /// Bumped whenever the window opens or closes; work that finishes under an
    /// older value belongs to a window that no longer exists.
    private var windowGeneration = 0
    /// The tail of the serial chain: the next operation awaits it.
    private var chainTail: Task<Void, Never>?
    /// The window's load. The opener waits for it — the check never does.
    private var loadTask: Task<Void, Never>?

    init(loadEngine: @escaping @Sendable () async -> EmbeddingPass?) {
        self.loadEngine = loadEngine
    }

    // MARK: - Window

    /// Grace opened: load the model now, outside any check's critical path.
    /// A model that fails to load leaves the engine nil — every check is then an
    /// ERROR, which proceeds.
    func graceOpened() async {
        await chainTail?.value
        windowGeneration += 1
        openWindow()
    }

    /// The window's state, applied in arrival order: the previous reference and
    /// model are gone, and the new window's load joins the chain.
    private func openWindow() {
        let generation = windowGeneration
        reference.graceEnded() // a new window never sees the previous reference
        engine = nil
        loadTask = enqueueUngated { [weak self] in
            await self?.load(generation: generation)
        }
    }

    /// Grace ended (timeout, route change, backgrounding, privacy closure): the
    /// reference is dropped and the model released. Anything still in flight
    /// under this window is discarded when it finishes.
    func graceEnded() async {
        await chainTail?.value
        windowGeneration += 1
        closeWindow()
    }

    private func closeWindow() {
        reference.graceEnded()
        engine = nil
        loadTask = nil
    }

    // MARK: - Opener

    /// A wake-positive utterance closed OUTSIDE grace: it is the opener, and its
    /// embedding becomes the reference. A nil embedding is never a reference.
    func openerClosed(speechSeconds: Double, audio: [Float]) async {
        await chainTail?.value
        let load = loadTask
        enqueueOpener(load: load, speechSeconds: speechSeconds, audio: audio)
    }

    /// Enqueues the opener's write. The window it belongs to is read when the
    /// operation RUNS, i.e. in the order the events arrived.
    private func enqueueOpener(load: Task<Void, Never>?, speechSeconds: Double, audio: [Float]) {
        _ = enqueueUngated { [weak self] in
            // The opener's embedding needs the model; the load it waits for is
            // the window's, started when the window opened.
            await load?.value
            await self?.recordOpener(speechSeconds: speechSeconds, audio: audio)
        }
    }

    /// A wake-positive utterance closed DURING grace: replaces the reference
    /// under the same rules as an opener.
    func wakePositiveDuringGraceClosed(speechSeconds: Double, audio: [Float]) async {
        await chainTail?.value
        // A re-opener needs the model too; when the window's load is already
        // running (or done) this is that same task.
        let load = loadTask ?? enqueueUngated { [weak self] in
            let generation = await self?.openWindowGeneration() ?? 0
            await self?.load(generation: generation)
        }
        enqueueOpener(load: load, speechSeconds: speechSeconds, audio: audio)
    }

    // MARK: - The check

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

    /// Answers the decision for one follow-up. A check joins the chain like any
    /// other operation — it decides on the state its event followed, not on a
    /// half-applied one — but it starts no load and never waits for one: the
    /// model belongs to the window, and a missing one is an error.
    func check(speechSeconds: Double, audio: [Float], threshold: Float) async -> SpeakerCheckDecision {
        await chainTail?.value
        // The window this check belongs to: its utterance was produced under it.
        let generation = windowGeneration
        // A check that runs past ASR's completion is cancelled by the caller; it
        // must then stop here rather than mutate the reference.
        if Task.isCancelled { return .error }
        // A cancellation that arrives while the check waits its turn leaves the
        // state alone: nothing of this utterance was applied yet.
        let task = enqueueGated(generation: generation) { [weak self] in
            if Task.isCancelled { return SpeakerCheckDecision.error }
            guard let self else { return SpeakerCheckDecision.error }
            return await self.decide(
                generation: generation, speechSeconds: speechSeconds, audio: audio, threshold: threshold)
        }
        // The chain's turn ends when the decision is made; a cancelled check
        // abandons the wait instead of holding the chain behind it.
        return await withTaskCancellationHandler {
            await task.value ?? .error
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Chain

    /// Appends one operation to the chain, returning a handle on its result: it
    /// starts only after everything enqueued before it has finished.
    ///
    /// The WINDOW operations join the chain without a generation check — they
    /// are the ones that change the window, so the value they would compare
    /// against is the one they themselves set.
    @discardableResult
    private func enqueueUngated<T: Sendable>(_ operation: @escaping @Sendable () async -> T) -> Task<T, Never> {
        let previous = chainTail
        let task = Task<T, Never> {
            await previous?.value
            return await operation()
        }
        chainTail = Task { _ = await task.value }
        return task
    }

    /// Appends an operation whose effect is a step in the chain.
    @discardableResult
    private func enqueueGated<T: Sendable>(
        generation: Int,
        _ operation: @escaping @Sendable () async -> T
    ) -> Task<T?, Never> {
        let previous = chainTail
        // The generation is read when the work RUNS and when it FINISHES, so it
        // is checked by the operations themselves (on the actor); this only
        // orders them.
        let task = Task<T?, Never> {
            await previous?.value
            return await operation()
        }
        chainTail = Task { _ = await task.value }
        return task
    }


    // MARK: - Operations

    /// The window a load started outside `graceOpened` belongs to.
    private func openWindowGeneration() -> Int { windowGeneration }

    /// Whether `generation` is still the open window.
    private func isOpen(_ generation: Int) -> Bool {
        generation == windowGeneration
    }

    /// Loads the model for `generation` — the window that asked for it. A load
    /// that starts and finishes under the same window is kept; anything else is
    /// discarded.
    private func load(generation: Int?) async {

        let generation = generation ?? windowGeneration
        guard generation == windowGeneration, engine == nil else { return }
        let loaded = await loadEngine()
        guard generation == windowGeneration, engine == nil else { return }
        engine = loaded
        if loaded == nil {
            FileLog.shared.addMessage("[VoicePipeline] speaker check: model unavailable, checks will proceed")
        }
    }

    private func recordOpener(speechSeconds: Double, audio: [Float]) async {
        // The window this opener writes into, read IN ORDER: an opener that
        // followed a close belongs to the window that is open when it runs.
        let generation = windowGeneration
        let embedding = await embedding(for: audio, generation: generation)
        guard generation == windowGeneration else { return }
        reference.openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    private func decide(
        generation: Int,
        speechSeconds: Double,
        audio: [Float],
        threshold: Float
    ) async -> SpeakerCheckDecision {
        guard generation == windowGeneration else { return .error }
        if reference.isPending {
            reference.followUpAppendedWhilePending(speechSeconds: speechSeconds, audio: audio)
            guard reference.isReadyForJoinedEmbedding, let joined = reference.joinedAudioForEmbedding() else {
                return .sameSpeaker
            }
            let embedding = await embedding(for: joined, generation: generation)
            // Reference work: a window that ended meanwhile keeps no reference.
            guard generation == windowGeneration else { return .sameSpeaker }
            reference.freezeFromJoinedAudio(embedding: embedding)
            // The follow-ups that fed the pending audio were accepted unchecked.
            return .sameSpeaker
        }
        guard speechSeconds >= SpeakerCheckDecision.minimumSpeechSeconds else { return .tooShort }
        guard let referenceEmbedding = reference.frozenEmbedding else { return .error }
        guard let utteranceEmbedding = await embedding(for: audio, generation: generation),
              generation == windowGeneration,
              let value = SpeakerEmbeddingEngine.score(reference: referenceEmbedding, utterance: utteranceEmbedding)
        else { return .error }
        return SpeakerCheckDecision.forScore(value, threshold: threshold, speechSeconds: speechSeconds)
    }

    /// One embedding pass over the loaded model. Nil means the pass failed,
    /// which is an error for the caller — never a reference.
    ///
    /// The pass itself is a synchronous framework call, so cancelling the
    /// waiting task cannot interrupt it; the result is dropped instead, by the
    /// generation check its caller makes.
    private func embedding(for audio: [Float], generation: Int) async -> [Float]? {
        guard generation == windowGeneration, let engine else { return nil }
        return engine.embedding(audio)
    }

    // MARK: - Introspection (tests and the assembly)

    /// Wait for the work already enqueued, so a reader sees its effect.
    func waitForPendingWork() async {
        await chainTail?.value
    }

    func referenceIsPending() -> Bool { reference.isPending }
    func referenceIsFrozen() -> Bool { reference.isFrozen }
    func openerEmbeddingFailed() -> Bool { reference.openerEmbeddingFailed }
}

/// The (possibly still running) check for one utterance. Its result is read at
/// ASR's completion WITHOUT waiting: a finished check answers, one still running
/// yields nil and the caller answers `.error` and cancels it.
final class CheckTask: @unchecked Sendable {
    private let task: Task<Void, Never>
    private let answer: Answer

    init(controller: SpeakerCheckController, speechSeconds: Double, audio: [Float], threshold: Float) {
        let answer = Answer()
        self.answer = answer
        task = Task { [weak controller] in
            guard let controller else {
                answer.record(.error)
                return
            }
            let decision = await controller.check(
                speechSeconds: speechSeconds, audio: audio, threshold: threshold)
            answer.record(decision)
        }
    }

    /// The answer, if there is one yet. Never waits.
    func peekResult() -> SpeakerCheckDecision? {
        answer.read()
    }

    func cancel() {
        task.cancel()
    }
}

/// The answer a `CheckTask` writes once and its reader polls without waiting.
private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: SpeakerCheckDecision?

    func record(_ decision: SpeakerCheckDecision) {
        lock.lock()
        self.decision = decision
        lock.unlock()
    }

    func read() -> SpeakerCheckDecision? {
        lock.lock()
        defer { lock.unlock() }
        return decision
    }
}
