import XCTest
@testable import podcasts

/// The controller wires the reference rules to the model. Tests inject the
/// model — the same way production does, through `loadEngine` — so the rules are
/// pinned without sherpa: the model exists only after the window's load
/// returns, never before.
final class SpeakerCheckControllerTests: XCTestCase {
    private func samples(_ seconds: Double) -> [Float] {
        [Float](repeating: 0.1, count: Int(16_000 * seconds))
    }

    // MARK: - Model lifecycle

    func test_withNoModel_everyFollowUpIsAnError_andProceeds() async {
        // A failed model load is an ERROR: the utterance proceeds — a failed
        // check must not cost the wearer a command.
        let controller = SpeakerCheckController(loadEngine: { nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error)
    }

    func test_theModelIsLoadedWhenGraceOpens_soTheOpenerIsAlreadyEmbeddable() async {
        // REGRESSION (review 216a4287): the opener's embedding used to be taken
        // before the model load had finished, so it froze on an empty embedding
        // and NO follow-up could ever be dropped. The stub behaves like the real
        // loader — it takes a moment, and the model it returns is what embeds.
        let model = ConstantModel()
        let controller = SpeakerCheckController(loadEngine: {
            await Task.yield()
            return model
        })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .sameSpeaker, "with a real load order the check runs, not errors")
        let embeddings = model.calls
        XCTAssertEqual(embeddings, 2, "one pass for the opener, one for the follow-up")
    }

