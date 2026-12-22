import Foundation
import PocketCastsUtils

/// Orchestrates the same-speaker check during one grace period: it owns the
/// reference (`SpeakerCheckReference`'s rules) and the model, and decides one
/// wake-negative follow-up.
///
/// ORDER. An actor confines the state, but it does not order the calls: every
/// `await` inside it lets another caller in, and two tasks that reach it at the
/// same moment run in whatever order the scheduler picks. The order that matters
/// here is the order the events were PRODUCED in — a window opening, an opener
/// closing, a follow-up's check — which is known only at the source, and by the
/// time a `Task` has been created for it, it is lost. So every producer hands
/// its event to `submit`, which is synchronous and takes a place in the FIFO
/// before it returns; ONE consumer then applies the events in that order.
///
/// A window GENERATION closes the remaining hole. The model load and a model
/// pass are long waits, and the work they are part of may have been overtaken by
/// the window closing: anything that finishes under a generation the window has
/// since left is discarded, so a load never outlives its window and an opener
/// never writes a reference into a window that ended.
///
/// The model is loaded when grace OPENS, so the one-time load is not in the
/// first check's way, and the opener that follows it waits for the load as it
/// applies. A check is queued behind whatever the events before it still have
/// to do, INCLUDING that load: a check that cannot answer before ASR's
/// completion is cancelled by the caller and answers `.error` — a missing or
/// late answer always PROCEEDS, because a failed check must never cost the
/// wearer a command.
actor SpeakerCheckController {
    /// One event, in the order its producer saw it.
    enum Event: Sendable {
        case windowOpened
        case windowClosed
        case openerClosed(speechSeconds: Double, audio: [Float])
        case check(speechSeconds: Double, audio: [Float], threshold: Float, answer: Answer)
    }

    /// Loads the model. Called when grace opens, and again at a wake-positive
    /// utterance if that load failed.
    private let loadEngine: @Sendable () async -> EmbeddingPass?

    private var engine: EmbeddingPass?
    private var reference = SpeakerCheckReference()
    /// Bumped whenever the window opens or closes; work that finishes under an
    /// older value belongs to a window that no longer exists.
    private var windowGeneration = 0
    /// The window's load. The opener waits for it; a check is queued behind it.
    private var loadTask: Task<Void, Never>?

    private let events: AsyncStream<Event>
    private let submissions: AsyncStream<Event>.Continuation
    private let progress = Progress()

    init(loadEngine: @escaping @Sendable () async -> EmbeddingPass?) {
        self.loadEngine = loadEngine
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        events = stream
        submissions = continuation
        Task { [weak self] in
            guard let self else { return }
            for await event in events {
                await apply(event)
            }
        }
    }

    // MARK: - Producers

    /// Takes a place in the queue NOW, and returns: a producer that is about to
    /// vanish (an event callback, a cancelled task) has still ordered its event
    /// against the ones around it.
    nonisolated func submit(_ event: Event) {
        progress.didSubmit()
        submissions.yield(event)
    }

    /// Grace opened: load the model now, outside any check's critical path.
    nonisolated func graceOpened() {
        submit(.windowOpened)
    }

    /// Grace ended (timeout, route change, backgrounding, privacy closure): the
    /// reference is dropped and the model released. Anything still in flight
    /// under this window is discarded when it finishes.
    nonisolated func graceEnded() {
        submit(.windowClosed)
    }

    /// A wake-positive utterance closed: its embedding becomes the reference,
    /// and outside grace it opens the period.
    nonisolated func openerClosed(speechSeconds: Double, audio: [Float]) {
        submit(.openerClosed(speechSeconds: speechSeconds, audio: audio))
    }

    /// Starts the decision for a closed wake-negative follow-up. The caller
    /// hands the task to `SpeakerCheckKickoff`, which reads it at ASR's
    /// completion and abandons it if it has not answered by then.
    nonisolated func startCheck(speechSeconds: Double, audio: [Float], threshold: Float) -> CheckTask {
        CheckTask(controller: self, speechSeconds: speechSeconds, audio: audio, threshold: threshold)
    }

    // MARK: - The consumer

    private func apply(_ event: Event) async {
        defer { progress.didFinish() }
        switch event {
        case .windowOpened:
            openWindow()
        case .windowClosed:
            closeWindow()
        case .openerClosed(let speechSeconds, let audio):
            await recordOpener(speechSeconds: speechSeconds, audio: audio)
        case .check(let speechSeconds, let audio, let threshold, let answer):
            // A cancelled check answers nothing: it is dropped where it stands,
            // so the reference and the model see none of it.
            if answer.isDiscarded {
                answer.record(.error)
                return
            }
            answer.record(await decide(speechSeconds: speechSeconds, audio: audio, threshold: threshold))
        }
    }

    // MARK: - Window

    /// The new window's state: the previous reference and model are gone, and
    /// the new window's load follows the event it was opened by.
    private func openWindow() {
        windowGeneration += 1
        let generation = windowGeneration
        reference.graceEnded() // a new window never sees the previous reference
        engine = nil
        loadTask = startLoad(generation: generation)
    }

    private func closeWindow() {
        windowGeneration += 1
        reference.graceEnded()
        engine = nil
        loadTask = nil
    }

    /// The window's load: it starts now, and its result is kept only if the
    /// window it belongs to is still open when it finishes.
    private func startLoad(generation: Int) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await load(generation: generation)
        }
    }

    /// Loads the model for `generation` — the window that asked for it. A load
    /// that starts and finishes under the same window is kept; anything else is
    /// discarded.
    private func load(generation: Int) async {
        guard generation == windowGeneration, engine == nil else { return }
        let loaded = await loadEngine()
        guard generation == windowGeneration, engine == nil else { return }
        engine = loaded
        if loaded == nil {
            FileLog.shared.addMessage("[VoicePipeline] speaker check: model unavailable, checks will proceed")
        }
    }

    // MARK: - Opener

    /// The opener's embedding needs the model; the load it waits for started
    /// when the window opened, and it is awaited HERE, after the opener has
    /// already taken its place in the order.
    private func recordOpener(speechSeconds: Double, audio: [Float]) async {
        let generation = windowGeneration
        var load = loadTask
        if load == nil {
            // No load under this window (a re-opener needs one too). It belongs
            // to the window the opener arrived in.
            load = startLoad(generation: generation)
            loadTask = load
        }
        await load?.value
        let embedding = await embedding(for: audio, generation: generation)
        guard generation == windowGeneration else { return }
        reference.openerOpened(speechSeconds: speechSeconds, audio: audio, embedding: embedding)
    }

    // MARK: - The check

    /// Applies one follow-up, in its place in the order. Under 1.2 s of SPEECH
    /// the utterance is not checked and costs no embedding. A reference that is
    /// pending (bare opener, or an opener whose embedding failed) takes the
    /// utterance's audio and speech time unchecked and freezes ONE embedding
    /// once the joined audio holds enough.
    private func decide(speechSeconds: Double, audio: [Float], threshold: Float) async -> SpeakerCheckDecision {
        let generation = windowGeneration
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

    /// How many events are still waiting to be applied. Nothing about the queue
    /// blocks or waits for them; a caller that needs the work it submitted to
    /// have taken effect re-reads this until it is zero.
    func pendingEventCount() -> Int { progress.inFlight }

    func referenceIsPending() -> Bool { reference.isPending }
    func referenceIsFrozen() -> Bool { reference.isFrozen }
    func openerEmbeddingFailed() -> Bool { reference.openerEmbeddingFailed }
}

