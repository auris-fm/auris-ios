import CryptoKit
import XCTest
@testable import podcasts

/// The launch download's status: the router LFM rides the plan, every file has a declared
/// size, Ready is disk-backed, and the background-session relaunch contract holds.
final class OnboardingDownloadStatusTests: XCTestCase {

    private var root: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("StatusTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func releaseJSON(modelBytes: Int64 = 247_000_000, classifierBytes: Int = 2_000_000,
                             labelMapBytes: Int = 30_000) -> String {
        """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":\(modelBytes),"sha256":"\(Self.sha256Hex(Data("router".utf8)))"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":\(classifierBytes),"sha256":"\(Self.sha256Hex(Data("classifier".utf8)))"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":\(labelMapBytes),"sha256":"\(Self.sha256Hex(Data("labels".utf8)))"}},
         "router_input_format":"english_v1"}
        """
    }

    private func release(modelBytes: Int64 = 247_000_000) throws -> LfmRelease {
        try parseLfmManifest(releaseJSON(modelBytes: modelBytes))
    }

    @MainActor
    func test_plan_includesTheRouterLfmFiles() throws {
        let plan = try XCTUnwrap(OnboardingVoicePlanProvider.plan(languageCode: "zh", modelsRoot: root, lfmRelease: release()))
        let names = plan.files.map(\.name)
        XCTAssertTrue(names.contains("function-call/model.gguf"), "the router rides the launch plan")
        XCTAssertTrue(names.contains("sensevoice-model/model.int8.onnx"))
        XCTAssertGreaterThan(plan.totalBytes, 400_000_000, "the free-space gate sees the full ~486 MB")
    }

    @MainActor
    func test_declaredSizes_coverEveryPinnedBackendFile() throws {
        for language in ["en", "zh", "ja", "ko", "yue"] {
            let backend = SenseVoiceBackend(modelDir: "").requiredModel
            for file in backend.files {
                XCTAssertTrue(Self.hasDeclaredSize(file.filename), "no declared size for \(file.filename) (\(language))")
            }
        }
        for language in ["de", "es", "fr"] {
            let backend = CanaryFlashBackend(modelDir: "", srcLang: language).requiredModel
            for file in backend.files {
                XCTAssertTrue(Self.hasDeclaredSize(file.filename), "no declared size for \(file.filename) (\(language))")
            }
        }
    }

    @MainActor
    func test_diskBackedReady_survivesRestart_withoutDownloading() async throws {
        let target = root
        let payload = Data("seeded-router".utf8)
        let sha = Self.sha256Hex(payload)
        let plan = ModelDownloadPlan(files: [
            ModelDownloadPlan.File(
                name: "function-call/model.gguf",
                bytes: UInt64(payload.count),
                url: URL(string: "https://example.invalid/model.gguf")!,
                sha256: sha
            ),
        ])
        try FileManager.default.createDirectory(at: target.appendingPathComponent("function-call"), withIntermediateDirectories: true)
        try payload.write(to: target.appendingPathComponent("function-call/model.gguf"))

        let status = OnboardingDownloadStatus(modelsRoot: target)
        let downloader = CountingDownloader(result: .success(()))
        await status.startWithPlan(plan, downloader: downloader)
        // @Published state lands on the main actor; give it a beat, then settle.
        for _ in 0..<50 where status.state == .idle { await Task.yield() }
        XCTAssertEqual(downloader.startedFiles.count, 0, "a seeded, verified plan never downloads")
        XCTAssertEqual(status.state, .ready, "Ready comes from disk, not from a fresh download")
        XCTAssertTrue(status.isReadyFromDisk())
    }

    @MainActor
    func test_backgroundSessionRelaunch_completesOnlyAfterOurEvents() {
        let status = OnboardingDownloadStatus(modelsRoot: root)
        var completed = false
        let finished = expectation(description: "system completion fires")
        status.handleBackgroundSession(
            identifier: BackgroundModelFileTransport.sessionIdentifier,
            completionHandler: {
                completed = true
                finished.fulfill()
            }
        )
        XCTAssertFalse(completed, "our session's completion waits for the events")
        status.backgroundSessionEventsFinished()
        waitForExpectations(timeout: 2) { _ in
            XCTAssertTrue(completed, "after the session's events are done, the system's handler fires")
        }

        var foreignCompleted = false
        status.handleBackgroundSession(identifier: "com.other.session", completionHandler: { foreignCompleted = true })
        XCTAssertTrue(foreignCompleted, "someone else's session completes immediately")
    }