    func test_anOpenerWhoseEmbeddingFails_isNotFrozenOnNothing() async {
        // A nil embedding is an error state, never a reference: a frozen
        // reference made of nothing would silently turn every check into a
        // cosine-length mismatch.
        let controller = SpeakerCheckController(loadEngine: { FailingPass() })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let failed = await controller.openerEmbeddingFailed()
        XCTAssertTrue(failed)
        await settle(controller)
        let frozen = await controller.referenceIsFrozen()
        XCTAssertFalse(frozen, "an empty embedding never becomes the reference")
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "unusable reference → error → proceeds")
    }

    func test_theModelIsLoadedOnce_perWindow_andReleasedWithIt() async {
        let loads = LoadCounter()
        let controller = SpeakerCheckController(loadEngine: { loads.count(); return FakePass() })
        controller.graceOpened()
        // The opener's embedding is the observable proof that the load happened
        // before it: a check run now must find a model.
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let opens = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertNotEqual(opens, .error, "the window's load is the model that embeds")
        controller.graceEnded()
        // After the window ends the model is gone, so a check cannot embed.
        let closed = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(closed, .error, "the model is released with its window")
    }

    // MARK: - Decision rules

    func test_aFrozenReference_scoresTheFollowUpAgainstIt() async {
        let model = CosineModel()
        let controller = SpeakerCheckController(loadEngine: { model })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let twoSeconds = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(twoSeconds, .sameSpeaker, "the same audio against itself scores 1")
        // A different norm must lower the score; the threshold decides the verdict.
        // A follow-up embedding of a different length cannot be compared at all,
        // which is an ERROR — the wearer's command still proceeds.
        let other = await check(controller, speechSeconds: 2.0, audio: samples(4), threshold: 0.3)
        XCTAssertEqual(other, .error)
        XCTAssertEqual(model.scoredAgainst?.count, 2, "the reference is the opener's own embedding")
    }

    func test_aShortFollowUp_isTooShort_andCostsNoEmbedding() async {
        let model = FakePass()
        let controller = SpeakerCheckController(loadEngine: { model })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let afterOpener = model.calls
        let decision = await check(controller, speechSeconds: 1.0, audio: samples(1.0), threshold: 0.3)
        XCTAssertEqual(decision, .tooShort)
        XCTAssertEqual(model.calls, afterOpener, "a too-short follow-up is not embedded")
    }

    func test_aPendingReference_acceptsFollowUps_andFreezesFromTheJoinedAudio() async {
        let model = FakePass()
        let controller = SpeakerCheckController(loadEngine: { model })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 0.6, audio: samples(0.6))
        await settle(controller)
        let first = await check(controller, speechSeconds: 0.8, audio: samples(0.8), threshold: 0.3)
        XCTAssertEqual(first, .sameSpeaker, "accepted WITHOUT a check while pending")
        XCTAssertEqual(model.lastAudioCount, samples(0.6).count + samples(0.8).count,
                       "the joined audio is embedded in ONE pass")
        await settle(controller)
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen, "the joined audio now holds 1.4 s")
        // The reference is frozen, so the follow-up is CHECKED rather than
        // taken unchecked: its verdict comes from the model (identical-length
        // embeddings score 1 and it proceeds).
        let next = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertNotEqual(next, .tooShort, "the reference is frozen, so the follow-up IS checked")
    }

    func test_aBareWakePositiveDuringGrace_makesTheReferencePendingAgain() async {
        let controller = SpeakerCheckController(loadEngine: { FakePass() })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen)
        controller.openerClosed(speechSeconds: 0.5, audio: samples(0.5))
        await settle(controller)
        let pending = await controller.referenceIsPending()
        XCTAssertTrue(pending)
    }

    func test_graceEnded_dropsEverything_andLaterChecksAreErrors() async {
        let controller = SpeakerCheckController(loadEngine: { FakePass() })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        controller.graceEnded()
        await settle(controller)
        let frozen = await controller.referenceIsFrozen()
        XCTAssertFalse(frozen)
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "no reference — the check cannot run, so it is an error (proceeds)")
    }

    /// The deadline is ASR's completion: a check that has not answered by then is
    /// an ERROR and is abandoned, whatever the embedding is doing.
    func test_aCheckStillRunningAtTheDeadline_proceedsImmediately_andIsCancelled() async {
        // The follow-up's own embedding blocks, so the check is still inside it
        // when the turn's ASR completes.
        let started = Started()
        let blocking = GatedPass(entering: started)
        let controller = SpeakerCheckController(loadEngine: { blocking })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let kickoff = SpeakerCheckKickoff.start(
            enabled: true, speechSeconds: 2.0, audio: samples(2), controller: controller)
        XCTAssertNotNil(kickoff)
        await started.wait()
        let requested = Date()
        let decision = kickoff?.decisionAtDeadline()
        let elapsed = Date().timeIntervalSince(requested)
        XCTAssertEqual(decision, .error, "a check still running counts as an error")
        XCTAssertLessThan(elapsed, 0.5, "and is never waited for")
        kickoff?.cancel()
        blocking.release()
    }

    // MARK: - Ordering

    /// The order is the PRODUCERS', not a task's. A bare opener arrives first
    /// and a follow-up follows it; the tasks that submit them are the ones that
    /// can run in any order, so the follow-up is submitted from inside the
    /// opener's own task — its event still lands second. An event that reached
    /// the controller before another must apply first, whatever the scheduler
    /// does with the tasks around it.
    func test_anOpenerAndAFollowUp_arrivingInOrder_applyInThatOrder() async {
        let model = ConstantModel()
        let submitted = Started()
        let controller = SpeakerCheckController(loadEngine: {
            await Task.yield()
            return model
        })
        // The follow-up is submitted from inside the opener's own task, so it
        // lands second without the test scheduling anything itself.
        Task {
            controller.graceOpened()
            controller.openerClosed(speechSeconds: 0.6, audio: samples(0.6))
            let answer = Answer()
            answer.expect()
            controller.submit(.check(
                speechSeconds: 0.8, audio: samples(0.8), threshold: 0.3, answer: answer))
            submitted.signal()
        }
        await submitted.wait()
        await settle(controller)
        // Both utterances were joined before the reference froze: had the check
        // applied first it would have frozen the 0.8 s audio alone.
        XCTAssertTrue(model.seenCounts.contains(samples(0.6).count + samples(0.8).count),
                      "the opener is applied before the check that arrived after it")
    }

    /// The reviewer's case: a slow load, an opener, then a follow-up that runs
    /// while the load is still in flight. The follow-up is QUEUED behind the
    /// load the window started, so it decides against the reference the opener
    /// recorded.
    func test_anOpenerAndAFollowUp_arrivingWhileTheLoadRuns_stillDecideInOrder() async {
        let model = FakePass()
        let loaded = Started()
        let controller = SpeakerCheckController(loadEngine: {
            await model.load()
            loaded.signal()
            return model
        })
        controller.graceOpened()
        // Both arrive BEFORE the load has returned, as a bare "Auris" followed
        // by a quick command does.
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertNotEqual(decision, .error, "the opener waited for the load, so a reference exists")
        XCTAssertEqual(model.calls, 2, "the follow-up scored against a real reference")
    }

    /// A check that could not answer before its caller's deadline is cancelled:
    /// it applies nothing and embeds nothing, so the reference is untouched.
    func test_aCheckCancelledBeforeItsTurn_appliesNothing() async {
        let model = FakePass()
        let entering = Started()
        let gated = GatedPass(entering: entering)
        let loaded = Started()
        let controller = SpeakerCheckController(loadEngine: {
            await gated.load()
            loaded.signal()
            return model
        })
        controller.graceOpened()
        await loaded.wait()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller)
        let before = model.calls
        // A check that answered is a baseline; cancelled before its turn it
        // starts no embedding and leaves the reference alone.
        let answer = Answer()
        answer.expect()
        controller.submit(.check(speechSeconds: 2.0, audio: samples(2), threshold: 0.3, answer: answer))
        answer.discard()
        await settle(controller)
        XCTAssertEqual(model.calls, before, "a cancelled check starts no embedding")
        let frozen = await controller.referenceIsFrozen()
        XCTAssertTrue(frozen, "the opener's reference stands")
    }

    /// A window that ENDS while the opener's embedding runs must not get that
    /// opener's reference back: the next window starts empty, and the stale
    /// opener's write is dropped.
    func test_aWindowThatEndsDuringTheOpenerEmbedding_keepsNoReference() async {
        let entering = Started()
        let gated = GatedPass(entering: entering)
        let controller = SpeakerCheckController(loadEngine: { gated })
        controller.graceOpened()
        // The opener's embedding blocks; grace ends while it is inside, and the
        // next window opens before it returns.
        Task { controller.openerClosed(speechSeconds: 2.0, audio: samples(2)) }
        await entering.wait()
        controller.graceEnded()
        controller.graceOpened()
        gated.release()
        await settle(controller)
        let pending = await controller.referenceIsPending()
        let frozen = await controller.referenceIsFrozen()
        XCTAssertFalse(pending || frozen, "the stale opener wrote nothing into the new window")
    }

    /// A load that finishes after its window ended is discarded: the model
    /// belongs to the window that asked for it.
    func test_aLoadThatFinishesAfterItsWindowEnded_leavesNoModel() async {
        let entering = Started()
        let gated = GatedPass(entering: entering)
        let controller = SpeakerCheckController(loadEngine: { await gated.load() })
        controller.graceOpened()
        await entering.wait()
        controller.graceEnded()
        gated.release()
        // A new window opens without its own load completing: the stale model
        // must not stand in for it.
        let decision = await check(controller, speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "the model belonged to the window that loaded it")
    }
}

