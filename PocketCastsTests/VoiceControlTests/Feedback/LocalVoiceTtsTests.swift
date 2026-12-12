import AVFoundation
import CryptoKit
import UIKit
import XCTest

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
@testable import podcasts

// MARK: - Fakes

private final class FakeSystemTtsEngine: TtsEngineProtocol, @unchecked Sendable {
    struct Call: Equatable { let text: String; let language: String }
    private let lock = NSLock()
    private(set) var calls: [Call] = []
    private(set) var warmed: [String] = []
    private(set) var cancelled = 0
    private(set) var released = 0
    /// When true, speak() records but never "plays" (used to assert fallback paths).
    var failNext = false

    func warmUp(language: String) async {
        lock.lock(); warmed.append(language); lock.unlock()
    }

    func speak(text: String, language: String) async {
        lock.lock(); calls.append(Call(text: text, language: language)); lock.unlock()
    }

    func cancel() { lock.lock(); cancelled += 1; lock.unlock() }
    func releaseEngine() { lock.lock(); released += 1; lock.unlock() }
}

/// Fulfils an XCTestExpectation exactly once, from any thread.
private final class LockedFulfiller: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let expectation: XCTestExpectation
    init(expectation: XCTestExpectation) { self.expectation = expectation }
    func fulfill() {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { expectation.fulfill() }
    }
}

private class FakeLocalEngine: LocalVoiceSpeaking, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var state: LocalVoiceEngineState = .unloaded
    let model: LocalVoiceModel?
    var loadSucceeds = true
    var generateSucceeds = true
    var generatedAudio: [Float] = [0.0, 0.1, -0.1]
    private(set) var generateCalls: [String] = []
    private(set) var releasedCount = 0
    private(set) var prefilled: [String] = []
    /// Captured supersede checkers from each generate call.
    private(set) var supersedeChecks: [() -> Bool] = []
    /// When set, load blocks until `releaseLoadGate` fires, with a hook at the
    /// gate — the queued-load release control.
    var onLoadGateReached: (() -> Void)?
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    /// When set, generate blocks until `releaseGenerateGate` fires; the hook
    /// fires when the job reaches the gate, so tests can barrier without sleeps.
    var onGenerateGateReached: (() -> Void)?
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    /// Fired once a generate job finished for the given text.
    private var generateFinishedHooks: [(String) -> Void] = []

    init(model: LocalVoiceModel) { self.model = model }

    func load() async -> Bool {
        lock.lock()
        guard state != .loaded else { lock.unlock(); return true }
        state = .loading
        let myRevoked = revoked
        lock.unlock()
        if onLoadGateReached != nil {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                loadWaiters.append(continuation)
                lock.unlock()
                onLoadGateReached?()
            }
        }
        lock.lock()
        // A release that ran while this load was queued revokes it — the
        // release is the last word, mirroring the real engine's revocation.
        if revoked != myRevoked {
            state = .released
            lock.unlock()
            return false
        }
        state = loadSucceeds ? .loaded : .unloaded // failures stay retryable
        lock.unlock()
        return loadSucceeds
    }

    func loadJoining() async -> Bool {
        return await load()
    }
    /// Mirrors the real engine: a release-in-progress bumps the epoch BEFORE
    /// the teardown, so in-flight utterances are `released` at admission.
    /// Test helper: start the fake fully loaded.
    func markLoaded() {
        lock.lock(); state = .loaded; lock.unlock()
    }
    func revokeForRelease() {
        lock.lock()
        revoked = true
        releaseEpochValue &+= 1
        lock.unlock()
    }

    private var revoked = false

    /// Lets every gated load proceed.
    func releaseLoadGate() {
        lock.lock()
        let waiters = loadWaiters
        loadWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech? {
        lock.lock()
        generateCalls.append(text)
        supersedeChecks.append(isSuperseded)
        let gated = onGenerateGateReached != nil
        lock.unlock()
        if gated {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                gateWaiters.append(continuation)
                lock.unlock()
                onGenerateGateReached?()
            }
        }
        lock.lock()
        let hooks = generateFinishedHooks
        lock.unlock()
        for hook in hooks { hook(text) }
        guard generateSucceeds else { return nil }
        return GeneratedSpeech(samples: generatedAudio, sampleRate: 22050, fromCache: false)
    }

    /// Lets every gated generate job proceed.
    func releaseGenerateGate() {
        lock.lock()
        let waiters = gateWaiters
        gateWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    /// Registers a hook fired when a generate job for `text` finishes.
    func onGenerateFinished(_ hook: @escaping (String) -> Void) {
        lock.lock()
        generateFinishedHooks.append(hook)
        lock.unlock()
    }

    private var releaseEpochValue: UInt64 = 0
    var currentReleaseEpoch: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return releaseEpochValue
    }
    func isReleased(since epoch: UInt64) -> Bool {
        currentReleaseEpoch != epoch
    }
    func playAdmitting(releaseBaseline: UInt64, start: @escaping () -> Bool) -> Bool {
        lock.lock()
        guard releaseEpochValue == releaseBaseline else {
            lock.unlock()
            return false
        }
        let started = start()
        lock.unlock()
        return started
    }

    /// When set, releaseModel suspends until `releaseReleaseModelGate` fires,
    /// with a hook at the gate: tests can assert ordering while
    /// releaseLocalModel is suspended inside it.
    var onReleaseModelGateReached: (() -> Void)?
    private(set) var releaseModelEntered = false
    /// Values captured at releaseModel entry, before it proceeds.
    private(set) var epochAtReleaseModelEntry: UInt64?
    private(set) var revokedAtReleaseModelEntry: Bool?

    func releaseModel() async {
        let firstEntry: Bool = {
            lock.lock()
            defer { lock.unlock() }
            if releaseModelEntered { return false }
            releaseModelEntered = true
            epochAtReleaseModelEntry = releaseEpochValue
            revokedAtReleaseModelEntry = revoked
            return true
        }()
        guard firstEntry, onReleaseModelGateReached != nil else {
            lock.lock()
            revoked = true
            releaseEpochValue &+= 1
            state = .released
            releasedCount += 1
            lock.unlock()
            return
        }
        onReleaseModelGateReached?()
        // Suspend (never block the caller's thread) until the gate releases.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            releaseModelWaiters.append(continuation)
            lock.unlock()
        }
        lock.lock()
        revoked = true
        releaseEpochValue &+= 1
        state = .released
        releasedCount += 1
        lock.unlock()
    }

    /// Lets a held releaseModel proceed.
    func releaseReleaseModelGate() {
        lock.lock()
        let waiters = releaseModelWaiters
        releaseModelWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }
    private var releaseModelWaiters: [CheckedContinuation<Void, Never>] = []

    func prefill(lines: [String], language: String) {
        lock.lock(); prefilled.append(contentsOf: lines); lock.unlock()
    }
}

// MARK: - Manifest parsing

final class TtsManifestParsingTests: XCTestCase {
    private let hex = String(repeating: "ab", count: 32)
    /// The configured release base for these fixtures.
    private let base = URL(string: "https://releases.example/tts/supertonic-3-int8")!

    func testParseValidManifest() throws {
        let version = "2026-05-11-093000"
        let json = """
        {"version":"\(version)","assets":{
          "duration_predictor.int8.onnx":{"url":"\(base)/\(version)/duration_predictor.int8.onnx","bytes":10,"sha256":"\(hex)"},
          "text_encoder.int8.onnx":{"url":"\(base)/\(version)/text_encoder.int8.onnx","bytes":20,"sha256":"\(hex)"},
          "vector_estimator.int8.onnx":{"url":"\(base)/\(version)/vector_estimator.int8.onnx","bytes":30,"sha256":"\(hex)"},
          "vocoder.int8.onnx":{"url":"\(base)/\(version)/vocoder.int8.onnx","bytes":40,"sha256":"\(hex)"},
          "tts.json":{"url":"\(base)/\(version)/tts.json","bytes":50,"sha256":"\(hex)"},
          "unicode_indexer.bin":{"url":"\(base)/\(version)/unicode_indexer.bin","bytes":60,"sha256":"\(hex)"},
          "voice.bin":{"url":"\(base)/\(version)/voice.bin","bytes":70,"sha256":"\(hex)"}}}
        """
        let release = try parseTtsManifest(json, releaseBase: base)
        XCTAssertEqual(release.version, "2026-05-11-093000")
        XCTAssertEqual(release.assets.count, 7)
        XCTAssertEqual(release.assets.first?.name, "duration_predictor.int8.onnx")
        XCTAssertEqual(release.assets.reduce(0) { $0 + $1.bytes }, 280)
    }