    @MainActor
    func test_backgroundSessionRelaunch_systemHandlerInvokedExactlyOnce_underConcurrentFinish() {
        let status = OnboardingDownloadStatus(modelsRoot: root)
        let exp = expectation(description: "system completion")
        exp.assertForOverFulfill = true
        let lock = NSLock()
        var calls = 0
        var handlerThread: Thread?
        status.handleBackgroundSession(
            identifier: BackgroundModelFileTransport.sessionIdentifier,
            completionHandler: {
                lock.lock()
                calls += 1
                handlerThread = Thread.current
                lock.unlock()
                exp.fulfill()
            }
        )
        let group = DispatchGroup()
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                status.backgroundSessionEventsFinished()
                group.leave()
            }
        }
        group.wait()
        waitForExpectations(timeout: 2)
        XCTAssertEqual(calls, 1, "the system's completion handler must fire exactly once")
        XCTAssertEqual(handlerThread, Thread.main,
                       "the completion must be invoked on a single fixed thread (main), so concurrent finish paths can never overlap")
    }

    @MainActor
    func test_retry_afterManifestFailure_reRunsBegin() async throws {
        let root = self.root
        var calls = 0
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in
                calls += 1
                throw URLError(.timedOut)
            },
            manifestRetryDelayNanos: 1_000_000,
            // Hermetic: the test host's container may hold a real cached release from an
            // earlier full install; this scenario must fail without a manifest.
            cachedLfmReleaseProvider: { nil }
        )
        status.startAtLaunch()
        for _ in 0..<150 {
            try await Task.sleep(nanoseconds: 20_000_000)
            if case .failed = status.state { break }
        }
        guard case .failed = status.state else { return XCTFail("expected failed state, got \(status.state)") }
        let afterFirstBegin = calls
        XCTAssertGreaterThanOrEqual(afterFirstBegin, 3, "the first begin exhausted its manifest attempts")
        status.retry()
        for _ in 0..<150 where calls < afterFirstBegin + 3 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertGreaterThanOrEqual(calls, afterFirstBegin + 3,
                                    "retry with no scheduler re-runs begin (three fresh manifest attempts)")
        guard case .failed = status.state else { return XCTFail("state should still be failed, got \(status.state)") }
    }

    // MARK: - finish-before-store never loses the completion handler

    @MainActor
    func test_backgroundSession_eventsFinishBeforeStore_completionStillFires() async throws {
        let status = OnboardingDownloadStatus(modelsRoot: root)
        let fired = Locked(false)
        status.backgroundSessionEventsFinished()
        status.handleBackgroundSession(identifier: BackgroundModelFileTransport.sessionIdentifier) {
            fired.set(true)
        }
        for _ in 0..<200 where !fired.get() { await Task.yield() }
        XCTAssertTrue(fired.get(), "a finish landing before the store must complete the handler at store time")
    }

    @MainActor
    func test_backgroundSession_eventsFinishAfterStore_completionFiresOnce() async throws {
        let status = OnboardingDownloadStatus(modelsRoot: root)
        let fired = Locked(false)
        status.handleBackgroundSession(identifier: BackgroundModelFileTransport.sessionIdentifier) {
            fired.set(true)
        }
        status.backgroundSessionEventsFinished()
        for _ in 0..<200 where !fired.get() { await Task.yield() }
        XCTAssertTrue(fired.get())
    }

    // MARK: - unbuildable plans fail to .failed (bad/unpinned manifest entries)

    @MainActor
    func test_begin_unpinnedAsset_stateIsFailed() async throws {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":""},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in Data(json.utf8) },
            languageOverride: "zh"
        )
        await status.retryAndWait()
        guard case .failed = status.state else {
            return XCTFail("an unpinned asset must fail to .failed, got \(status.state)")
        }
    }

    @MainActor
    func test_begin_unbuildablePlan_stateIsFailed() async throws {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"not a url at all","bytes":10,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in Data(json.utf8) },
            languageOverride: "zh"
        )
        await status.retryAndWait()
        guard case .failed = status.state else {
            return XCTFail("a bad URL must fail to .failed, got \(status.state)")
        }
    }

    // MARK: - an unsupported language is not a failure

    /// A language with no voice support (e.g. `it`) builds no plan — nothing
    /// downloads there. That is not a failure: `.failed` renders "Download
    /// failed" with a Retry that can never succeed. The state must stay idle.
    @MainActor
    func test_begin_unsupportedLanguage_staysIdle_notFailed() async throws {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in Data(json.utf8) },
            languageOverride: "it" // no voice support: no plan, no download, no failure
        )
        await status.retryAndWait()
        XCTAssertEqual(status.state, .idle,
                       "an unsupported language must not end in .failed — the Retry would never succeed")
    }

    /// Below iOS 26 a translating language (zh/ja/ko/yue) is not supported on the phone at all:
    /// nothing downloads at launch, the same as any other unsupported language (spec ruling).
    @MainActor
    func test_begin_translatingLanguageOnAPlatformThatCannotTranslate_staysIdle() async throws {
        VoiceLanguages.canTranslate = false
        defer { VoiceLanguages.canTranslate = VoiceLanguages.platformCanTranslate }
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in Data(json.utf8) },
            languageOverride: "zh"
        )
        await status.retryAndWait()
        XCTAssertEqual(status.state, .idle,
                       "a zh phone below iOS 26 is not supported by voice: no plan, no download, no failure")
    }

    /// A stale failure must not survive a language switch to an unsupported code:
    /// the guard clears the state explicitly, so "Download failed" and its dead
    /// Retry leave the screen when the begin lands on a language with no plan.
    @MainActor
    func test_retry_languageSwitchedToUnsupported_clearsAFailedState() async throws {
        let language = Locked("zh")
        // A router asset whose URL is unusable: the plan cannot be built, so the
        // begin settles in `.failed` deterministically (no network, no long retries).
        let badRelease = LfmRelease(
            version: "v9",
            quant: "q8",
            requiredAssets: [
                LfmAsset(name: "model.gguf", url: "not a url at all", bytes: 10, sha256: String(repeating: "0", count: 64)),
            ],
            routerInputFormat: .englishV1
        )
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in throw URLError(.badServerResponse) },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: FailingTransport(),
            cachedLfmReleaseProvider: { badRelease },
            chosenLanguageProvider: { language.get() }
        )
        await status.retryAndWait()
        for _ in 0..<500 {
            if case .failed = status.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .failed = status.state else {
            return XCTFail("a failing manifest for a supported language must fail, got \(status.state)")
        }
        language.set("it")
        await status.retryAndWait()
        XCTAssertEqual(status.state, .idle,
                       "the unsupported-language begin must clear the stale failure, not keep it")
    }

    /// Fails every byte fetch at once: a supported language's plan that was started
    /// must fail WITHOUT reaching the network, so the test stays local and fast.
    final class FailingTransport: ModelFileTransport {
        func fetchToTemporary(url: URL) async throws -> URL {
            throw URLError(.badServerResponse)
        }
    }

    // MARK: - begin() runs once even under concurrent retries

    @MainActor
    func test_retry_concurrentCalls_fetchManifestOnce() async throws {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"0000000000000000000000000000000000000000000000000000000000000000"}},
         "router_input_format":"english_v1"}
        """
        let fetches = Locked(0)
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in
                fetches.mutate { $0 += 1 }
                // A real fetch always suspends; force that interleaving point so the
                // second retry really overlaps the first begin().
                try? await Task.sleep(nanoseconds: 50_000_000)
                return Data(json.utf8)
            },
            languageOverride: "xx" // no voice support: the begin leaves the state idle
        )
        async let a: Void = status.retryAndWait()
        async let b: Void = status.retryAndWait()
        _ = await (a, b)
        XCTAssertEqual(fetches.get(), 1, "concurrent retries must run begin() once")
        XCTAssertEqual(status.state, .idle,
                       "an unsupported language is not a failure — the begin leaves the state idle")
    }
    @MainActor
    func test_backgroundSession_twoWakeCycles_flagIsConsumed() async throws {
        let status = OnboardingDownloadStatus(modelsRoot: root)
        // Cycle 1: events finish before the store — the handler fires immediately.
        let fired1 = Locked(false)
        status.backgroundSessionEventsFinished()
        // Let the events-finished hop actually run before the store: this test is on the
        // main actor, and without a yield the store would win the ordering by accident.
        for _ in 0..<200 { await Task.yield() }
        status.handleBackgroundSession(identifier: BackgroundModelFileTransport.sessionIdentifier) {
            fired1.set(true)
        }
        XCTAssertTrue(fired1.get(), "cycle 1: a finish that landed before the store completes at store time")

        // Cycle 2: the handler is stored first — it must fire only after THIS wake's
        // events finish. A stale flag must not complete it early.
        let fired2 = Locked(false)
        status.handleBackgroundSession(identifier: BackgroundModelFileTransport.sessionIdentifier) {
            fired2.set(true)
        }
        XCTAssertFalse(fired2.get(), "cycle 2 must wait for its own events, not a stale flag")
        status.backgroundSessionEventsFinished()
        for _ in 0..<200 where !fired2.get() { await Task.yield() }
        XCTAssertTrue(fired2.get())
    }

    // MARK: - helpers

    static func hasDeclaredSize(_ filename: String) -> Bool {
        // Mirrors OnboardingVoicePlanProvider.declaredBytes via the public plan builders.
        for language in ["en", "de"] {
            guard let plan = OnboardingVoicePlanProvider.plan(
                languageCode: language,
                modelsRoot: FileManager.default.temporaryDirectory,
                lfmRelease: nil
            ) else { continue }
            if plan.files.contains(where: { $0.name.hasSuffix("/" + filename) && $0.bytes != 10_000_000 }) {
                return true
            }
        }
        return false
    }

    static func sha256Hex(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}



/// Minimal thread-safe box for callbacks that hop actors.
final class Locked<Value> {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ v: Value) { lock.withLock { value = v } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&value) } }
}

// MARK: Choose-during-fetch

extension OnboardingDownloadStatusTests {
    /// The launch begin() can sit in manifest retries for ~9 s. A choice made during
    /// that window must shape THIS launch's plan, not wait for the next one.
    @MainActor
    func test_chooseDuringManifestFetch_planIsBuiltForTheChosenLanguage() async throws {
        let release = try release()
        let entered = ManifestFetchSignal()
        let gate = ManifestHoldGate()
        var chosen: String?
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":10,"sha256":"\(Self.sha256Hex(Data("router".utf8)))"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":5,"sha256":"\(Self.sha256Hex(Data("classifier".utf8)))"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":5,"sha256":"\(Self.sha256Hex(Data("labels".utf8)))"}},
         "router_input_format":"english_v1"}
        """
        // The spy transport records which files the plan actually starts fetching:
        // the chosen language's plan is identified by its files, not by any
        // test-only state on the status.
        let transport = RecordingTransport()
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            manifestData: { _ in
                await entered.set()
                await gate.hold()
                return Data(json.utf8)
            },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: transport,
            cachedLfmReleaseProvider: { release },
            chosenLanguageProvider: { chosen }
        )
        status.startAtLaunch()
        for _ in 0..<100 { await ManifestHoldGate.sleep(0.02); if await entered.get() { break } }
        // The tap lands while the manifest fetch is still held.
        status.startForChosenLanguage("en")
        chosen = "en"
        await gate.open()
        let enPlan = OnboardingVoicePlanProvider.plan(languageCode: "en", modelsRoot: root, lfmRelease: release)
        let enNames = Set((enPlan?.files ?? []).map { ($0.name as NSString).lastPathComponent })
        var fetched: Set<String> = []
        for _ in 0..<300 {
            await ManifestHoldGate.sleep(0.02)
            fetched = await transport.fetchedFileNames()
            if !enNames.isDisjoint(with: fetched) { break }
        }
        XCTAssertFalse(enNames.isDisjoint(with: fetched),
                       "the choice made mid-fetch shaped this launch's plan: expected one of \(enNames), fetched \(fetched)")
    }

    /// A choice that lands while a LAUNCH begin is in flight must not be lost: the launch
    /// begin does not rerun for a concurrent retry, but the queued choice is consumed by
    /// running the begin once more after it settles.
    @MainActor
    func test_choiceDuringLaunchBegin_isRerunAfterItSettles() async throws {
        let target = root
        let json = releaseJSON(modelBytes: 6, classifierBytes: 10, labelMapBytes: 6)
        let transport = StubByURL(contentsByURL: [
            URL(string: "https://download.auris.fm/function-call/v9/model.gguf")!: Data("router".utf8),
            URL(string: "https://download.auris.fm/function-call/v9/classifier.bin")!: Data("classifier".utf8),
            URL(string: "https://download.auris.fm/function-call/v9/label_map.json")!: Data("labels".utf8),
        ], failFirstFetchOf: URL(string: "https://example.invalid/never")!)
        let fetches = Locked(0)
        let entered = ManifestFetchSignal()
        let gate = ManifestHoldGate()
        var chosen: String?
        let status = OnboardingDownloadStatus(
            modelsRoot: target,
            manifestData: { _ in
                fetches.mutate { $0 += 1 }
                if fetches.get() == 1 {
                    await entered.set()
                    await gate.hold()
                }
                return Data(json.utf8)
            },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: transport,
            cachedLfmReleaseProvider: { nil },
            chosenLanguageProvider: { chosen },
            planProvider: routerOnlyPlan
        )
        status.startAtLaunch()
        for _ in 0..<100 { await ManifestHoldGate.sleep(0.02); if await entered.get() { break } }
        // The choice lands while the launch begin's manifest fetch is still held.
        chosen = "en"
        status.startForChosenLanguage("en")
        await gate.open()
        for _ in 0..<300 where fetches.get() < 2 {
            await ManifestHoldGate.sleep(0.02)
        }
        XCTAssertEqual(fetches.get(), 2, "the queued choice reran the begin after the launch begin settled")
    }

    // MARK: - disk-backed Ready needs the router release and the chosen language

    @MainActor
    func test_readyFromDisk_isFalseWhenNoRouterReleaseIsKnown() {
        // First launch of a fresh install: no process has written the router manifest yet.
        // The ASR files may be verified, but without a known router release there is no plan
        // that covers the router — and reading ready here would spend the one-time guided
        // first try on a phone that cannot route anything.
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            cachedLfmReleaseProvider: { nil },
            chosenLanguageProvider: { "en" }
        )
        XCTAssertNil(status.cachedPlan(), "no router release → no plan to read Ready from")
        XCTAssertFalse(status.isReadyFromDisk())
    }

    @MainActor
    func test_cachedPlan_usesTheChosenLanguage_notThePhoneLocale() throws {
        let status = OnboardingDownloadStatus(
            modelsRoot: root,
            cachedLfmReleaseProvider: { try? self.release() },
            chosenLanguageProvider: { "de" }
        )
        let plan = try XCTUnwrap(status.cachedPlan())
        let names = plan.files.map(\.name)
        XCTAssertTrue(names.contains("canary-flash-model/encoder.int8.onnx"),
                      "the chosen language's backend is planned, whatever the phone locale is: \(names)")
        XCTAssertFalse(names.contains { $0.hasPrefix("sensevoice-model/") },
                       "the phone's own language must not leak into the plan: \(names)")
        XCTAssertTrue(names.contains("function-call/model.gguf"), "the router rides the plan")
    }

    /// The whole launch path: the manifest is fetched, the plan installs the router's files,
    /// and the router manifest it pinned is persisted on Ready. A new process (no manifest
    /// fetch, no transport) then reads Ready from disk alone — the scenario that used to read
    /// ready with no router, or offline stay falsely ready all session.
    @MainActor
    func test_planReady_persistsTheRouterManifest_soRelaunchReadsReadyWithoutFetching() async throws {
        let target = root
        let json = releaseJSON(modelBytes: 6, classifierBytes: 10, labelMapBytes: 6)
        let routerURL = URL(string: "https://download.auris.fm/function-call/v9/model.gguf")!
        let classifierURL = URL(string: "https://download.auris.fm/function-call/v9/classifier.bin")!
        let labelMapURL = URL(string: "https://download.auris.fm/function-call/v9/label_map.json")!
        let transport = StubByURL(contentsByURL: [
            routerURL: Data("router".utf8),
            classifierURL: Data("classifier".utf8),
            labelMapURL: Data("labels".utf8),
        ], failFirstFetchOf: URL(string: "https://example.invalid/never")!)
        let manager = ModelManager(storageDir: target)
        let status = OnboardingDownloadStatus(
            modelsRoot: target,
            manifestData: { _ in Data(json.utf8) },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: transport,
            cachedLfmReleaseProvider: { manager.cachedLfmRelease() },
            chosenLanguageProvider: { "en" },
            planProvider: routerOnlyPlan
        )
        XCTAssertNil(manager.cachedLfmRelease(), "premise: no router manifest on disk before the plan")

        status.startAtLaunch()
        for _ in 0..<300 where status.state != .ready {
            await ManifestHoldGate.sleep(0.02)
        }
        XCTAssertEqual(status.state, .ready, "the router-only plan must reach Ready")
        XCTAssertNotNil(manager.cachedLfmRelease(),
                        "the plan that installed the router's files persisted the manifest that pins them")

        // Relaunch: a new process that cannot fetch and has no transport.
        let relaunched = OnboardingDownloadStatus(
            modelsRoot: target,
            manifestData: { _ in throw URLError(.notConnectedToInternet) },
            manifestRetryDelayNanos: 1_000_000,
            cachedLfmReleaseProvider: { manager.cachedLfmRelease() },
            chosenLanguageProvider: { "en" },
            planProvider: routerOnlyPlan
        )
        XCTAssertTrue(relaunched.isReadyFromDisk(),
                      "a relaunch with the router installed and its manifest persisted reads Ready from disk")
    }
}