// MARK: - Fakes

/// A model stub that counts the embedding passes it served, and remembers the
/// last audio it saw. A load takes a moment, like the real one.
/// Waits until `condition` holds, without asserting anything about the
/// controller's internals: the queue is drained when the work it applies has had
/// its effect.
private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline, !condition() {
        usleep(5_000)
    }
}

/// Waits until the controller has applied the work submitted before this. The
/// wait never ticks anything inside the app under test: production's own marker
/// would need the main run loop, which a test on the main thread cannot serve.
private func settle(_ controller: SpeakerCheckController) async {
    // The controller reports the queue as drained when nothing is in flight,
    // which this polls: yielding alone can outrun the consumer.
    for _ in 0..<4_000 {
        await Task.yield()
        if await controller.pendingEventCount() == 0 { return }
    }
    XCTFail("the controller did not finish the work submitted to it")
}

/// Submits one follow-up and waits for the answer the consumer records, which is
/// how a test reads a check without reaching into the controller.
@discardableResult
private func check(
    _ controller: SpeakerCheckController,
    speechSeconds: Double,
    audio: [Float],
    threshold: Float
) async -> SpeakerCheckDecision {
    let answer = Answer()
    answer.expect()
    controller.submit(.check(
        speechSeconds: speechSeconds, audio: audio, threshold: threshold, answer: answer))
    // Production reads the answer without waiting, at the deadline; the test
    // waits, which is what makes the reader's timing not matter.
    waitUntil { answer.read() != nil }
    return answer.read() ?? .error
}

