import XCTest
@testable import podcasts

/// The controller wires the reference rules to the engine. Tests inject the
/// model loader, the embedding and the score, so the rules are pinned without
/// the model — and with the REAL order of events: the model exists only after
/// `graceOpened()`'s load returns, never before.
final class SpeakerCheckControllerTests: XCTestCase {
    private func samples(_ seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(16_000 * seconds))
    }

    /// A stand-in model: 320 values per second of audio, so two utterances of
    /// different length still produce embeddings of equal length.
    private func embedding(_ audio: [Float]) -> [Float]? {
        [Float](repeating: 0.1, count: max(1, audio.count / 50))
    }

    // MARK: - Model lifecycle

    func test_withNoModel_everyFollowUpIsAnError_andProceeds() async {
        // A failed model load is an ERROR: the utterance proceeds — a failed
        // check must not cost the wearer a command.
        let controller = SpeakerCheckController(loadEngine: { nil })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error)
    }

    func test_theModelIsLoadedWhenGraceOpens_soTheOpenerIsAlreadyEmbeddable() async {
        // REGRESSION (review 216a4287): the opener's embedding used to be taken
        // before the model load had finished, so it froze on an empty embedding
        // and NO follow-up could ever be dropped. The loader here behaves like
        // the real one — the engine does not exist until the load returns, which
        // happens inside `graceOpened()`.
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(
            loadEngine: { await model.load() },
            embed: model.embed,
            score: { _, _ in 0.05 })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .differentSpeaker, "with a real load order the check still runs and drops")
    }

    func test_anOpenerWhoseEmbeddingFails_isNotFrozenOnNothing() async {
        // A nil embedding is an error state, never a reference: a frozen
        // reference made of nothing would silently turn every check into a
        // cosine-length mismatch.
        let controller = SpeakerCheckController(loadEngine: { nil }, embed: { _ in nil })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let failed = await controller.openerEmbeddingFailed()
        XCTAssertTrue(failed)
        let frozen = await controller.referenceIsFrozen()
        XCTAssertFalse(frozen, "an empty embedding never becomes the reference")
        let decision = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "unusable reference → error → proceeds")
    }

    func test_theModelIsLoadedOnce_perWindow_andReleasedWithIt() async {
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(loadEngine: { await model.load() }, embed: model.embed)
        await controller.graceOpened()
        await controller.graceOpened()
        let loads = await model.loadCount
        XCTAssertEqual(loads, 1, "a second open of the same window does not reload")
        await controller.graceEnded()
        await controller.graceOpened()
        let afterEnd = await model.loadCount
        XCTAssertEqual(afterEnd, 2, "a new window loads again")
    }

    // MARK: - Decision rules

    func test_aFrozenReference_scoresTheFollowUpAgainstIt() async {
        let model = FakeModel.ready()
        let scoredAgainst = ScoredReference()
        let controller = SpeakerCheckController(
            loadEngine: { await model.load() },
            embed: model.embed,
            score: { reference, _ in
                scoredAgainst.last = reference
                return 0.5
            })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let same = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        let below = await controller.check(speechSeconds: 2.0, audio: samples(1.5), threshold: 0.6)
        XCTAssertEqual(same, .sameSpeaker)
        XCTAssertEqual(below, .differentSpeaker)
        XCTAssertEqual(scoredAgainst.last?.count, 640, "the reference is the opener's embedding")
    }

    func test_aShortFollowUp_isTooShort_andCostsNoEmbedding() async {
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(loadEngine: { await model.load() }, embed: model.embed)
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let openerEmbeddings = await model.embeddingCount
        let decision = await controller.check(speechSeconds: 1.0, audio: samples(1.0), threshold: 0.3)
        let afterShort = await model.embeddingCount
        XCTAssertEqual(decision, .tooShort)
        XCTAssertEqual(afterShort, openerEmbeddings, "a too-short follow-up is not embedded")
    }

    func test_aPendingReference_acceptsFollowUps_andFreezesFromTheJoinedAudio() async {
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(
            loadEngine: { await model.load() },
            embed: model.embed,
            score: { _, _ in 0.9 })
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 0.6, audio: samples(0.6))
        let first = await controller.check(speechSeconds: 0.8, audio: samples(0.8), threshold: 0.3)
        XCTAssertEqual(first, .sameSpeaker, "accepted WITHOUT a check while pending")
        let joinedCount = await model.lastAudioCount
        XCTAssertEqual(joinedCount, samples(0.6).count + samples(0.8).count,
                       "the joined audio is embedded in ONE pass")
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen, "the joined audio now holds 1.4 s")
        let next = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(next, .sameSpeaker)
    }

    func test_aBareWakePositiveDuringGrace_makesTheReferencePendingAgain() async {
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(loadEngine: { await model.load() }, embed: model.embed)
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen)
        await controller.wakePositiveDuringGraceClosed(speechSeconds: 0.5, audio: samples(0.5))
        let pending = await controller.referenceIsPending()
        XCTAssertTrue(pending)
    }

    func test_graceEnded_dropsEverything_andLaterChecksAreErrors() async {
        let model = FakeModel.ready()
        let controller = SpeakerCheckController(loadEngine: { await model.load() }, embed: model.embed)
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await controller.graceEnded()
        let frozen = await controller.referenceIsFrozen()
        XCTAssertFalse(frozen)
        let decision = await controller.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "no reference — the check cannot run, so it is an error (proceeds)")
    }

    /// The deadline is ASR's completion: a check that has not answered by then is
    /// an ERROR and is abandoned, whatever the embedding is doing.
    func test_aCheckStillRunningAtTheDeadline_proceedsImmediately_andIsCancelled() async {
        // A frozen reference is armed from an opener that embeds immediately;
        // the follow-up's own embedding then blocks, so the check is still
        // running when ASR completes.
        let started = Started()
        let blocking = BlockingPass(started: started)
        let controller = SpeakerCheckController(loadEngine: { blocking }, embed: blocking.embed)
        await controller.graceOpened()
        await controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let kickoff = SpeakerCheckKickoff.start(
            enabled: true, speechSeconds: 2.0, audio: samples(2), controller: controller)
        await started.wait()
        let requested = Date()
        let decision = kickoff.decisionAtDeadline()
        let elapsed = Date().timeIntervalSince(requested)
        XCTAssertEqual(decision, .error, "a check still running counts as an error")
        XCTAssertLessThan(elapsed, 0.5, "and is never waited for")
        kickoff.cancel()
        blocking.release()
    }
}