extension OnboardingDownloadStatusTests {
    /// Relaunch while a task is still in flight: the plan must ADOPT it, not fetch the
    /// file a second time. The reconnected task is not visible to `getAllTasks` until
    /// the re-presented session's pending events are delivered, so the plan waits for
    /// that settlement first (bounded) — a plan that enumerates before it starts a
    /// fresh 240 MB fetch next to the surviving one.
    @MainActor
    func test_relaunchWhileATaskIsInFlight_adoptsItInsteadOfFetchingAgain() async throws {
        let target = root
        let json = releaseJSON(modelBytes: 6, classifierBytes: 10, labelMapBytes: 6)
        let gguf = URL(string: "https://download.auris.fm/function-call/v9/model.gguf")!
        let classifier = URL(string: "https://download.auris.fm/function-call/v9/classifier.bin")!
        let labelMap = URL(string: "https://download.auris.fm/function-call/v9/label_map.json")!
        let transport = RelaunchTransport(inFlightURL: gguf, bytes: Data("router".utf8), served: [
            classifier: Data("classifier".utf8),
            labelMap: Data("labels".utf8),
        ])
        let manager = ModelManager(storageDir: target)
        let status = OnboardingDownloadStatus(
            modelsRoot: target,
            manifestData: { _ in Data(json.utf8) },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: transport,
            cachedLfmReleaseProvider: { manager.cachedLfmRelease() },
            chosenLanguageProvider: { "en" },
            planProvider: routerOnlyPlan
        )
        status.startAtLaunch()
        // The plan reaches Ready THROUGH the adopted file: the other two router files are
        // served, so a plan that never gets to the gguf cannot reach Ready either.
        for _ in 0..<300 where status.state != .ready {
            await ManifestHoldGate.sleep(0.02)
        }
        XCTAssertEqual(status.state, .ready, "the router plan settles Ready by adopting the in-flight gguf")
        let fetched = await transport.fetchCount(for: gguf)
        XCTAssertEqual(fetched, 0,
                       "the in-flight gguf was fetched \(fetched) time(s) instead of adopted")
        let adopted = await transport.adoptCount()
        XCTAssertEqual(adopted, 1, "the in-flight task was adopted exactly once")
        let awaited = await transport.awaitAdoptedCount()
        XCTAssertEqual(awaited, 1, "the adopted task's bytes were awaited and installed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("function-call/model.gguf").path),
                      "the adopted bytes are installed at the plan's destination")
    }
}