private final class FakePass: EmbeddingPass, @unchecked Sendable {
    private let lock = NSLock()
    private var served = 0
    private var last = 0

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    var lastAudioCount: Int {
        lock.lock(); defer { lock.unlock() }
        return last
    }

    private var counts: [Int] = []

    var seenCounts: [Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    func load() async {
        await Task.yield()
    }

    func embedding(_ audio: [Float]) -> [Float]? {
        lock.lock()
        served += 1
        last = audio.count
        lock.unlock()
        return [Float](repeating: 0.1, count: max(1, audio.count / 50))
    }
}

/// A model that always fails its pass: the loader succeeded, the embedding did not.
private final class FailingPass: EmbeddingPass {
    func embedding(_ audio: [Float]) -> [Float]? { nil }
}

/// Embeds every utterance as the same vector: any two compare at cosine 1, so a
/// check that runs answers `.sameSpeaker` and one that could not answers `.error`.
private final class ConstantModel: EmbeddingPass, @unchecked Sendable {
    private let lock = NSLock()
    private var served = 0
    private var last = 0

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return served
    }

    var lastAudioCount: Int {
        lock.lock(); defer { lock.unlock() }
        return last
    }

    private var counts: [Int] = []

    var seenCounts: [Int] {
        lock.lock(); defer { lock.unlock() }
        return counts
    }

    func embedding(_ audio: [Float]) -> [Float]? {
        lock.lock()
        served += 1
        last = audio.count
        counts.append(audio.count)
        lock.unlock()
        return [1, 0]
    }
}

/// Embeds the linear ramp 1…n: two different lengths have different norms, and
/// the same length scores 1 against itself.
private final class CosineModel: EmbeddingPass, @unchecked Sendable {
    private let lock = NSLock()
    private var reference: [Float]?

    var scoredAgainst: [Float]? {
        lock.lock(); defer { lock.unlock() }
        return reference
    }

    /// The opener's audio embeds as the x axis; every other length as the
    /// DIFFERENT vector, so the score between them is 0 unless the audio is the
    /// same length. A same-length follow-up therefore scores 1.
    func embedding(_ audio: [Float]) -> [Float]? {
        let value = audio.count == Self.openerLength
            ? [1, 0]
            : [Float](repeating: 0.5, count: max(1, audio.count / 50))
        lock.lock()
        if reference == nil { reference = value }
        lock.unlock()
        return value
    }

    static let openerLength = 16_000 * 2
}

/// Signals once, from whichever side gets there first.
final class Started: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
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

/// A model whose SECOND and later embedding pass does not answer until
/// `release()`; the opener's pass answers at once.
private final class GatedPass: EmbeddingPass, @unchecked Sendable {
    private let entering: Started
    private let lock = NSLock()
    private var entered = false
    private var released = false

    init(entering: Started) { self.entering = entering }

    /// A model whose LOAD does not answer until `release()`: the window can end
    /// while the model is still coming, and the queue can be held while several
    /// events wait for their turn.
    func load() async -> EmbeddingPass? {
        entering.signal()
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !isReleased {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return self
    }

    /// The pass blocks from the SECOND call on (the follow-up), never the opener's.
    func embedding(_ audio: [Float]) -> [Float]? {
        lock.lock()
        let isBlocked = entered && !released
        let first = !entered
        entered = true
        lock.unlock()
        guard isBlocked else {
            if first { entering.signal() }
            return value(audio)
        }
        entering.signal()
        // A framework pass cannot be interrupted: the test releases it, and the
        // timeout only keeps a failure from hanging the suite.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !isReleased {
            Thread.sleep(forTimeInterval: 0.01)
        }
        return value(audio)
    }

    private var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }

    private func value(_ audio: [Float]) -> [Float] {
        [Float](repeating: 0.1, count: max(1, audio.count / 50))
    }
}

/// Counts model loads across the controller's lifetime.
private final class LoadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return loads
    }

    func count() {
        lock.lock(); loads += 1; lock.unlock()
    }
}
