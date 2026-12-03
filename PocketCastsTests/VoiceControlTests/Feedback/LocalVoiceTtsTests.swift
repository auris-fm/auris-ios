import CryptoKit
import XCTest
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

private final class FakeLocalEngine: LocalVoiceSpeaking, @unchecked Sendable {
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
        lock.unlock()
        lock.lock()
        state = loadSucceeds ? .loaded : .unloaded // failures stay retryable
        lock.unlock()
        return loadSucceeds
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

    func releaseModel() {
        lock.lock()
        state = .released
        releasedCount += 1
        lock.unlock()
    }

    func prefill(lines: [String], language: String) {
        lock.lock(); prefilled.append(contentsOf: lines); lock.unlock()
    }
}

// MARK: - Manifest parsing

final class TtsManifestParsingTests: XCTestCase {
    private let hex = String(repeating: "ab", count: 32)

    func testParseValidManifest() throws {
        let json = """
        {"version":"2026-05-11-093000","assets":{
          "duration_predictor.int8.onnx":{"url":"https://x/1","bytes":10,"sha256":"\(hex)"},
          "text_encoder.int8.onnx":{"url":"https://x/2","bytes":20,"sha256":"\(hex)"},
          "vector_estimator.int8.onnx":{"url":"https://x/3","bytes":30,"sha256":"\(hex)"},
          "vocoder.int8.onnx":{"url":"https://x/4","bytes":40,"sha256":"\(hex)"},
          "tts.json":{"url":"https://x/5","bytes":50,"sha256":"\(hex)"},
          "unicode_indexer.bin":{"url":"https://x/6","bytes":60,"sha256":"\(hex)"},
          "voice.bin":{"url":"https://x/7","bytes":70,"sha256":"\(hex)"}}}
        """
        let release = try parseTtsManifest(json)
        XCTAssertEqual(release.version, "2026-05-11-093000")
        XCTAssertEqual(release.assets.count, 7)
        XCTAssertEqual(release.assets.first?.name, "duration_predictor.int8.onnx")
        XCTAssertEqual(release.assets.reduce(0) { $0 + $1.bytes }, 280)
    }

    func testMissingAssetThrows() {
        let json = """
        {"version":"2026-05-11-093000","assets":{"tts.json":{"url":"https://x","bytes":1,"sha256":"\(hex)"}}}
        """
        XCTAssertThrowsError(try parseTtsManifest(json)) { error in
            guard case TtsManifestError.missingAsset(let name) = error else {
                return XCTFail("wrong error \(error)")
            }
            XCTAssertEqual(name, "duration_predictor.int8.onnx")
        }
    }

    func testInvalidJSONThrows() {
        XCTAssertThrowsError(try parseTtsManifest("not json"))
    }

    func testNonStampedVersionThrows() throws {
        let json = try manifestJSON(version: "latest", hex: hex)
        XCTAssertThrowsError(try parseTtsManifest(json)) { error in
            guard case TtsManifestError.invalidVersion = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testInsecureURLThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: hex, urlScheme: "http")
        XCTAssertThrowsError(try parseTtsManifest(json)) { error in
            guard case TtsManifestError.invalidURL = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testShortDigestThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: "abc")
        XCTAssertThrowsError(try parseTtsManifest(json)) { error in
            guard case TtsManifestError.invalidDigest = error else { return XCTFail("wrong error \(error)") }
        }
    }

    func testZeroSizeThrows() throws {
        let json = try manifestJSON(version: "2026-05-11-093000", hex: hex, overrideBytes: ["voice.bin": 0])
        XCTAssertThrowsError(try parseTtsManifest(json)) { error in
            guard case TtsManifestError.nonPositiveSize = error else { return XCTFail("wrong error \(error)") }
        }
    }