/// A transport whose in-flight task exists ONLY after the events settle: exactly the
/// relaunch race — the reconnected task is invisible to `getAllTasks` until the
/// re-presented session delivers its pending events. Every other URL is served from `served`.
private final class RelaunchTransport: ModelFileTransport {
    private let inFlightURL: URL
    private let bytes: Data
    private let served: [URL: Data]
    private let lock = NSLock()
    private var settled = false
    private var fetches = 0
    private var adoptions = 0
    private var awaits = 0

    init(inFlightURL: URL, bytes: Data, served: [URL: Data] = [:]) {
        self.inFlightURL = inFlightURL
        self.bytes = bytes
        self.served = served
    }

    func awaitSessionTaskListStable(timeout: TimeInterval) async {
        // The reconnection handshake lands here; only afterwards is the task visible.
        lock.withLock { settled = true }
    }

    func adoptInFlightTasks(matching urls: [URL]) async -> [URL: Int] {
        lock.lock(); let isSettled = settled; lock.unlock()
        guard isSettled, urls.contains(inFlightURL) else { return [:] }
        lock.withLock { adoptions += 1 }
        return [inFlightURL: 1]
    }

    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL {
        guard url == inFlightURL else { throw URLError(.unsupportedURL) }
        lock.withLock { awaits += 1 }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("adopted-\(UUID().uuidString)")
        try bytes.write(to: tmp)
        return tmp
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        lock.withLock { if url == inFlightURL { fetches += 1 } }
        guard let data = served[url] else { throw URLError(.unsupportedURL) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("served-\(UUID().uuidString)")
        try data.write(to: tmp)
        return tmp
    }

    func claimFinishedDownload(url: URL) async -> URL? { nil }
    func discardUnclaimedResults() async {}

    func fetchCount(for url: URL) async -> Int { lock.withLock { url == inFlightURL ? fetches : 0 } }
    func adoptCount() async -> Int { lock.withLock { adoptions } }
    func awaitAdoptedCount() async -> Int { lock.withLock { awaits } }
}

/// A plan of just the router's files. The real launch plan's backend files are hundreds of MB
/// of pinned assets a test cannot fabricate; the launch path around them is the same one.
private func routerOnlyPlan(language: String, root: URL, release: LfmRelease?) -> ModelDownloadPlan? {
    guard let release,
          let plan = OnboardingVoicePlanProvider.plan(languageCode: language, modelsRoot: root, lfmRelease: release)
    else { return nil }
    return ModelDownloadPlan(files: plan.files.filter { $0.name.hasPrefix("function-call/") })
}

/// Tiny helpers so the gate reads clearly; no test-only setters on production types.
/// Records the file names the scheduler asks the transport to fetch.
private final class RecordingTransport: ModelFileTransport {
    private let lock = NSLock()
    private var names: [String] = []