// MARK: - Fakes

/// A model that behaves like the real one: it does not exist until a load
/// returns, and it counts what it was asked to embed.
private actor FakeModel {
    private var engine: Bool = false
    private(set) var loadCount = 0
    private(set) var embeddingCount = 0
    private(set) var lastAudioCount = 0
    private var blockingGate: CheckedContinuation<Void, Never>?

    static func ready() -> FakeModel { FakeModel() }

    func load() async -> EmbeddingPass? {
        loadCount += 1
        await Task.yield()
        engine = true
        return FakePass()
    }

    func embed(_ audio: [Float]) async -> [Float]? {
        guard engine else { return nil }
        embeddingCount += 1
        lastAudioCount = audio.count
        return [Float](repeating: 0.1, count: max(1, audio.count / 50))
    }

    /// An embedding that never answers until `releaseBlocking()`; `started` is
    /// signalled once it is inside.
    func blockingEmbed(_ audio: [Float], _ started: Started) async -> [Float]? {
        await withCheckedContinuation { continuation in
            blockingGate = continuation
            started.signal()
        }
        return [Float](repeating: 0.1, count: 8)
    }

    func releaseBlocking() {
        blockingGate?.resume()
        blockingGate = nil
    }
}

private final class FakePass: EmbeddingPass {
    func embedding(_ audio: [Float]) -> [Float]? { [Float](repeating: 0.1, count: max(1, audio.count / 50)) }
}

private final class ScoredReference: @unchecked Sendable {
    private let lock = NSLock()
    private var value: [Float]?

    var last: [Float]? {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

/// Signals once, from whichever side gets there first.
final class Started: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        signalled = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signalled {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// A model whose follow-up embedding does not answer until `release()`; the
/// opener's embedding answers at once.
private final class BlockingPass: EmbeddingPass, @unchecked Sendable {
    private let started: Started
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var calls = 0

    init(started: Started) { self.started = started }

    func embedding(_ audio: [Float]) -> [Float]? { [Float](repeating: 0.1, count: 8) }

    func embed(_ audio: [Float]) async -> [Float]? {
        lock.lock()
        calls += 1
        let isFollowUp = calls > 1
        lock.unlock()
        guard isFollowUp else { return embedding(audio) }
        await withCheckedContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            started.signal()
        }
        return [Float](repeating: 0.1, count: 8)
    }

    func release() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