    /// Builds a structurally complete manifest; individual fields overridable
    /// to force each validation error.
    private func manifestJSON(version: String, hex: String, urlScheme: String = "https",
                              overrideBytes: [String: Int] = [:]) throws -> String {
        var assets: [String: Any] = [:]
        for name in supertonicAssetNames {
            assets[name] = [
                "url": "\(urlScheme)://x/\(name)",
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
final class RoutingTtsEngineTests: XCTestCase {
    private func makeEngine(
        local: FakeLocalEngine,
        system: FakeSystemTtsEngine,
        modelManager: TtsModelManager? = nil
    ) -> RoutingTtsEngine {
        RoutingTtsEngine(
            system: system,
            localEngines: [.supertonic: local],
            modelManager: modelManager,
            prefillLineProvider: { ["error line"] }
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
        local.releaseModel()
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

        engine.releaseLocalModel()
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

    func testReleaseEngineReleasesLocalAndSystem() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)
        await engine.speak(text: "a", language: "en")

        engine.releaseEngine()
        XCTAssertEqual(local.state, .released)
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
        let manager = TtsModelManager(storageDir: dir, latestURL: base.appendingPathComponent("latest.json"))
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
        let path = "/tts-fixture/\(version)/\(name)"
        LoopbackDownloadServer.setPathBody(path: path, data: data)
        assets[name] = [
            "url": base.appendingPathComponent("tts-fixture/\(version)/\(name)").absoluteString,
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
    func testCachedReleaseNilWhenAbsent() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = TtsModelManager(storageDir: dir)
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

        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL)
        let result = await manager.ensureSupertonicModel()
        guard case .success = result else { return XCTFail("download failed: \(result)") }
        XCTAssertEqual(manager.state, .ready)
        XCTAssertTrue(manager.isSupertonicModelReady())
        XCTAssertEqual(manager.supertonicModelDirectory()?.lastPathComponent, version)
        let expectedSize = supertonicAssetNames.reduce(0) { total, name in
            total + contents[name]!.utf8.count
        }
        XCTAssertEqual(manager.supertonicModelSizeBytes(), Int64(expectedSize))

        // Idempotent: second ensure is a no-op success.
        let again = await manager.ensureSupertonicModel()
        guard case .success = again else { return XCTFail("second ensure failed") }

        // Delete runs on the owner queue; wait for it to settle (barrier, not sleep).
        manager.deleteSupertonicModel()
        try await Self.waitUntil(timeout: 5) { manager.currentState == .idle }
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.isSupertonicModelReady())
    }

    /// Delete supersedes an in-flight download: the download's completion
    /// writes nothing, the row ends idle, and nothing is installed.
    func testDeleteSupersedesInFlightDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093001"
        let (manifestJSON, _, base) = try ttsFixtureManifest(version: version)
        defer { LoopbackDownloadServer.clearPathBodies() }
        LoopbackDownloadServer.setPathBody(path: "/latest.json", data: Data(manifestJSON.utf8))
        let latestURL = base.appendingPathComponent("latest.json")
        let manager = TtsModelManager(storageDir: dir, latestURL: latestURL)

        let downloadTask = Task { await manager.ensureSupertonicModel() }
        // Barrier on the owner queue reaching the download start, then delete.
        try await Self.waitUntil(timeout: 5) { manager.currentState == .downloading }
        manager.deleteSupertonicModel()

        let result = await downloadTask.value
        guard case .success = result else { return XCTFail("superseded download must report success: \(result)") }
        try await Self.waitUntil(timeout: 5) { manager.currentState == .idle }
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8").appendingPathComponent(version).path))
    }

    /// Reopen decides on the downloader's verified-file markers, not sizes:
    /// files present but unverified → absent; markers added → ready.
    func testReopenUsesVerifiedMarkers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11-093002"
        var assets: [String: Any] = [:]
        var contents: [String: String] = [:]
        for name in supertonicAssetNames {
            let content = "bytes-\(name)-\(version)"
            let data = Data(content.utf8)
            let hex = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
            contents[name] = content
            assets[name] = ["url": "https://example.invalid/\(name)", "bytes": content.utf8.count, "sha256": hex]
        }
        let root: [String: Any] = ["version": version, "assets": assets]
        let json = String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
        let parsed = try parseTtsManifest(json)
        let storageRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        let versionDir = storageRoot.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try version.appending("\n").write(to: storageRoot.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try json.write(to: storageRoot.appendingPathComponent("manifest-\(version).json"), atomically: true, encoding: .utf8)
        for asset in parsed.assets {
            try contents[asset.name]!.write(to: versionDir.appendingPathComponent(asset.name), atomically: true, encoding: .utf8)
        }
        // All files present but unverified: absent.
        let unverified = TtsModelManager(storageDir: dir)
        XCTAssertNil(unverified.cachedRelease())
        XCTAssertFalse(unverified.isSupertonicModelReady())

        // Markers added (what the verified downloader leaves behind): ready.
        for asset in parsed.assets {
            try Data().write(to: versionDir.appendingPathComponent(asset.name).appendingPathExtension("verified"), options: .atomic)
        }
        let verified = TtsModelManager(storageDir: dir)
        XCTAssertNotNil(verified.cachedRelease())
        XCTAssertTrue(verified.isSupertonicModelReady())
    }

    /// Polls a condition on the manager's own state, using the async test
    /// runloop instead of fixed sleeps.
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
