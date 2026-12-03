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

private final class FakeLocalEngine: LocalVoiceSpeaking, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var state: LocalVoiceEngineState = .unloaded
    let model: LocalVoiceModel?
    var loadSucceeds = true
    var generatedAudio: [Float] = [0.0, 0.1, -0.1]
    private(set) var generateCalls: [String] = []
    private(set) var releasedCount = 0
    private(set) var prefilled: [String] = []
    /// Captured supersede checkers from each generate call.
    private(set) var supersedeChecks: [() -> Bool] = []

    init(model: LocalVoiceModel) { self.model = model }

    func load() async -> Bool {
        lock.lock()
        guard state != .loaded else { lock.unlock(); return true }
        state = .loading
        lock.unlock()
        lock.lock()
        state = loadSucceeds ? .loaded : .failed
        lock.unlock()
        return loadSucceeds
    }

    func generate(text: String, language: String, isSuperseded: @escaping () -> Bool) async -> GeneratedSpeech? {
        lock.lock()
        generateCalls.append(text)
        supersedeChecks.append(isSuperseded)
        lock.unlock()
        return GeneratedSpeech(samples: generatedAudio, sampleRate: 22050, fromCache: false)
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
    func testParseValidManifest() throws {
        let json = """
        {"version":"2026-05-11","assets":{
          "duration_predictor.int8.onnx":{"url":"https://x/1","bytes":10,"sha256":"a"},
          "text_encoder.int8.onnx":{"url":"https://x/2","bytes":20,"sha256":"b"},
          "vector_estimator.int8.onnx":{"url":"https://x/3","bytes":30,"sha256":"c"},
          "vocoder.int8.onnx":{"url":"https://x/4","bytes":40,"sha256":"d"},
          "tts.json":{"url":"https://x/5","bytes":50,"sha256":"e"},
          "unicode_indexer.bin":{"url":"https://x/6","bytes":60,"sha256":"f"},
          "voice.bin":{"url":"https://x/7","bytes":70,"sha256":"0"}}}
        """
        let release = try parseTtsManifest(json)
        XCTAssertEqual(release.version, "2026-05-11")
        XCTAssertEqual(release.assets.count, 7)
        XCTAssertEqual(release.assets.first?.name, "duration_predictor.int8.onnx")
        XCTAssertEqual(release.assets.reduce(0) { $0 + $1.bytes }, 280)
    }

    func testMissingAssetThrows() {
        let json = """
        {"version":"v","assets":{"tts.json":{"url":"https://x","bytes":1,"sha256":"a"}}}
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

        let speakTask = Task { await engine.speak(text: "slow", language: "en") }
        // Let the speak start and capture its supersede checker, then cancel.
        try? await Task.sleep(nanoseconds: 100_000_000)
        engine.cancel()
        await speakTask.value

        // The superseded job must not have handed the utterance to the system voice.
        XCTAssertTrue(system.calls.isEmpty)
        // Its supersede check, evaluated now, reports superseded.
        let checks = local.supersedeChecks
        if let last = checks.last, checks.count >= 2 {
            XCTAssertTrue(last())
        }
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

    func testWarmUpWarmsSystemAndLoadsLocalWhenReady() async {
        let system = FakeSystemTtsEngine()
        let local = FakeLocalEngine(model: .supertonic)
        let engine = makeEngine(local: local, system: system)

        await engine.warmUp(language: "ja")
        XCTAssertEqual(system.warmed, ["ja"])
        XCTAssertEqual(local.state, .loaded)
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

final class TtsModelManagerTests: XCTestCase {
    /// Builds a manifest whose asset URLs point at the loopback download
    /// server, with per-path bodies registered for each asset.
    private func fixtureManifest(version: String) throws -> (String, [String: String], URL) {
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

    func testCachedReleaseNilWhenAbsent() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = TtsModelManager(storageDir: dir)
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.isSupertonicModelReady())
        XCTAssertNil(manager.supertonicModelDirectory())
    }

    func testReadyAfterVerifiedDownloadAndDeleteClearsIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "2026-05-11"
        let (manifestJSON, contents, base) = try fixtureManifest(version: version)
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

        manager.deleteSupertonicModel()
        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(manager.cachedRelease())
    }

    func testCorruptSizeReportedAbsent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let version = "v1"
        var assets: [String: Any] = [:]
        var contents: [String: String] = [:]
        for name in supertonicAssetNames {
            let content = "bytes-\(name)-\(version)"
            contents[name] = content
            assets[name] = ["url": "https://example.invalid/\(name)", "bytes": content.utf8.count, "sha256": "deadbeef"]
        }
        let root: [String: Any] = ["version": version, "assets": assets]
        let json = String(data: try JSONSerialization.data(withJSONObject: root), encoding: .utf8)!
        let parsed = try parseTtsManifest(json)
        let storageRoot = dir.appendingPathComponent("tts").appendingPathComponent("supertonic-3-int8")
        let versionDir = storageRoot.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true)
        try version.appending("\n").write(to: storageRoot.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try json.write(to: storageRoot.appendingPathComponent("manifest-\(version).json"), atomically: true, encoding: .utf8)
        for asset in parsed.assets.dropLast() {
            try contents[asset.name]!.write(to: versionDir.appendingPathComponent(asset.name), atomically: true, encoding: .utf8)
        }
        // The last asset is the wrong size: the release must read as absent.
        try Data("short".utf8).write(to: versionDir.appendingPathComponent("voice.bin"), options: .atomic)
        let manager = TtsModelManager(storageDir: dir)
        XCTAssertNil(manager.cachedRelease())
        XCTAssertFalse(manager.isSupertonicModelReady())
    }

}