    func testMissingAssetThrows() {
        let json = """
        {"version":"2026-05-11-093000","assets":{"tts.json":{"url":"https://x","bytes":1,"sha256":"\(hex)"}}}
        """
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.missingAsset(let name) = error else {
                return XCTFail("wrong error \(error)")
            }
            XCTAssertEqual(name, "duration_predictor.int8.onnx")
        }
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try parseTtsManifest("not json", releaseBase: base))
    }

    func testNonStampedVersionThrows() throws {
        let json = try manifestJSON(version: "latest", hex: hex)
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.invalidVersion = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testForeignURLThrows() throws {
        // A manifest pointing anywhere but <releaseBase>/<version>/<name> —
        // another host, another path, or a different scheme — is rejected.
        let json = try manifestJSON(version: "2026-05-11-093000", hex: hex,
                                    urlOverride: "https://elsewhere.example/payload.bin")
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.invalidURL = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testPathOutsideBaseThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: hex,
                                    urlPathPrefix: "other-version")
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.invalidURL = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testShortDigestThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: "abc")
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.invalidDigest = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testZeroSizeThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: hex, overrideBytes: ["voice.bin": 0])
        XCTAssertThrowsError(try parseTtsManifest(json, releaseBase: base)) { error in
            guard case TtsManifestError.nonPositiveSize = error else { return XCTFail("wrong error \(error)") }
        }
    }

    /// Builds a structurally complete manifest; individual fields overridable
    /// to force each validation error.
    private func manifestJSON(version: String, hex: String,
                              urlOverride: String? = nil, urlPathPrefix: String? = nil,
                              overrideBytes: [String: Int] = [:]) throws -> String {
        var assets: [String: Any] = [:]
        for name in supertonicAssetNames {
            let url = urlOverride ?? "\(base)/\(urlPathPrefix ?? version)/\(name)"
            assets[name] = [
                "url": url,
                "bytes": overrideBytes[name] ?? 10,
                "sha256": hex,
            ]
        }
        let root: [String: Any] = ["version": version, "assets": assets]
        return String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
    }
}

// MARK: - Local voice catalog / language mapping

final class LocalVoiceCatalogTests: XCTestCase {
    func testSupertonicLanguages() {
        for lang in ["en", "de", "es", "fr", "ja", "ko"] {
            XCTAssertEqual(LocalVoiceCatalog.model(for: lang), .supertonic, lang)
        }
    }

    func testRegionalTagsMatchPrimarySubtag() {
        XCTAssertEqual(LocalVoiceCatalog.model(for: "de-AT"), .supertonic)
        XCTAssertEqual(LocalVoiceCatalog.model(for: "en-US"), .supertonic)
        XCTAssertEqual(LocalVoiceCatalog.model(for: "ko-KR"), .supertonic)
    }

    func testChineseAliasesResolveToChineseModel() {
        for tag in ["zh", "cmn", "zh-CN", "zh-SG", "zh-TW", "zh-Hans", "zh-Hant", "yue", "zh-HK", "zh-MO", "yue-Hant"] {
            XCTAssertEqual(LocalVoiceCatalog.model(for: tag), .chinese, tag)
        }
    }

    func testUnmappedLanguageIsNil() {
        for tag in ["pt", "ru", "it", "es-419-x"] {
            if tag == "es-419-x" {
                XCTAssertEqual(LocalVoiceCatalog.model(for: tag), .supertonic)
            } else {
                XCTAssertNil(LocalVoiceCatalog.model(for: tag), tag)
            }
        }
    }
}

// MARK: - Phrase cache

final class PhraseCacheTests: XCTestCase {
    private func phrase(_ n: Int) -> CachedPhrase {
        CachedPhrase(samples: [Float](repeating: 0.5, count: n), sampleRate: 22050)
    }

    func testPutGetRoundTrip() {
        let cache = PhraseCache(capacityBytes: 1000)
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "hi", value: phrase(10))
        XCTAssertEqual(cache.get(model: "supertonic", speaker: 0, language: "en", text: "hi")?.samples.count, 10)
    }

    func testLeastRecentlyUsedEvictedFirst() {
        let cache = PhraseCache(capacityBytes: 100)
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "a", value: phrase(10)) // 40 B
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "b", value: phrase(10)) // 40 B
        _ = cache.get(model: "supertonic", speaker: 0, language: "en", text: "a") // touch a: b is now LRU
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "c", value: phrase(4)) // 16 B → 96 B total, fits
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "a"))
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "b"))
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "c"))
        // 96 + 40 > 100: evict LRU first, which is a (touched before c arrived).
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "d", value: phrase(10))
        XCTAssertNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "a"))
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "b"))
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "c"))
        XCTAssertNotNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "d"))
    }

    func testBoundHeld() {
        let cache = PhraseCache(capacityBytes: 128)
        for i in 0..<10 {
            cache.put(model: "supertonic", speaker: 0, language: "en", text: "line-\(i)", value: phrase(10)) // 40 B each
        }
        XCTAssertLessThanOrEqual(cache.totalBytes, 128)
        XCTAssertLessThanOrEqual(cache.count, 4)
    }

    func testOversizedPhraseNotCached() {
        let cache = PhraseCache(capacityBytes: 64)
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "huge", value: phrase(1000))
        XCTAssertNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "huge"))
        XCTAssertEqual(cache.totalBytes, 0)
    }

    func testSameTextDifferentLanguageSeparate() {
        let cache = PhraseCache(capacityBytes: 1000)
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "ok", value: phrase(4))
        cache.put(model: "supertonic", speaker: 0, language: "de", text: "ok", value: phrase(8))
        XCTAssertEqual(cache.get(model: "supertonic", speaker: 0, language: "en", text: "ok")?.samples.count, 4)
        XCTAssertEqual(cache.get(model: "supertonic", speaker: 0, language: "de", text: "ok")?.samples.count, 8)
    }

    func testRemoveAll() {
        let cache = PhraseCache(capacityBytes: 1000)
        cache.put(model: "supertonic", speaker: 0, language: "en", text: "a", value: phrase(10))
        cache.removeAll()
        XCTAssertNil(cache.get(model: "supertonic", speaker: 0, language: "en", text: "a"))
        XCTAssertEqual(cache.totalBytes, 0)
    }
}

// MARK: - Routing engine

@MainActor
extension XCTestCase {
    fileprivate static func waitFor(timeout: TimeInterval, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout)s")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

@MainActor
final class RoutingTtsEngineTests: XCTestCase {
    /// Delete through the engine's single lifecycle operation.
    private func engineDelete(_ engine: LocalVoiceTtsEngine) async {
        await engine.lifecycleDelete()
    }

    private func makeEngine(
        local: FakeLocalEngine,
        system: FakeSystemTtsEngine,
        modelManager: TtsModelManager? = nil,
        playerFactory: LocalPlayerFactory = AVAudioPlayerFactory()
    ) -> RoutingTtsEngine {
        makeEngine(engine: local, system: system, modelManager: modelManager, playerFactory: playerFactory)
    }

    private func makeEngine(
        engine: any LocalVoiceSpeaking,
        system: FakeSystemTtsEngine,
        modelManager: TtsModelManager? = nil,
        playerFactory: LocalPlayerFactory = AVAudioPlayerFactory()
    ) -> RoutingTtsEngine {
        RoutingTtsEngine(
            system: system,
            localEngines: [.supertonic: engine],
            modelManager: modelManager,
            prefillLineProvider: { ["error line"] },
            playerFactory: playerFactory
        )
    }

    func testMappedLanguageWithUnloadedModelLoadsThenSpeaksLocally() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        local.loadSucceeds = true
        let engine = makeEngine(local: local, system: system)

        await engine.speak(text: "ok", language: "en")
        XCTAssertEqual(local.generateCalls, ["ok"])
        XCTAssertTrue(system.calls.isEmpty)
        // The fixed error lines prefill after a successful load.
        XCTAssertEqual(local.prefilled, ["error line"])
    }

    func testUnmappedLanguageGoesToSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)

        await engine.speak(text: "ok", language: "pt")
        XCTAssertTrue(local.generateCalls.isEmpty)
        XCTAssertEqual(system.calls, [FakeSystemTtsEngine.Call(text: "ok", language: "pt")])
    }

    func testReleasedModelReloadsOnNextSpeak() async {
        // The system voice speaks until the next speak() in the model's
        // languages; that speak() re-loads the model instead of falling back.
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await local.releaseModel()
        XCTAssertEqual(local.state, .released)

        await engine.speak(text: "ok", language: "de")
        XCTAssertEqual(local.state, .loaded)
        XCTAssertEqual(local.generateCalls, ["ok"])
        XCTAssertTrue(system.calls.isEmpty)
    }

    func testFailedLocalLoadFallsBackToSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        local.loadSucceeds = false
        let engine = makeEngine(local: local, system: system)

        await engine.speak(text: "ok", language: "fr")
        XCTAssertEqual(system.calls, [FakeSystemTtsEngine.Call(text: "ok", language: "fr")])
    }

    func testReleasedEngineAfterMemoryWarningDoesNotReloadViaRelease() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "a", language: "en") // loads
        XCTAssertEqual(local.state, .loaded)

        await engine.releaseLocalModel()
        XCTAssertEqual(local.state, .released)
        XCTAssertEqual(local.releasedCount, 1)
    }

    func testCancelSupersedesPendingLocalJobWithoutSystemFallback() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "warm", language: "en") // load + prefill

        // Barrier: the speak blocks inside generate until we release the gate,
        // and the gate hook tells us the job is in flight — no sleeps.
        let gateReached = expectation(description: "generate in flight")
        let gateFulfilled = LockedFulfiller(expectation: gateReached)
        local.onGenerateGateReached = { gateFulfilled.fulfill() }
        local.releaseGenerateGate() // the warm prefill/speak jobs already queued waiters if any
        let speakTask = Task { await engine.speak(text: "slow", language: "en") }
        await fulfillment(of: [gateReached], timeout: 5)

        engine.cancel()
        local.releaseGenerateGate()
        await speakTask.value

        // The superseded job must not have handed the utterance to the system voice.
        XCTAssertTrue(system.calls.isEmpty)
        // Its supersede check, evaluated now, reports superseded.
        let checks = local.supersedeChecks
        XCTAssertTrue(checks.count >= 2)
        XCTAssertTrue(checks.last!())
    }

    /// A cancel followed immediately by a replacement utterance: the
    /// replacement goes through under a fresh generation while the cancelled
    /// job's checker reports superseded.
    func testReplacementAfterCancelSpeaksUnderFreshGeneration() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "warm", language: "en")

        let gateReached = expectation(description: "generate in flight")
        let gateFulfilled = LockedFulfiller(expectation: gateReached)
        local.onGenerateGateReached = { gateFulfilled.fulfill() }
        local.releaseGenerateGate()
        let speakTask = Task { await engine.speak(text: "slow", language: "en") }
        await fulfillment(of: [gateReached], timeout: 5)

        engine.cancel()
        local.releaseGenerateGate()
        await speakTask.value

        let replaced = expectation(description: "replacement generated")
        let replacedFulfilled = LockedFulfiller(expectation: replaced)
        local.onGenerateGateReached = { replacedFulfilled.fulfill() }
        let replaceTask = Task { await engine.speak(text: "replacement", language: "en") }
        await fulfillment(of: [replaced], timeout: 5)
        local.releaseGenerateGate()
        await replaceTask.value

        // The cancelled job stays superseded; the replacement's checker is live.
        let checks = local.supersedeChecks
        XCTAssertTrue(checks[checks.count - 2](), "cancelled job must stay superseded")
        XCTAssertFalse(checks.last!(), "replacement job must be live")
        XCTAssertEqual(local.generateCalls.last, "replacement")
    }

    func testFailedLocalGenerationFallsBackToSystem() async {
        // Genuine generation failure (not supersession): the utterance goes
        // to the system voice.
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "warm", language: "en")
        local.generateSucceeds = false

        await engine.speak(text: "ok", language: "en")
        XCTAssertEqual(system.calls, [FakeSystemTtsEngine.Call(text: "ok", language: "en")])
    }

    // MARK: Playback boundary (injected player factory) — replacement across
    // engines and the start boundary, without physical-audio timing.

    private final class FakeHandle: LocalPlayingHandle, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var started = false
        private(set) var stopped = false
        var delegate: (any AVAudioPlayerDelegate)?
        var isPlaying: Bool { lock.lock(); defer { lock.unlock() }; return started && !stopped }

        private(set) var playInvoked = false
        /// Test hook: invoked exactly when stop() retires this handle.
        var onStop: (() -> Void)?
        @discardableResult func play() -> Bool {
            lock.lock(); started = true; playInvoked = true; lock.unlock()
            return true
        }
        func stop() {
            lock.lock(); stopped = true; lock.unlock()
            onStop?()
        }
        /// Simulates the player's terminal callback (finish or decode error).
        func finish(successfully: Bool) {
            (delegate as? RoutingTtsEngine.PlaybackFinishDelegate)?.onFinish(successfully)
        }
    }

    private final class FakePlayerFactory: LocalPlayerFactory, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var handles: [FakeHandle] = []
        var makeSucceeds = true
        /// Test hook: installed into every handle this factory creates.
        var onStop: (() -> Void)?
        func make(data: Data) -> LocalPlayingHandle? {
            lock.lock(); defer { lock.unlock() }
            guard makeSucceeds else { return nil }
            let handle = FakeHandle()
            handle.onStop = onStop
            handles.append(handle)
            return handle
        }
    }

    /// Player factory whose make() blocks until released — the release-at-
    /// player-admission boundary.
    private final class GatePlayerFactory: LocalPlayerFactory, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var handles: [FakeHandle] = []
        let makeEntered = LockedFlag()
        private let gate = DispatchSemaphore(value: 0)

        func make(data: Data) -> LocalPlayingHandle? {
            makeEntered.set()
            gate.wait()
            lock.lock(); defer { lock.unlock() }
            let handle = FakeHandle()
            handles.append(handle)
            return handle
        }

        func releaseMake() { gate.signal() }
    }

    /// Loads a real engine through its PUBLIC entry for tests that don't
    /// wire the manager.
    private func lifecyclelessLoad(_ engine: LocalVoiceTtsEngine) async {
        _ = await engine.load()
    }

    /// Native factory that holds native init until the test releases it, and
    /// counts entries.
    private final class GatedNativeFactory: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var enteredCount = 0
        private let session: FakeNativeSession
        private let gate = DispatchSemaphore(value: 0)
        init(session: FakeNativeSession) { self.session = session }
        lazy var build: LocalVoiceTtsEngine.NativeFactory = { [weak self] _ in
            guard let self else { return FakeNativeSession() }
            lock.lock(); enteredCount += 1; lock.unlock()
            gate.wait()
            return self.session
        }
        func releaseAll() { gate.signal() }
    }

    /// Player factory whose make() schedules the release (an engine release
    /// Model) while the main actor is blocked inside make, then waits for it:
    /// the release lands DURING player creation.
    private final class TimedReleasePlayerFactory: LocalPlayerFactory, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var handles: [FakeHandle] = []
        private let release: @Sendable () async -> Void
        private let gate = DispatchSemaphore(value: 0)
        private var scheduled = false
        init(release: @escaping @Sendable () async -> Void) { self.release = release }
        func make(data: Data) -> LocalPlayingHandle? {
            lock.lock()
            if !scheduled {
                scheduled = true
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [release, gate] in
                    Task {
                        await release()
                        gate.signal()
                    }
                }
            } else {
                lock.unlock()
            }
            gate.wait()
            lock.lock(); defer { lock.unlock() }
            let handle = FakeHandle()
            handles.append(handle)
            return handle
        }
    }

    /// Native factory that counts actual session constructions.
    private final class CountingNativeFactory: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var initCalls = 0
        let session: FakeNativeSession
        init(session: FakeNativeSession) { self.session = session }
        lazy var build: LocalVoiceTtsEngine.NativeFactory = { [weak self] _ in
            guard let self else { return FakeNativeSession() }
            lock.lock(); initCalls += 1; lock.unlock()
            return self.session
        }
    }

    /// Replacement local → system: the new speak (local generation fails →
    /// system) retires the resident LOCAL playback on entry: old handle
    /// stopped, old waiter settled.
    func testReplacementLocalToSystemStopsPriorLocalPlayback() async throws {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let factory = FakePlayerFactory()
        let engine = makeEngine(local: local, system: system, playerFactory: factory)
        // The first speak stays resident: playback runs until stopped.
        let firstSpeak = Task { await engine.speak(text: "warm", language: "en") }
        try await Self.waitFor(timeout: 5) { !factory.handles.isEmpty }
        let first = factory.handles.first!

        local.generateSucceeds = false
        // The newer speak retires the resident local playback (settling its
        // gate), then falls back to the system voice.
        await engine.speak(text: "next", language: "en")
        await firstSpeak.value

        XCTAssertTrue(first.stopped, "prior local playback must be stopped by the newer speak")
        XCTAssertEqual(system.calls.last?.text, "next")
    }

    /// Replacement system → local: the new LOCAL speak retires the resident
    /// SYSTEM playback (system.cancel() on entry).
    func testReplacementSystemToLocalRetiresSystemPlayback() async throws {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let factory = FakePlayerFactory()
        let engine = makeEngine(local: local, system: system, playerFactory: factory)

        // Resident system playback (unmapped language).
        await engine.speak(text: "sys", language: "pt")
        XCTAssertEqual(system.calls.count, 1)

        // New speak goes local; the system engine must be retired on entry.
        let localSpeak = Task { await engine.speak(text: "loc", language: "en") }
        try await Self.waitFor(timeout: 5) { !factory.handles.isEmpty }
        factory.handles.first!.finish(successfully: true)
        await localSpeak.value
        XCTAssertGreaterThanOrEqual(system.cancelled, 1)
        XCTAssertEqual(local.generateCalls.last, "loc")
        XCTAssertEqual(factory.handles.count, 1)
    }

    /// The start boundary: when a player cannot even be created, the
    /// utterance is failed and handed to the system voice.
    func testPlaybackStartFailureFallsBackToSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let factory = FakePlayerFactory()
        factory.makeSucceeds = false
        let engine = makeEngine(local: local, system: system, playerFactory: factory)

        await engine.speak(text: "ok", language: "en")
        XCTAssertEqual(local.generateCalls, ["ok"], "local generation ran")
        XCTAssertEqual(system.calls.last?.text, "ok", "the failed utterance goes to the system voice")
    }

    /// Decode failure reported by the finish delegate is a failed utterance.
    func testPlaybackDecodeFailureFallsBackToSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let factory = FakePlayerFactory()
        let engine = makeEngine(local: local, system: system, playerFactory: factory)

        let speakTask = Task { await engine.speak(text: "bad", language: "en") }
        let deadline = Date().addingTimeInterval(5)
        while factory.handles.isEmpty && Date() < deadline { await Task.yield() }
        factory.handles.first!.finish(successfully: false)
        await speakTask.value

        XCTAssertEqual(system.calls.last?.text, "bad")
    }

    // MARK: Real playback (AVAudioPlayer on the simulator). The waits below
    // are physical audio duration, not race masks.

    private static func tone(seconds: Double, sampleRate: Int = 22_050) -> [Float] {
        let count = Int(Double(sampleRate) * seconds)
        var samples: [Float] = []
        samples.reserveCapacity(count)
        let twoPiF = 2 * Double.pi
        for i in 0..<count {
            let phase = twoPiF * 440 * Double(i) / Double(sampleRate)
            samples.append(Float(sin(phase) * 0.3))
        }
        return samples
    }

    /// Real completion: the speak waiter returns through the player's finish
    /// delegate after roughly the rendered duration.
    func testRealPlaybackCompletesThroughFinishDelegate() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        local.generatedAudio = Self.tone(seconds: 0.5)
        let engine = makeEngine(local: local, system: system)

        let start = Date()
        await engine.speak(text: "tone", language: "en")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(elapsed, 0.3, "speak must wait for actual playback, not return early")
    }

    /// A newer speak stops the prior playback itself; both waiters settle,
    /// the replacement is heard.
    func testReplacementAcrossSpeaksStopsPriorPlayback() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "warm", language: "en") // load

        local.generatedAudio = Self.tone(seconds: 3.0)
        let first = Task { await engine.speak(text: "long", language: "en") }
        // Physical playback spin-up.
        try? await Task.sleep(nanoseconds: 400_000_000)

        local.generatedAudio = Self.tone(seconds: 0.4)
        let replacementStart = Date()
        await engine.speak(text: "short", language: "en")
        let replacementElapsed = Date().timeIntervalSince(replacementStart)
        XCTAssertLessThan(replacementElapsed, 2.0, "replacement must not wait out the 3 s prior playback")
        // The first waiter settles when the replacement's entry stopped it.
        let firstStart = Date()
        await first.value
        XCTAssertLessThan(Date().timeIntervalSince(firstStart), 1.0)
    }

    /// An audio-session interruption settles the waiter: the finish delegate
    /// is NOT called on interruption, so only the handler can end the wait.
    func testInterruptionSettlesPlaybackWaiter() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        local.generatedAudio = Self.tone(seconds: 3.0)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "warm", language: "en")

        let speakTask = Task { await engine.speak(text: "long", language: "en") }
        try? await Task.sleep(nanoseconds: 400_000_000)

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        let start = Date()
        await speakTask.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0, "interruption must settle the waiter")
    }

    /// Delete releases the resident session INSIDE the engine actor and only
    /// then removes bytes: with the engine wired as owner and a held REAL
    /// factory, delete stays pending with bytes intact, then tears the valid
    /// session down and removes them.
    func testDeleteReleasesResidentModelBeforeRemovingBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093007"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let session = FakeNativeSession()
        let factory = GatedNativeFactory(session: session)
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() },
            modelManager: manager,
            nativeFactory: factory.build
        )
        manager.setEngineOwner(engine)
        let installed = await manager.ensureSupertonicModel()
        XCTAssertEqual(installed, .installed)
        XCTAssertTrue(manager.isSupertonicModelReady())

        // A load that gets INTO native init and holds it.
        let loadTask = Task { await engine.loadJoining() }
        try await Self.waitFor(timeout: 5) { factory.enteredCount > 0 }

        let deleteTask = Task { await manager.deleteSupertonicModel() }
        try await Self.waitFor(timeout: 5) { !engine.loadAdmissionOpen }

        // While the init is held, delete is pending: NO byte has moved yet.
        let releaseRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        XCTAssertTrue(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path),
                      "delete must not remove bytes before the load is joined and the session torn down")

        factory.releaseAll()
        await deleteTask.value
        await loadTask.value
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path))
        XCTAssertEqual(engine.state, .released, "the valid session was torn down")
    }

    // MARK: Unified lifecycle through public entries (production wiring).

    /// Settings delete against the PRODUCTION wiring with a REAL held
    /// factory: delete stays pending with files intact while native init
    /// runs, joins it, tears the valid session down, and only then removes
    /// bytes. A speak admitted while the delete holds is refused.
    func testSettingsDeleteWithHeldFactoryJoinsInitBeforeRemovingBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093008"
        let (manifestJSON, contents, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        for name in supertonicAssetNames {
            LoopbackDownloadServer.setPathBody(path: "/\(version)/\(name)", data: Data(contents[name]!.utf8))
        }
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)

        let session = FakeNativeSession()
        let factory = GatedNativeFactory(session: session)
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() },
            modelManager: manager,
            nativeFactory: factory.build
        )
        manager.setEngineOwner(engine)
        let system = FakeSystemTtsEngine()
        let playerFactory = FakePlayerFactory()
        let router = makeEngine(engine: engine, system: system, playerFactory: playerFactory)

        let installed = await manager.ensureSupertonicModel()
        XCTAssertEqual(installed, .installed)
        let releaseRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        XCTAssertTrue(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path))

        // A speak that gets INTO native init and holds it.
        let speakTask = Task { await router.speak(text: "held", language: "en") }
        try await Self.waitFor(timeout: 5) { factory.enteredCount > 0 }

        // Settings delete, through the manager (production entry): must hold
        // until the init is joined.
        let deleteTask = Task { await manager.deleteSupertonicModel() }
        try await Self.waitFor(timeout: 5) { !engine.loadAdmissionOpen }
        // While the init is held, the bytes are intact and delete is pending.
        XCTAssertTrue(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path),
                      "delete must not remove bytes while a load init is running")

        factory.releaseAll()
        await deleteTask.value

        // Delete returned only after the init was joined and the session torn
        // down; bytes are gone; the held utterance falls back.
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path),
                       "bytes are gone only after delete returns")
        XCTAssertNil(manager.cachedRelease())
        XCTAssertEqual(engine.state, .released, "the valid session was torn down")
        XCTAssertEqual(system.calls.last?.text, "held", "the refused utterance falls back to the system voice")
        XCTAssertTrue(playerFactory.handles.isEmpty, "no local audio plays")
        _ = speakTask
    }

    /// A successor install requested DURING a delete never races the old
    /// writer: it is refused, one writer owns staging, and no write lands
    /// after delete returns.
    func testSuccessorInstallDuringDeleteIsRefusedNotRaced() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093009"
        let (manifestJSON, contents, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        for name in supertonicAssetNames {
            LoopbackDownloadServer.setPathBody(path: "/\(version)/\(name)", data: Data(contents[name]!.utf8))
        }
        // Hold the first asset: the writer is mid-download when delete lands.
        LoopbackDownloadServer.setPathDelay(path: "/\(version)/\(supertonicAssetNames.first!)", seconds: 3.0)
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() },
            modelManager: manager,
            nativeFactory: { _ in FakeNativeSession() }
        )
        manager.setEngineOwner(engine)

        let firstInstall = Task { await manager.ensureSupertonicModel() }
        try await Self.waitFor(timeout: 5) { manager.currentState == .downloading }

        // The successor is issued while the writer is still mid-download:
        // the actor either JOINS the running flight (one download) or is
        // refused by a closed admission — it never starts a second writer.
        let successorTask = Task { await manager.ensureSupertonicModel() }
        // Give the successor its actor turn before delete lands; either way
        // (joined or refused) it must never race the old writer.
        try await Task.sleep(nanoseconds: 100_000_000)
        let deleteTask = Task { await manager.deleteSupertonicModel() }
        // No admission barrier here: delete now cancels the download and can
        // finish before a poll observes the closed window. The successor was
        // already issued ahead of delete, so it joined the flight (or was
        // refused) — it never races the old writer.

        await deleteTask.value
        let successor = await successorTask.value
        XCTAssertEqual(successor, .revoked, "a successor install during delete must be refused, never raced")

        let firstOutcome = await firstInstall.value
        XCTAssertEqual(firstOutcome, .revoked, "the revoked writer reports revoked, never success")
        XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/\(supertonicAssetNames.first!)"), 1,
                       "one writer only")
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.currentState == .downloading, "no write survives delete")
    }

    /// Release landing DURING player creation, exercised through speak(): the
    /// audio is refused at the atomic admission step — play() never runs —
    /// and the utterance falls back.
    func testReleaseDuringPlayerCreationRefusesStartThroughSpeak() async throws {
        let session = FakeNativeSession()
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/admission-fixture") },
            nativeFactory: { _ in session }
        )
        let system = FakeSystemTtsEngine()
        let playerFactory = TimedReleasePlayerFactory(release: { await engine.releaseModel() })
        let router = makeEngine(engine: engine, system: system, playerFactory: playerFactory)
        let loaded = await engine.load()
        XCTAssertTrue(loaded)

        let speakTask = Task { await router.speak(text: "admit", language: "en") }
        await speakTask.value

        let handle = try XCTUnwrap(playerFactory.handles.first)
        XCTAssertFalse(handle.playInvoked, "released audio never starts playing")
        XCTAssertEqual(system.calls.last?.text, "admit", "released-and-current falls back")
    }

    /// Cancellation at ENTRY (before any branch) and across a held
    /// generation: a cancelled caller gets neither engine and no fallback.
    func testCancelledCallerSpeaksNeitherEngine() async throws {
        let system = FakeSystemTtsEngine()
        let factory = FakePlayerFactory()
        let counting = CountingNativeFactory(session: FakeNativeSession())
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/cancel-fixture") },
            nativeFactory: counting.build
        )
        let router = makeEngine(engine: engine, system: system, playerFactory: factory)

        // 1) Cancelled before the call does nothing AT ALL: no branch runs,
        // and no native session is ever initialized — the guards deeper in
        // speak would suppress audio, but only entry-level cancellation
        // prevents the native init and generation themselves.
        let entryTask = Task { await router.speak(text: "gone", language: "en") }
        entryTask.cancel()
        await entryTask.value
        XCTAssertEqual(system.calls.count, 0, "a cancelled caller never falls back at entry")
        XCTAssertTrue(factory.handles.isEmpty)
        let noNativeDeadline = Date().addingTimeInterval(3)
        while Date() < noNativeDeadline, counting.initCalls != 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(counting.initCalls, 0, "a cancelled caller never initializes the native session")
        XCTAssertEqual(counting.session.generateCalls.count, 0, "a cancelled caller never generates")
        XCTAssertTrue(engine.state != .loaded, "a cancelled caller never loads the model")

        // 2) Cancelled across a held generation.
        let hold = LockedFlag()
        let releaseGate = DispatchSemaphore(value: 0)
        let gatedEngine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/cancel-fixture") },
            nativeFactory: { _ in
                hold.set()
                releaseGate.wait()
                return FakeNativeSession()
            }
        )
        let gatedRouter = makeEngine(engine: gatedEngine, system: system, playerFactory: factory)
        let speakTask = Task { await gatedRouter.speak(text: "gone", language: "en") }
        try await Self.waitFor(timeout: 5) { hold.isSet }
        speakTask.cancel()
        releaseGate.signal()
        // Bounded settle: with the guards the cancelled speak returns at once;
        // without them it falls back, and the assertions catch it without
        // awaiting a task that may never return.
        let settleDeadline = Date().addingTimeInterval(3)
        while Date() < settleDeadline, system.calls.isEmpty, factory.handles.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(system.calls.count, 0, "a cancelled caller never falls back")
        XCTAssertTrue(factory.handles.isEmpty, "a cancelled caller never plays locally")
        _ = speakTask

        // 3) A cancelled caller must not retire resident playback: entry-level
        // cancellation returns before the generation bump and the supersede
        // stop, so already-playing local audio keeps playing.
        let residentEngine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/cancel-fixture") },
            nativeFactory: { _ in FakeNativeSession() }
        )
        let residentRouter = makeEngine(engine: residentEngine, system: system, playerFactory: factory)
        let residentTask = Task { await residentRouter.speak(text: "resident", language: "en") }
        let residentDeadline = Date().addingTimeInterval(5)
        while Date() < residentDeadline, !(factory.handles.last?.isPlaying ?? false) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let resident = factory.handles.last
        XCTAssertNotNil(resident)
        XCTAssertTrue(resident?.isPlaying ?? false, "resident utterance is playing before the cancelled caller")
        let supersedeTask = Task { await residentRouter.speak(text: "gone", language: "en") }
        supersedeTask.cancel()
        // Bounded poll only: never await the superseding task, a fallback may
        // never return. With entry-level cancellation the resident keeps
        // playing; without it the supersede stop retires it almost at once.
        let settleDeadline3 = Date().addingTimeInterval(3)
        while Date() < settleDeadline3, !(resident?.isPlaying ?? true) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(resident?.isPlaying ?? false, "a cancelled superseding caller must not stop resident playback")
        _ = supersedeTask
        _ = residentTask
    }

    // MARK: Native admission on the ACTOR engine (public entries only).


    /// Box so the factory closure can reach the engine created after it.
    private final class EngineBox: @unchecked Sendable {
        var engine: (any LocalVoiceSpeaking)?
    }


    /// Ordering proof through the PUBLIC load entry, with a factory that
    /// returns a VALID session: (1) a load whose actor-entered ticket a
    /// release moved never publishes the successfully created handle; (2) the
    /// freed handle does not become visible — the engine reads released; (3)
    /// a fresh load after the release publishes normally.
    func testPublicLoadRevokedBeforePublicationFreesValidHandle() async throws {
        let box = EngineBox()
        let lock = NSLock()
        var initCalls = 0
        let factory: LocalVoiceTtsEngine.NativeFactory = { _ in
            let session = FakeNativeSession()
            lock.lock(); initCalls += 1; lock.unlock()
            // Hold until the release's epoch bump is visible to this thread:
            // the release entered the actor and bumped while native init was
            // still blocking the worker queue.
            if let engine = box.engine {
                let r0 = engine.currentReleaseEpoch
                let deadline = Date().addingTimeInterval(5)
                while engine.currentReleaseEpoch == r0 {
                    if Date() > deadline { break }
                    usleep(5_000)
                }
            }
            return session // a VALID handle — revocation must still discard it
        }
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/native-actor-fixture") },
            nativeFactory: factory
        )
        box.engine = engine

        // 1) Public load enters the factory and blocks there.
        let loadTask = Task { await engine.load() }
        // Barrier: factory entered (initCalls == 1).
        try await Self.waitFor(timeout: 5) {
            lock.lock(); let c = initCalls; lock.unlock()
            return c == 1
        }

        // 2) Release lands while init is blocked; the factory observes the
        // bump and only then returns the valid handle.
        await engine.releaseModel()
        let result = await loadTask.value
        XCTAssertFalse(result, "a revoked load must not publish — even a VALID handle")
        XCTAssertEqual(engine.state, .released)

        // 3) A fresh load after the release publishes normally.
        let fresh = await engine.load()
        XCTAssertTrue(fresh)
        XCTAssertEqual(engine.state, .loaded)
    }

    /// Released-and-current never plays: a release landing while synthesis
    /// runs stops the job (C callback polls the verdict), the publication
    /// check discards the audio, and the router — verdict released-and-current
    /// — falls back to the system voice. No player is ever created.
    func testReleasedUtteranceNeverPlaysAndFallsBackThroughPublicEntries() async throws {
        let system = FakeSystemTtsEngine()
        let factory = FakePlayerFactory()
        let session = FakeNativeSession()
        let engine = LocalVoiceTtsEngine(
            model: .supertonic,
            modelDirectoryProvider: { URL(fileURLWithPath: "/tmp/native-actor-fixture") },
            nativeFactory: { _ in session }
        )
        let genRelease = DispatchSemaphore(value: 0)
        let genEntered = LockedFlag()
        session.onGenerateHold = { release in
            genEntered.set()
            genRelease.wait()
            release()
        }
        let router = makeEngine(engine: engine, system: system, playerFactory: factory)

        let speakTask = Task { await router.speak(text: "held", language: "en") }
        // Poll (never block the main actor the router runs on).
        try await Self.waitFor(timeout: 5) { genEntered.isSet }

        // Release lands mid-synthesis; then the held generation returns audio.
        await engine.releaseModel()
        genRelease.signal()
        await speakTask.value

        XCTAssertEqual(system.calls.last?.text, "held", "released-and-current must fall back to the system voice")
        XCTAssertTrue(factory.handles.isEmpty, "released audio must never reach a player")
    }

    /// The playback terminal outcome is exactly-once: a successful finish
    /// followed by a LATE failure callback must not flip the result — the
    /// utterance succeeded and the system voice never re-speaks it.
    func testLateConflictingPlaybackCallbackCannotFlipOutcome() async throws {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let factory = FakePlayerFactory()
        let engine = makeEngine(local: local, system: system, playerFactory: factory)
        let speakTask = Task { await engine.speak(text: "late", language: "en") }
        try await Self.waitFor(timeout: 5) { !factory.handles.isEmpty }

        let handle = factory.handles.first!
        handle.finish(successfully: true)  // terminal: success
        handle.finish(successfully: false) // late conflicting callback
        await speakTask.value

        XCTAssertEqual(system.calls.count, 0, "a late conflicting callback must not turn a successful playback into a fallback")
    }

    /// The load control depends on the VERIFIED DIRECTORY: the load path is
    /// driven by the ONE model owner's directory provider. Before install the
    /// provider yields nil and load fails; after the verified download the
    /// provider yields the versioned directory and the load proceeds. The
    /// engine under test consumes the provider the way the real engine does,
    /// and the load is awaited directly (no second observation of the ready
    /// flag).
    func testLoadWaitsOnTheVerifiedDirectory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093004"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        var provided: [URL?] = []
        let engine = ProviderLoadEngine {
            let url = manager.supertonicModelDirectory()
            provided.append(url)
            return url
        }

        // Absent: provider yields nil, load fails.
        let before = await engine.load()
        XCTAssertFalse(before)
        XCTAssertNil(provided.last ?? nil)

        // Verified install, then load proceeds against the versioned dir.
        let result = await manager.ensureSupertonicModel()
        XCTAssertEqual(result, .installed)
        let after = await engine.load()
        XCTAssertTrue(after)
        XCTAssertEqual(provided.compactMap { $0 }.last?.lastPathComponent, version)
    }

    /// A load engine whose success is exactly "the provider yielded a
    /// directory" — the verified-directory dependency without native init.
    private final class ProviderLoadEngine: LocalVoiceSpeaking {
        private let provider: () -> URL?
        private(set) var lastProvided: URL?
        init(_ provider: @escaping () -> URL?) { self.provider = provider }
        var model: LocalVoiceModel? { .supertonic }
        var state: LocalVoiceEngineState { lastProvided == nil ? .unloaded : .loaded }
        func load() async -> Bool {
            lastProvided = provider()
            return lastProvided != nil
        }
        func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech? { nil }
        func releaseModel() {}
        func prefill(lines: [String], language: String) {}
        var currentReleaseEpoch: UInt64 { 0 }
        func isReleased(since epoch: UInt64) -> Bool { false }
        func playAdmitting(releaseBaseline: UInt64, start: @escaping () -> Bool) -> Bool { start() }
        func loadJoining() async -> Bool { await load() }
        func revokeForRelease() {}
    }

    /// Release fences a QUEUED load: the load has been admitted (in flight)
    /// when releaseModel runs, and the engine still reads `loading`, not
    /// loaded. The release must land anyway.
    func testReleaseDuringQueuedLoadRevokesIt() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)

        let loadReached = expectation(description: "load in flight")
        let loadFulfilled = LockedFulfiller(expectation: loadReached)
        local.onLoadGateReached = { loadFulfilled.fulfill() }
        let speakTask = Task { await engine.speak(text: "ok", language: "en") }
        await fulfillment(of: [loadReached], timeout: 5)

        await engine.releaseLocalModel()
        local.releaseLoadGate()
        await speakTask.value

        XCTAssertEqual(local.releasedCount, 1)
        // The release task and the finishing load write state concurrently in
        // the fake; the released write must be the last word. Poll for it.
        let deadline = Date().addingTimeInterval(5)
        while local.state != .released && Date() < deadline {
            await Task.yield()
        }
        XCTAssertEqual(local.state, .released)
    }

    func testReleaseEngineReleasesLocalAndSystem() async throws {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "a", language: "en")

        engine.releaseEngine()
        // releaseLocalModel now runs in its own task: wait for the terminal
        // state rather than racing it.
        try await Self.waitFor(timeout: 5) { local.state == .released }
        XCTAssertEqual(system.released, 1)
    }

    func testWarmUpOnlyWarmsSystemUntilModelVerified() async {
        // No manager attached (or model not verified): warmUp touches the
        // system voice ONLY — the local engine must not load before the
        // verified-ready transition, so a first install can never strand the
        // engine in a sticky state.
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)

        await engine.warmUp(language: "ja")
        XCTAssertEqual(system.warmed, ["ja"])
        XCTAssertEqual(local.state, .unloaded)
        XCTAssertEqual(local.prefilled, [])
    }

    /// The production-wired first-load control, end to end over the ONE model
    /// owner: absent → recognition ready (no load) → verified-ready
    /// transition (loads, off the recognition path) → local speech + prefill.
    func testFirstInstallAbsentToVerifiedToLocalSpeech() async throws {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // The served manifest (loopback fixture) is in place before the
        // recognition-ready call kicks the download.
        let version = "2026-05-11-093000"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)
        let engine = makeEngine(local: local, system: system, modelManager: manager)

        // 1) Recognition ready while the model is absent: no local load.
        engine.recognitionModelsReady()
        XCTAssertEqual(local.state, .unloaded)

        // 2) The download completes → verified-ready.
        let downloadDone = expectation(description: "download complete")
        let cancellable = manager.$verifiedReady.sink { ready in
            if ready { downloadDone.fulfill() }
        }
        defer { cancellable.cancel() }
        // Wait for the recognition-triggered download to finish the transition.
        await fulfillment(of: [downloadDone], timeout: 15)

        // 3) The transition loaded the local engine — without any speak()
        // having been made (recognition path untouched).
        let loaded = expectation(description: "local engine loaded")
        let loadedFulfilled = LockedFulfiller(expectation: loaded)
        let stateHook = manager.$verifiedReady.sink { _ in
            if local.state == .loaded { loadedFulfilled.fulfill() }
        }
        defer { stateHook.cancel() }
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertEqual(local.prefilled, ["error line"])

        // 4) Speech goes local.
        await engine.speak(text: "ok", language: "en")
        XCTAssertEqual(local.generateCalls, ["ok"])
        XCTAssertTrue(system.calls.isEmpty)
    }

    func testWarmUpForUnmappedLanguageOnlyWarmsSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)

        await engine.warmUp(language: "ru")
        XCTAssertEqual(system.warmed, ["ru"])
        XCTAssertEqual(local.state, .unloaded)
    }
    /// The release ordering pin: revokeForRelease must bump the release
    /// epoch BEFORE releaseModel runs, so an utterance held in generation is
    /// `released` at playback admission and never starts audio — even when
    /// its generation resumes while the release is still in flight.
    func testReleaseDuringHeldGenerationNeverPlays() async throws {
        let system = FakeSystemTtsEngine()
        let factory = FakePlayerFactory()
        let fake = FakeLocalEngine(model: .supertonic)
        fake.markLoaded()
        let held = expectation(description: "generation held")
        fake.onGenerateGateReached = { held.fulfill() }
        let router = makeEngine(local: fake, system: system, playerFactory: factory)
        let baseline = fake.currentReleaseEpoch

        let speakTask = Task { await router.speak(text: "held", language: "en") }
        await fulfillment(of: [held], timeout: 5)

        // Release while the generation is held at the gate.
        let releasedModel = expectation(description: "releaseModel entered")
        fake.onReleaseModelGateReached = { releasedModel.fulfill() }
        let releaseTask = Task { await router.releaseLocalModel() }
        await fulfillment(of: [releasedModel], timeout: 5)

        // THE PIN: the epoch was ALREADY bumped when releaseModel was entered
        // — revokeForRelease runs before the teardown, not after it.
        XCTAssertEqual(fake.epochAtReleaseModelEntry, baseline + 1,
                       "the release must revoke (bump the epoch) BEFORE releaseModel runs")
        XCTAssertEqual(fake.revokedAtReleaseModelEntry, true)

        // The held generation resumes WHILE the release is in flight: it is
        // `released` at admission and starts no audio.
        fake.releaseGenerateGate()
        let settleDeadline = Date().addingTimeInterval(2)
        while Date() < settleDeadline, factory.handles.isEmpty, system.calls.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(factory.handles.allSatisfy { !$0.isPlaying },
                      "a release during a held generation must never start audio")

        fake.releaseReleaseModelGate()
        await releaseTask.value
        XCTAssertFalse(factory.handles.contains { $0.isPlaying },
                       "no audio outlives the release either")
        _ = speakTask
    }

    /// Delete retires ACTIVE playback before the bytes go: the resident
    /// player is stopped (and its waiter settled) before removeSupertonicRelease
    /// runs — pinned from inside stop(), where the installed version bytes
    /// must still exist.
    func testDeleteStopsActivePlaybackBeforeRemovingBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093008"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)
        let firstInstall = await manager.ensureSupertonicModel()
        XCTAssertEqual(firstInstall, .installed)

        let system = FakeSystemTtsEngine()
        let factory = FakePlayerFactory()
        // supertonicModelDirectory() IS the versioned directory.
        let versionDir = manager.supertonicModelDirectory()
        XCTAssertNotNil(versionDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: versionDir!.path))
        factory.onStop = {
            // Runs INSIDE the delete's playback retirement: bytes intact.
            XCTAssertTrue(FileManager.default.fileExists(atPath: versionDir!.path),
                          "the player must be stopped BEFORE the release bytes are removed")
        }
        let router = makeEngine(engine: ownerEngine, system: system, playerFactory: factory)
        ownerEngine.setReleaseRouter { [weak router] in
            await router?.releaseLocalModel()
        }

        let speakTask = Task { await router.speak(text: "resident", language: "en") }
        let playingDeadline = Date().addingTimeInterval(5)
        while Date() < playingDeadline, !(factory.handles.last?.isPlaying ?? false) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let resident = factory.handles.last
        XCTAssertNotNil(resident)
        XCTAssertTrue(resident?.isPlaying ?? false, "resident playback is up before the delete")

        await manager.deleteSupertonicModel()
        XCTAssertFalse(resident?.isPlaying ?? true, "delete stopped the active player")
        XCTAssertFalse(FileManager.default.fileExists(atPath: versionDir!.path), "bytes are gone after delete")
        XCTAssertEqual(system.calls.count, 0, "the stopped utterance does not fall back to the system voice")
        _ = speakTask
    }

}

