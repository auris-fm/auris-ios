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

    /// Waits for the controller's own queue to drain, so an async hook's effect
    /// is observable without a sleep.
    private func settle(_ controller: SpeakerCheckController, until condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// A stand-in model: 320 samples a second (20 s of audio → 6400 values),
    /// so two different-length utterances still produce equal-length embeddings.
    private func embedding(_ audio: [Float]) -> [Float]? {
        [Float](repeating: 0.1, count: max(1, audio.count / 50))
    }

    // MARK: - Model lifecycle

    func test_withNoModel_everyFollowUpIsAnError_andProceeds() async {
        // A failed model load is an ERROR: the utterance proceeds — a failed
        // check must not cost the wearer a command.
        let controller = SpeakerCheckController(loadEngine: { nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error)
    }

    func test_theModelIsLoadedWhenGraceOpens_soTheOpenerIsAlreadyEmbeddable() async {
        // REGRESSION (review 216a4287, point 1): the opener's embedding used to
        // be taken before the model load had finished, so it froze on an empty
        // embedding and NO follow-up could ever be dropped. The loader here
        // behaves like the real one — the engine does not exist until the load
        // returns, which happens inside `graceOpened()`.
        let engine = FakeLoader.ready()
        let controller = SpeakerCheckController(
            loadEngine: { await engine.load() },
            embed: { audio in await engine.embedding(audio) },
            score: { _, _ in 0.05 })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        let decision = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .differentSpeaker, "with a real load order the check still runs and drops")
    }

    func test_anOpenerWhoseEmbeddingFails_isNotFrozenOnNothing() async {
        // A nil embedding is an error state, never a reference: a frozen
        // reference made of nothing would silently turn every check into a
        // cosine-length mismatch.
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { _ in nil })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { controller.openerEmbeddingFailed })
        XCTAssertTrue(controller.openerEmbeddingFailed)
        XCTAssertFalse(controller.referenceIsFrozen, "an empty embedding never becomes the reference")
        let decision = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "unusable reference → error → proceeds")
    }

    func test_aFailedLoadIsRetriedOnceAtTheOpener_thenLeftAlone() async {
        let loader = FakeLoader.failsOnce()
        let controller = SpeakerCheckController(
            loadEngine: { await loader.load() },
            embed: { audio in await loader.embedding(audio) },
            score: { _, _ in 0.05 })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { controller.referenceIsFrozen })
        let decision = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .differentSpeaker, "the retried load made the opener's embedding possible")
        XCTAssertEqual(loader.loadCount, 2)
    }

    // MARK: - Decision rules

    func test_aFollowUpAgainstTheFrozenReference_isScoredAgainstTheThreshold() async {
        let scoredAgainst = ScoredReference()
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in self.embedding(audio) },
            score: { reference, _ in
                scoredAgainst.last = reference
                return 0.5
            })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { controller.referenceIsFrozen })
        let same = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        let below = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(1.5), threshold: 0.6)
        XCTAssertEqual(same, .sameSpeaker)
        XCTAssertEqual(below, .differentSpeaker)
        XCTAssertEqual(scoredAgainst.last?.count, 640, "the reference is the opener's embedding")
    }

    func test_aShortFollowUp_isTooShort_andCostsNoEmbedding() async {
        // Review point 5: the length is checked BEFORE the embedding.
        let embedder = CountingEmbedder()
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in embedder.embed(audio) },
            score: { _, _ in 0.9 })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { embedder.count == 1 }) // the opener's own
        let decision = await controller.checkFollowUp(speechSeconds: 1.0, audio: samples(1.0), threshold: 0.3)
        XCTAssertEqual(decision, .tooShort)
        XCTAssertEqual(embedder.count, 1, "a too-short follow-up is not embedded")
    }

    func test_aPendingReference_acceptsFollowUps_andFreezesFromTheJoinedAudio() async {
        let embedder = CountingEmbedder()
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in embedder.embed(audio) },
            score: { _, _ in 0.9 })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 0.6, audio: samples(0.6))
        await settle(controller, until: { controller.referenceIsPending })
        let first = await controller.checkFollowUp(speechSeconds: 0.8, audio: samples(0.8), threshold: 0.3)
        XCTAssertEqual(first, .sameSpeaker, "accepted WITHOUT a check while pending")
        // The opener's own (short) embedding plus the joined pass.
        XCTAssertEqual(embedder.count, 2, "the joined audio is embedded in ONE pass")
        XCTAssertEqual(embedder.lastAudioCount, samples(0.6).count + samples(0.8).count,
                       "over the opener's audio joined with the follow-up's")
        XCTAssertTrue(controller.referenceIsFrozen, "the joined audio now holds 1.4 s")
        let next = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(next, .sameSpeaker)
    }

    func test_aBareWakePositiveDuringGrace_makesTheReferencePendingAgain() async {
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in self.embedding(audio) })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { controller.referenceIsFrozen })
        XCTAssertTrue(controller.referenceIsFrozen)
        controller.wakePositiveDuringGraceClosed(speechSeconds: 0.5, audio: samples(0.5))
        await settle(controller, until: { controller.referenceIsPending })
        XCTAssertTrue(controller.referenceIsPending)
    }

    func test_graceEnded_dropsEverything_andLaterChecksAreErrors() async {
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in self.embedding(audio) })
        controller.graceOpened()
        controller.openerClosed(speechSeconds: 2.0, audio: samples(2))
        await settle(controller, until: { controller.referenceIsFrozen })
        controller.graceEnded()
        await settle(controller, until: { !controller.referenceIsFrozen })
        XCTAssertFalse(controller.referenceIsFrozen)
        let decision = await controller.checkFollowUp(speechSeconds: 2.0, audio: samples(2), threshold: 0.3)
        XCTAssertEqual(decision, .error, "no reference — the check cannot run, so it is an error (proceeds)")
    }

    func test_theWindowHooksAndTheChecks_mayRunOnDifferentThreads() async {
        // Review point 2: both sides used to mutate the engine and the
        // reference unsynchronised. The controller confines them; this runs the
        // real interleaving without crashing or losing the reference.
        let controller = SpeakerCheckController(
            loadEngine: { nil },
            embed: { audio in self.embedding(audio) })
        let group = DispatchGroup()
        DispatchQueue.main.async(group: group) { controller.graceOpened() }
        DispatchQueue.global().async(group: group) { controller.openerClosed(speechSeconds: 2.0, audio: self.samples(2)) }
        for _ in 0..<20 {
            DispatchQueue.global().async(group: group) {
                _ = Task { _ = await controller.checkFollowUp(speechSeconds: 2.0, audio: self.samples(2), threshold: 0.3) }
            }
        }
        _ = await group.wait(timeout: .now() + 5)
        await settle(controller, until: { controller.referenceIsFrozen })
        XCTAssertTrue(controller.referenceIsFrozen)
    }
}