    func fetchToTemporary(url: URL) async throws -> URL {
        lock.lock(); names.append(url.lastPathComponent); lock.unlock()
        throw URLError(.unsupportedURL)
    }
    func adoptInFlightTasks(matching urls: [URL]) async -> [URL: Int] { [:] }
    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL { throw URLError(.unsupportedURL) }
    func claimFinishedDownload(url: URL) async -> URL? { nil }
    func discardUnclaimedResults() async {}

    func fetchedFileNames() async -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(names)
    }
}

actor ManifestFetchSignal {
    private var value = false
    func set() { value = true }
    func get() -> Bool { value }
}

actor ManifestHoldGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false

    func hold() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }

    static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

extension OnboardingDownloadStatusTests {
    /// The launch entry the app calls (`application(_:didFinishLaunchingWithOptions:)` →
    /// `startOnboardingModelDownload`): the plan starts from launch alone — no microphone
    /// permission, no VoiceControlService, no voice opted in — installs the router files
    /// and reaches Ready.
    @MainActor
    func test_appDelegateLaunch_startsThePlanWithoutAnyMicrophone() async throws {
        let target = root
        let json = releaseJSON(modelBytes: 6, classifierBytes: 10, labelMapBytes: 6)
        let transport = StubByURL(contentsByURL: [
            URL(string: "https://download.auris.fm/function-call/v9/model.gguf")!: Data("router".utf8),
            URL(string: "https://download.auris.fm/function-call/v9/classifier.bin")!: Data("classifier".utf8),
            URL(string: "https://download.auris.fm/function-call/v9/label_map.json")!: Data("labels".utf8),
        ], failFirstFetchOf: URL(string: "https://example.invalid/never")!)
        let status = OnboardingDownloadStatus(
            modelsRoot: target,
            manifestData: { _ in Data(json.utf8) },
            manifestRetryDelayNanos: 1_000_000,
            transportOverride: transport,
            cachedLfmReleaseProvider: { nil },
            chosenLanguageProvider: { "en" },
            planProvider: routerOnlyPlan
        )
        AppDelegate().startOnboardingModelDownload(status: status)
        for _ in 0..<300 where status.state != .ready {
            await ManifestHoldGate.sleep(0.02)
        }
        XCTAssertEqual(status.state, .ready, "the launch path downloads with no microphone involved")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("function-call/model.gguf").path))
    }
}