/// How far the queue has got: how many events took a place and how many have
/// been applied. That lets a reader tell whether work is still in flight without
/// any other synchronisation between it and the queue.
private final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var submittedCount = 0
    private var appliedCount = 0

    var inFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return submittedCount - appliedCount
    }

    func didSubmit() {
        lock.lock()
        submittedCount += 1
        lock.unlock()
    }

    /// Applied, or dropped where it stood: either way it is no longer work.
    func didFinish() {
        lock.lock()
        appliedCount += 1
        lock.unlock()
    }
}

/// The (possibly still running) check for one utterance. Its result is read at
/// ASR's completion WITHOUT waiting: a finished check answers, one still running
/// yields nil and the caller answers `.error` and cancels it.
final class CheckTask: @unchecked Sendable {
    private let answer: Answer

    init(controller: SpeakerCheckController, speechSeconds: Double, audio: [Float], threshold: Float) {
        let answer = Answer()
        // From here to `submit` there is no suspension, so the check cannot be
        // cancelled out from under its own place in the queue.
        answer.expect()
        self.answer = answer
        controller.submit(.check(
            speechSeconds: speechSeconds, audio: audio, threshold: threshold, answer: answer))
    }

    /// The answer, if there is one yet. Never waits.
    func peekResult() -> SpeakerCheckDecision? {
        answer.read()
    }

    /// Drops the check's answer: the consumer discards the event when it reaches
    /// it, so a cancelled check that has not started applies nothing.
    func cancel() {
        answer.discard()
    }
}

/// The answer one check writes once, and its reader reads without waiting. It
/// starts out discarded, so an answer that is never read is never carried: a
/// cancelled check is decided before its turn and applies nothing.
final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State = .discarded

    private enum State {
        case pending
        case answered(SpeakerCheckDecision)
        case discarded
    }

    func record(_ decision: SpeakerCheckDecision) {
        lock.lock()
        guard case .pending = state else {
            lock.unlock()
            return
        }
        state = .answered(decision)
        lock.unlock()
    }

    /// A check's place in the order, taken by the caller that is about to read
    /// its answer: from here on the event may be applied.
    func expect() {
        lock.lock()
        if case .discarded = state { state = .pending }
        lock.unlock()
    }

    func discard() {
        lock.lock()
        state = .discarded
        lock.unlock()
    }

    var isDiscarded: Bool {
        lock.lock()
        defer { lock.unlock() }
        if case .discarded = state {
            return true
        }
        return false
    }

    func read() -> SpeakerCheckDecision? {
        lock.lock()
        defer { lock.unlock() }
        if case .answered(let decision) = state {
            return decision
        }
        return nil
    }
}