// MARK: - Fakes

/// A model loader with the real dependency: the engine does NOT exist until a
/// load returns, exactly as the production loader behaves.
private final class FakeLoader {
    private(set) var loadCount = 0
    private var failFirst = false
    private let box = EngineBox()

    static func ready() -> FakeLoader {
        let loader = FakeLoader()
        loader.box.engine = FakeEngine()
        return loader
    }

    static func failsOnce() -> FakeLoader {
        let loader = FakeLoader()
        loader.failFirst = true
        return loader
    }

    func load() async -> EmbeddingPass? {
        loadCount += 1
        await Task.yield()
        if failFirst, loadCount == 1 { return nil }
        let engine = FakeEngine()
        box.engine = engine
        return engine
    }

    func embedding(_ audio: [Float]) async -> [Float]? {
        box.engine?.embedding(audio)
    }
}

private final class FakeEngine: EmbeddingPass {
    func embedding(_ audio: [Float]) -> [Float]? { [Float](audio.prefix(Int(audio.count / 8_000))) }
}

private final class ScoredReference: @unchecked Sendable {
    var last: [Float]?
}

private final class EngineBox: @unchecked Sendable {
    var engine: FakeEngine?
}

private final class CountingEmbedder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    private var audioCount = 0

    var count: Int { lock.lock(); defer { lock.unlock() }; return stored }
    var lastAudioCount: Int { lock.lock(); defer { lock.unlock() }; return audioCount }

    func embed(_ audio: [Float]) -> [Float]? {
        lock.lock()
        stored += 1
        audioCount = audio.count
        lock.unlock()
        return [0.7, 0.7]
    }
}