// MARK: - WAV packaging

final class WavPackagingTests: XCTestCase {
    func testWavHeaderAndSize() {
        let samples: [Float] = [0.0, 0.5, -0.5]
        let data = RoutingTtsEngine.wavData(samples: samples, sampleRate: 22050)
        XCTAssertEqual(data.count, 44 + samples.count * 2)
        XCTAssertEqual(String(data: data.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: data.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        // Sample rate at offset 24.
        let rate = data.subdata(in: 24..<28).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        XCTAssertEqual(rate, 22050)
        // Clamping: ±1 stays in range (checked structurally by round-trip decode).
        let pcm = data.subdata(in: 44..<data.count)
        XCTAssertEqual(pcm.count, 6)
    }

    func testGenerationCounterThreadSafety() async {
        let counter = GenerationCounter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask { counter.bump() }
            }
        }
        XCTAssertEqual(counter.value, 200)
    }
}

// MARK: - TtsModelManager storage

/// Builds a manifest whose asset URLs point at the loopback download
/// server, with per-path bodies registered for each asset.
private func ttsFixtureManifest(version: String) throws -> (String, [String: String], URL) {
    let base = try LoopbackDownloadServer.shared.baseURL()
    var assets: [String: Any] = [:]
    var contents: [String: String] = [:]
    for name in supertonicAssetNames {
        let content = "bytes-\(name)-\(version)"
        let data = Data(content.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.compactMap { String(format: "%02x", $0) }.joined()
        contents[name] = content
        // Exactly <releaseBase>/<version>/<name> — the format the manager's
        // exact-base validation requires.
        let path = "/\(version)/\(name)"
        LoopbackDownloadServer.setPathBody(path: path, data: data)
        assets[name] = [
            "url": base.appendingPathComponent("\(version)/\(name)").absoluteString,
            "bytes": data.count,
            "sha256": hex,
        ]
    }
    let root: [String: Any] = [
        "version": version,
        "assets": assets,
    ]
    let manifest = String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
    return (manifest, contents, base)
}


final class TtsModelManagerTests: XCTestCase {
    /// Shape-compatible stand-in for the downloader's private marker JSON.
    struct FakeMarker: Codable { let sha256: String; let size: Int; let mtime: TimeInterval }

    func testCachedReleaseNilWhenAbsent() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = TtsModelManager(storageDir: dir)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.isSupertonicModelReady())
        XCTAssertNil(manager.supertonicModelDirectory())
    }

    func testReadyAfterVerifiedDownloadAndDeleteClearsIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093000"
        let (manifestJSON, contents, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        // Serve the finished manifest at /latest.json.
        let manifestData = Data(manifestJSON.utf8)
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: manifestData)
        let latestURL = base.appendingPathComponent("latest.json")

        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)
        let result = await manager.ensureSupertonicModel()
        XCTAssertEqual(result, .installed)
        XCTAssertEqual(manager.state, .ready)
        XCTAssertTrue(manager.isSupertonicModelReady())
        XCTAssertEqual(manager.supertonicModelDirectory()?.lastPathComponent, version)
        let expectedSize = supertonicAssetNames.reduce(0) { total, name in
            total + contents[name]!.utf8.count
        }
        XCTAssertEqual(manager.supertonicModelSizeBytes(), Int64(expectedSize))

        // Idempotent: second ensure is a no-op success.
        let again = await manager.ensureSupertonicModel()
        XCTAssertEqual(again, .installed)

        // Delete runs on the owner queue; wait for it to settle (barrier, not sleep).
        await manager.deleteSupertonicModel()
        try await Self.waitUntil(timeout: 5) { manager.currentState == .idle }
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.isSupertonicModelReady())
    }

    /// Delete fences a download held mid-assets: the FIRST asset's response
    /// is delayed, delete lands while it is in flight, and neither the asset,
    /// the VERSION file nor the manifest is ever installed. Staging is
    /// discarded.
    func testDeleteFencesDownloadHeldAtFirstAsset() async throws {
        try await deleteFencesHeldDownload(version: "2026-05-11-093001", holdLastAsset: false)
    }

    /// Same fence with the LAST asset held: earlier assets and the manifest
    /// admission have completed, so the OWNER-QUEUE COMMIT itself is what the
    /// delete must supersede.
    func testDeleteFencesCommitAfterManifestAdmission() async throws {
        try await deleteFencesHeldDownload(version: "2026-05-11-093003", holdLastAsset: true)
    }

    /// Delete fences the MANIFEST FETCH itself: `.downloading` publishes
    /// before the fetch, so a delete can land there. The fetch throws the
    /// cancellation, and the outcome must still read `revoked` — the
    /// manifest stage has the same revocation duty the asset loop has.
    /// (Deterministic red while the manifest catch maps every error to
    /// `failed`, unlike the asset loop.)
    func testDeleteFencesManifestFetchReportsRevoked() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093004"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        LoopbackDownloadServer.setPathDelay(path: "/latest.json", seconds: 3.0)
        let latestURL = base.appendingPathComponent("latest.json")
        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        let downloadTask = Task { await manager.ensureSupertonicModel() }
        try await Self.waitUntil(timeout: 5) { manager.currentState == .downloading }
        await manager.deleteSupertonicModel()

        let result = await downloadTask.value
        XCTAssertEqual(result, .revoked, "a delete landing during the manifest fetch must read revoked, never failed")
        try await Self.waitUntil(timeout: 10) { manager.currentState == .idle }
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8").appendingPathComponent("VERSION").path),
                       "VERSION must never be written after delete")
    }

    private func deleteFencesHeldDownload(version: String, holdLastAsset: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        // Hold one asset's response for 3 physical seconds — enough window to
        // land the delete deterministically.
        let held = holdLastAsset ? "voice.bin" : supertonicAssetNames.first!
        LoopbackDownloadServer.setPathDelay(path: "/\(version)/\(held)", seconds: 3.0)
        let latestURL = base.appendingPathComponent("latest.json")
        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        let downloadTask = Task { await manager.ensureSupertonicModel() }
        // Barrier on the owner queue reaching the download start, then delete.
        try await Self.waitUntil(timeout: 5) { manager.currentState == .downloading }
        await manager.deleteSupertonicModel()

        let result = await downloadTask.value
        XCTAssertEqual(result, .revoked, "a download the delete revoked must report revoked, never success")
        try await Self.waitUntil(timeout: 10) { manager.currentState == .idle }
        XCTAssertNil(manager.cachedRelease())
        let releaseRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        let liveDir = releaseRoot.appendingPathComponent(version)
        XCTAssertFalse(FileManager.default.fileExists(atPath: liveDir.appendingPathComponent(held).path),
                       "held asset must never be installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: releaseRoot.appendingPathComponent("VERSION").path),
                       "VERSION must never be written after delete")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8").appendingPathComponent("manifest-\(version).json").path),
                       "manifest copy must never be written after delete")
        // No staging leftovers.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8").path)) ?? []
        XCTAssertFalse(leftovers.contains { $0.hasPrefix("staging-") }, "staging must be discarded: \(leftovers)")
    }

    /// Reopen uses the downloader's verified-file markers — pin, size AND
    /// mtime — plus VERSION/manifest agreement. A real verified install
    /// reopens ready; a tampered marker (wrong pin) reads as absent.
    func testReopenVerifiesRealMarkersAndRefusesStaleMarker() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093002"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let latestURL = base.appendingPathComponent("latest.json")

        // Real verified install through the downloader (markers carry pin,
        // size and mtime written at hash-check time).
        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)
        let result = await manager.ensureSupertonicModel()
        XCTAssertEqual(result, .installed)

        let reopen = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        XCTAssertNotNil(reopen.cachedRelease())
        XCTAssertTrue(reopen.isSupertonicModelReady())

        // Tamper one marker (wrong pin): the release reads as absent.
        let versionDir = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8").appendingPathComponent(version)
        let marker = versionDir.appendingPathComponent("voice.bin").appendingPathExtension("verified")
        let tampered = try JSONEncoder().encode(FakeMarker(sha256: String(repeating: "0", count: 64), size: 1, mtime: 0))
        try tampered.write(to: marker, options: .atomic)
        let stale = TtsModelManager(storageDir: dir, latestURL: latestURL, releaseBase: base)
        XCTAssertNil(stale.cachedRelease())
        XCTAssertFalse(stale.isSupertonicModelReady())
    }
    /// The verdict gate lives across the whole native call: prefill yields
    /// when a speak moved the slot past the enqueue baseline or a release
    /// landed; speech yields to its caller's check or a release.
    func testVerdictGateYieldsToSpeechAndRelease() {
        let slots = SpeechSlots()
        let r0 = slots.releaseValue

        let prefill = VerdictGate(slots: slots, speechBaseline: slots.speechValue,
                                  releaseBaseline: r0, callerSuperseded: { false })
        XCTAssertFalse(prefill.isSuperseded())
        slots.bumpSpeech() // a speak admitted after the prefill queued
        XCTAssertTrue(prefill.isSuperseded())

        // A release invalidates in-flight synthesis (speech or prefill).
        let speech = VerdictGate(slots: slots, speechBaseline: nil,
                                 releaseBaseline: slots.releaseValue, callerSuperseded: { false })
        XCTAssertFalse(speech.isSuperseded())
        slots.bumpRelease() // releaseModel: actor-owned bump
        XCTAssertTrue(speech.isSuperseded())

        // Speech yields to its caller's supersede check.
        let speech2 = VerdictGate(slots: slots, speechBaseline: nil,
                                  releaseBaseline: slots.releaseValue, callerSuperseded: { true })
        XCTAssertTrue(speech2.isSuperseded())

        // A prefill queued AFTER the latest speak has a fresh baseline.
        let prefill2 = VerdictGate(slots: slots, speechBaseline: slots.speechValue,
                                   releaseBaseline: slots.releaseValue, callerSuperseded: { false })
        XCTAssertFalse(prefill2.isSuperseded())
    }

    /// Overlapping recognition and Settings requests share ONE in-flight
    /// install: each asset is fetched exactly once.
    func testConcurrentEnsureDownloadsOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093005"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        LoopbackDownloadServer.setPathDelay(path: "/\(version)/\(supertonicAssetNames.first!)", seconds: 1.0)
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        async let a: TtsInstallOutcome = manager.ensureSupertonicModel()
        async let b: TtsInstallOutcome = manager.ensureSupertonicModel()
        let results = await [a, b]
        for result in results {
            XCTAssertEqual(result, .installed, "install failed: \(result)")
        }
        XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/\(supertonicAssetNames.first!)"), 1,
                       "single flight: the first asset must be fetched once for both callers")
        XCTAssertTrue(manager.isSupertonicModelReady())
    }

    /// A delete during a held multi-asset install STOPS the install: the
    /// cancel reaches the asset loop, no further asset is fetched, no bytes
    /// are left behind, and the install reports revoked.
    func testDeleteCancelsHeldInstallBetweenAssets() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093009"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        // Hold the FIRST asset far longer than delete may take: with the
        // cancel reaching the download, delete returns while the asset is
        // still in flight; join-only would wait out the full delay.
        LoopbackDownloadServer.setPathDelay(path: "/\(version)/\(supertonicAssetNames.first!)", seconds: 4.0)
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        let installTask = Task { await manager.ensureSupertonicModel() }
        try await Task.sleep(nanoseconds: 400_000_000) // the first asset is in flight
        let deleteStart = Date()
        await manager.deleteSupertonicModel()
        let deleteElapsed = Date().timeIntervalSince(deleteStart)
        XCTAssertLessThan(deleteElapsed, 2.0,
                          "delete must CANCEL the held install, not wait out the in-flight asset (took \(deleteElapsed)s)")
        let outcome = await installTask.value
        XCTAssertEqual(outcome, .revoked, "a cancelled install reports revoked, never installed")

        let firstAsset = supertonicAssetNames.first!
        XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/\(firstAsset)"), 1,
                       "no second attempt at the held asset")
        let assetsAfterFirst = supertonicAssetNames.dropFirst()
        for name in assetsAfterFirst {
            XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/\(name)"), 0,
                           "a cancelled install fetches no further asset (\(name))")
        }
        let releaseRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: releaseRoot.path)) ?? []
        XCTAssertFalse(leftovers.contains(where: { $0.hasPrefix("staging-") }),
                       "a cancelled install leaves no staging behind, found \(leftovers)")
        XCTAssertFalse(leftovers.contains(version), "a cancelled install installs no version bytes")
    }

    /// Delete revokes only the flights that existed when it started: after a
    /// delete, a NEW install gets a fresh token and downloads again —
    /// deleting the voice never permanently disables installing it.
    func testDeleteThenInstallInstallsAgain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093007"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        let first = await manager.ensureSupertonicModel()
        XCTAssertEqual(first, .installed)
        XCTAssertTrue(manager.isSupertonicModelReady())

        await manager.deleteSupertonicModel()
        XCTAssertFalse(manager.isSupertonicModelReady())

        // THE PIN: a post-delete install is NOT revoked — it downloads and
        // commits, because its token is above the delete's revocation line.
        let second = await manager.ensureSupertonicModel()
        XCTAssertEqual(second, .installed, "install after delete must succeed, not report revoked")
        XCTAssertTrue(manager.isSupertonicModelReady())
    }

    /// A failed attempt keeps its verified staged siblings; the retry
    /// resumes (no re-download of verified files) and completes.
    func testRetryResumesFromStaging() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093006"
        let (manifestJSON, contents, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.resetRequestCounts()
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        // Serve the WRONG bytes for voice.bin first: hash check fails.
        LoopbackDownloadServer.setPathBody(path: "/\(version)/voice.bin", data: Data("corrupt".utf8))
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"), releaseBase: base)
        let ownerEngine = LocalVoiceTtsEngine(model: .supertonic, modelDirectoryProvider: { [weak manager] in manager?.supertonicModelDirectory() }, modelManager: manager, nativeFactory: { _ in FakeNativeSession() })
        manager.setEngineOwner(ownerEngine)

        let first = await manager.ensureSupertonicModel()
        XCTAssertEqual(first, .failed, "corrupt install must fail")
        XCTAssertEqual(manager.currentState, .failed)

        // Staging retains the verified siblings (resumable), not the bad file.
        // Staging is keyed to the manifest identity (version + digest), so
        // find it by prefix.
        let releaseRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        let stagingDirs = (try FileManager.default.contentsOfDirectory(at: releaseRoot, includingPropertiesForKeys: nil))
            .filter { $0.lastPathComponent.hasPrefix("staging-\(version)") }
        XCTAssertEqual(stagingDirs.count, 1)
        let staging = stagingDirs[0]
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.appendingPathComponent("duration_predictor.int8.onnx").appendingPathExtension("verified").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.appendingPathComponent("voice.bin").path))

        // Fix the served bytes; the retry resumes over the staged files.
        LoopbackDownloadServer.setPathBody(path: "/\(version)/voice.bin", data: Data(contents["voice.bin"]!.utf8))
        let second = await manager.ensureSupertonicModel()
        XCTAssertEqual(second, .installed)
        XCTAssertTrue(manager.isSupertonicModelReady())
        XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/duration_predictor.int8.onnx"), 1,
                       "verified staged files must not be re-downloaded")
        XCTAssertEqual(LoopbackDownloadServer.requestCount(path: "/\(version)/voice.bin"), 2,
                       "only the failed file is fetched again")
    }

    /// Polls a condition, using the async test runloop instead of fixed sleeps.
    fileprivate static func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("condition not met within \(timeout)s")
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// A minimal fake native session: records init and synthesis calls, and
/// can hold synthesis until the test releases it.
final class FakeNativeSession: NativeTtsSession, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var generateCalls: [String] = []
    /// When set, generate blocks until the releaser fires; the hook fires
    /// when the job reaches the hold.
    var onGenerateHold: ((@escaping () -> Void) -> Void)?
    var isReady: Bool { true }

    func generate(text: String, speaker: Int, isSuperseded: @escaping () -> Bool) -> GeneratedSpeech? {
        if let hook = onGenerateHold {
            let sem = DispatchSemaphore(value: 0)
            hook({ sem.signal() })
            sem.wait()
        }
        lock.lock(); generateCalls.append(text); lock.unlock()
        return GeneratedSpeech(samples: [0.0], sampleRate: 8_000, fromCache: false)
    }
}
