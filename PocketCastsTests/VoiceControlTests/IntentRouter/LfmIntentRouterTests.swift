import XCTest
import CryptoKit
import QuartzCore
@testable import podcasts

final class LfmIntentRouterTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfm-router-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func test_noMatch_returnsNoneAndResets() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "no_match:"
        let router = createRouter(inference: inference)

        let ready = await router.ensureReady()
        XCTAssertTrue(ready.isSuccess)

        let result = router.classify(transcript: "hello", utteranceId: "u-400")
        if case .none = result {
            // expected
        } else {
            XCTFail("expected .none, got \(result)")
        }
        XCTAssertEqual(inference.resetCount, 1)
    }

    func test_spanFailure_returnsNoneWithoutClassifying() async {
        let inference = FakeLfmInference()
        inference.tokenizeThrows = LfmInferenceError.userSpanNotFound
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()

        let result = router.classify(transcript: "pause", utteranceId: "u-400")
        if case .none = result {
            // expected
        } else {
            XCTFail("expected .none, got \(result)")
        }
        XCTAssertEqual(inference.classifyCount, 0)
    }

    func test_classifyFailure_returnsNoneWithoutGuessingTool() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = nil // the classify call throws
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()

        let result = router.classify(transcript: "pause", utteranceId: "u-400")
        if case .none = result {
            // expected
        } else {
            XCTFail("expected .none, got \(result)")
        }
    }

    func test_ensureReady_failsWhenNativeLoadFails() async {
        let inference = FakeLfmInference()
        inference.loadResult = false
        inference.lastErrorMessage = "invalid classifier.bin magic"
        // Fail-fast session for both manifest fetch and asset downloads: a
        // protocol that refuses every request offline, so the failure the test
        // needs does not depend on a real host answering (a timeout still
        // reaches the real network before it fails).
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingURLProtocol.self]
        let session = URLSession(configuration: config)
        let manager = ModelManager(
            storageDir: tempDir,
            downloader: ModelDownloader(),
            session: session
        )
        seedLfmAssets(manager: manager)
        let router = LfmIntentRouter(modelManager: manager, inference: inference)

        let result = await router.ensureReady()
        XCTAssertTrue(result.isFailure)
        XCTAssertFalse(router.isReady)
    }

    func test_pauseCommand_mapsToPlaybackPause() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "playback:pause"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()

        var metrics: RouterClassificationMetrics?
        router.onMetrics = { metrics = $0 }

        let result = router.classify(transcript: "pause", utteranceId: "u-400")
        if case .intent(let intent) = result, let playback = intent as? PlaybackIntent {
            XCTAssertEqual(playback, .pause)
        } else {
            XCTFail("expected PlaybackIntent.pause, got \(result)")
        }
        XCTAssertEqual(metrics?.outcome, "intent")
        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeIntent)
        XCTAssertEqual(metrics?.inputFormat, "english_v1")
        XCTAssertEqual(metrics?.translationKind, "none")
        XCTAssertNil(metrics?.failedStage)
        XCTAssertEqual(inference.resetCount, 1)
    }

    func test_classify_withoutEnsureReady_reportsRouterNotReady() {
        let inference = FakeLfmInference()
        let router = LfmIntentRouter(
            modelManager: ModelManager(storageDir: tempDir),
            inference: inference
        )
        var metrics: RouterClassificationMetrics?
        router.onMetrics = { metrics = $0 }
        let result = router.classify(transcript: "pause", utteranceId: "u-400")
        if case .none = result {
            // expected
        } else {
            XCTFail("expected .none, got \(result)")
        }
        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeNoIntent)
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageNotReady)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonModelNotLoaded)
        XCTAssertNil(metrics?.inputFormat, "format must be nil until a release is loaded")
    }

    func test_blankBeforeLoad_reportsNilInputFormat() async {
        let inference = FakeLfmInference()
        let router = LfmIntentRouter(
            modelManager: ModelManager(storageDir: tempDir),
            inference: inference
        )
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "   ", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageBlank)
        XCTAssertNil(metrics?.inputFormat)
    }

    func test_parseRepairFailure_emitsParseRepairStage() async {
        let inference = FakeLfmInference()
        // Empty tool → SlotExtractor returns nil (only early-exit nil path).
        inference.classifyLabel = ":"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageParseRepair)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonSlotExtractionFailed)
        XCTAssertEqual(metrics?.classifierLabel, ":")
        XCTAssertNotNil(metrics?.stageLatencies.tokenizeMs)
        XCTAssertNotNil(metrics?.stageLatencies.classifyMs)
        XCTAssertNotNil(metrics?.stageLatencies.parseRepairMs)
        XCTAssertNil(metrics?.stageLatencies.mapperDialogMs)
    }

    func test_slotFailure_emitsParseRepairStage() async {
        let inference = FakeLfmInference()
        // seek_to without a stated position is a slot failure — the request
        // defers before the mapper runs.
        inference.classifyLabel = "playback:seek_to"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageParseRepair)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonSlotExtractionFailed)
        XCTAssertNotNil(metrics?.stageLatencies.parseRepairMs)
        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeNoIntent)
    }

    func test_exception_emitsExceptionStage() async {
        let inference = FakeLfmInference()
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        router.testExceptionAfterTokenize = LfmInferenceError.notReady
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageException)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonInferenceException)
        XCTAssertNotNil(metrics?.stageLatencies.tokenizeMs)
        XCTAssertNil(metrics?.stageLatencies.classifyMs)
    }

    func test_diagnosticEmittedExactlyOnce_beforeReset() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "playback:pause"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var events: [String] = []
        router.onMetrics = { _ in events.append("diagnostic") }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        events.append(contentsOf: inference.eventLog)
        XCTAssertEqual(events, ["diagnostic", "reset"])
        XCTAssertEqual(inference.resetCount, 1)
    }

    func test_success_includesPerStageLatencies() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "playback:pause"
        var tick: CFTimeInterval = 10.0
        let router = createRouter(inference: inference, now: {
            let value = tick
            tick += 0.01
            return value
        })
        _ = await router.ensureReady()
        var stepped: RouterStageDiagnostic?
        router.onMetrics = { stepped = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")

        XCTAssertEqual(stepped?.finalOutcome, RouterStageDiagnostic.outcomeIntent)
        XCTAssertNotNil(stepped?.stageLatencies.tokenizeMs)
        XCTAssertNotNil(stepped?.stageLatencies.classifyMs)
        XCTAssertNotNil(stepped?.stageLatencies.parseRepairMs)
        XCTAssertNotNil(stepped?.stageLatencies.mapperDialogMs)
        XCTAssertGreaterThan(stepped?.totalLatencyMs ?? 0, 0)
    }

    func test_noMatch_emitsBoundedDiagnostic() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "no_match:"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }

        let input = IntentRoutingInput(
            sourceTranscript: "倒回去3分钟。",
            sourceLanguage: "zh",
            routerTranscript: "Go back to 3 minutes.",
            translationKind: .platform,
            selection: nil,
            utteranceId: "u-701")
        _ = router.classify(input: input)

        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeNoIntent)
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageNoMatch)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonNoMatch)
        XCTAssertEqual(metrics?.sourceLanguage, "zh")
        XCTAssertEqual(metrics?.translationKind, "platform")
        XCTAssertEqual(metrics?.classifierLabel, "no_match:")
        XCTAssertEqual(metrics?.inputFormat, "english_v1")
        // Privacy: diagnostic must not echo transcripts.
        let mirror = String(describing: metrics!)
        XCTAssertFalse(mirror.contains("倒回去"))
        XCTAssertFalse(mirror.contains("Go back"))
    }

    func test_spanFailure_emitsTokenizeStage() async {
        let inference = FakeLfmInference()
        inference.tokenizeThrows = LfmInferenceError.userSpanNotFound
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageTokenize)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonTokenizeFailed)
        XCTAssertEqual(inference.classifyCount, 0)
    }

    /// A slot failure defers: no extracted call, no no_match — the request
    /// goes to the cloud with the preserved transcript.
    func test_slotFailure_defersWithSlotExtractionStage() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "playback:seek_relative"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "when this ends, rewind ten seconds", utteranceId: "u-400")
        if case .none = router.classify(transcript: "when this ends, rewind ten seconds", utteranceId: "u-401") {
            // expected
        } else {
            XCTFail("a slot failure defers")
        }
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageParseRepair)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonSlotExtractionFailed)
        XCTAssertEqual(metrics?.classifierLabel, "playback:seek_relative")
    }

    func test_blankTranscript_emitsBlankStage() async {
        let inference = FakeLfmInference()
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "   ", utteranceId: "u-400")
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageBlank)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonBlankTranscript)
        XCTAssertEqual(metrics?.inputFormat, "english_v1")
    }

    func test_unknownInputFormat_bundleNotReady() {
        let labelMap = #"{"labels":["playback:pause"]}"#
        seedLfmAssets(manager: ModelManager(storageDir: tempDir), format: "source_v1", labelMap: labelMap)
        let manager = ModelManager(storageDir: tempDir)
        XCTAssertEqual(manager.lfmRouterInputFormat(), .sourceV1)
        XCTAssertFalse(manager.isLfmModelReady())
    }

    func test_explicitEnglishV1_reachesDiagnostics() async {
        let inference = FakeLfmInference()
        inference.classifyLabel = "playback:pause"
        let manager = ModelManager(storageDir: tempDir)
        seedLfmAssets(manager: manager, format: "english_v1")
        let router = LfmIntentRouter(modelManager: manager, inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        _ = router.classify(transcript: "pause", utteranceId: "u-400")
        XCTAssertEqual(metrics?.inputFormat, "english_v1")
        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeIntent)
    }

    func test_usedModelIsReportedBeforeHeldInference() async {
        let inference = FakeLfmInference()
        let router = createRouter(inference: inference)
        let ready = await router.ensureReady()
        XCTAssertTrue(ready.isSuccess)
        let entered = expectation(description: "first inference operation held")
        let release = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var used: VoiceSharingContributionEncoder.ModelRef?
        var first = true
        var released = false
        inference.onTokenize = {
            if first {
                first = false
                entered.fulfill()
                released = release.wait(timeout: .now() + 2) == .success
            }
        }
        let pending = Task.detached {
            router.classify(input: .english(transcript: "pause", utteranceId: UUID().uuidString)) { identity in
                stateLock.withLock { used = identity }
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let frozen = stateLock.withLock { used }
        XCTAssertEqual(frozen?.version, "2026-06-21-143005")
        release.signal()
        _ = await pending.value
        XCTAssertTrue(released)
        XCTAssertEqual(stateLock.withLock { used }, frozen)
    }

#if DEBUG
    func test_loadedButUnsupportedFormatDoesNotClaimModelUse() async {
        let original = RouterInputFormat.benchmarkGateOpen
        defer { RouterInputFormat.benchmarkGateOpen = original }
        RouterInputFormat.benchmarkGateOpen = true
        let manager = ModelManager(storageDir: tempDir)
        seedLfmAssets(manager: manager, format: "dual_v1")
        let inference = FakeLfmInference()
        let router = LfmIntentRouter(modelManager: manager, inference: inference)
        let ready = await router.ensureReady()
        XCTAssertTrue(ready.isSuccess)
        RouterInputFormat.benchmarkGateOpen = false
        var reports: [VoiceSharingContributionEncoder.ModelRef?] = []
        var tokenizeCount = 0
        inference.onTokenize = { tokenizeCount += 1 }
        _ = router.classify(input: .english(transcript: "pause", utteranceId: UUID().uuidString)) { reports.append($0) }
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first.flatMap { $0 })
        XCTAssertEqual(tokenizeCount, 0)
        XCTAssertEqual(inference.classifyCount, 0)
    }
#endif

    func test_mapperRejectedCall_reportsMapperDialogStage() async {
        // An action the extractor accepts but the mapper has no case for
        // (e.g. a label the schema no longer carries) reaches the mapper and
        // is rejected there: the diagnostic must name the mapper/dialog
        // stage, not parse_repair.
        let inference = FakeLfmInference()
        inference.classifyLabel = "chapter:jump"
        let router = createRouter(inference: inference)
        _ = await router.ensureReady()
        var metrics: RouterStageDiagnostic?
        router.onMetrics = { metrics = $0 }
        let result = router.classify(transcript: "next chapter", utteranceId: "u-900")

        if case .none = result {} else { XCTFail("expected .none") }
        XCTAssertEqual(metrics?.finalOutcome, RouterStageDiagnostic.outcomeNoIntent)
        XCTAssertEqual(metrics?.failedStage, RouterStageDiagnostic.stageMapperDialog)
        XCTAssertEqual(metrics?.reason, RouterStageDiagnostic.reasonMapperOrDialogFailed)
    }

    func test_lastUserTokenSpan_pointsAtTheLastRun() {
        // The user's words also appear earlier in the prompt (a rule quoting
        // the same phrase). The span must be the LAST run — the actual user
        // turn — like Python's `last_user_token_span`.
        let prompt = [1, 2, 3, 4, 5, 6, 7, 8, 4, 5, 6]
        let user = [4, 5, 6]
        let span = try? LfmTokenSpan.lastUserTokenSpan(promptTokenIds: prompt, userTokenIds: user)
        XCTAssertEqual(span?.start, 8)
        XCTAssertEqual(span?.end, 10)
    }

    func test_lastUserTokenSpan_absentRunThrows() {
        XCTAssertThrowsError(try LfmTokenSpan.lastUserTokenSpan(promptTokenIds: [1, 2, 3], userTokenIds: [4, 5]))
    }

    private func createRouter(
        inference: FakeLfmInference,
        now: @escaping () -> CFTimeInterval = { CACurrentMediaTime() }
    ) -> LfmIntentRouter {
        let manager = ModelManager(storageDir: tempDir)
        seedLfmAssets(manager: manager)
        return LfmIntentRouter(modelManager: manager, inference: inference, now: now)
    }

    private func seedLfmAssets(manager: ModelManager, format: String? = nil, labelMap: String? = nil) {
        let modelDir = manager.lfmDir
        try? FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try? "gguf".write(to: manager.lfmModelFile, atomically: true, encoding: .utf8)
        try? "LFMC".write(to: manager.lfmClassifierFile, atomically: true, encoding: .utf8)
        let map = labelMap ?? #"{"labels":["playback:pause"]}"#
        try? map.write(to: manager.lfmLabelMapFile, atomically: true, encoding: .utf8)
        let formatLine = format.map { "\"router_input_format\": \"\($0)\"," } ?? ""
        let manifest = """
        {
          "version": "2026-06-21-143005",
          \(formatLine)
          "assets": {
            "model.gguf": {
              "bytes": 4,
              "sha256": "\(sha256("gguf"))",
              "url": "https://example.test/model.gguf"
            },
            "classifier.bin": {
              "bytes": 4,
              "sha256": "\(sha256("LFMC"))",
              "url": "https://example.test/classifier.bin"
            },
            "label_map.json": {
              "bytes": \(map.utf8.count),
              "sha256": "\(sha256(map))",
              "url": "https://example.test/label_map.json"
            }
          }
        }
        """
        try? manifest.write(
            to: modelDir.appendingPathComponent("manifest.json"),
            atomically: true,
            encoding: .utf8
        )
    }

    private func sha256(_ value: String) -> String {
        let data = Data(value.utf8)
        return SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }
}

private extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var isFailure: Bool { !isSuccess }
}


/// Refuses every request immediately — the offline stand-in for "the network
/// is not there". The guard counts real hosts; this never leaves the process.
private final class FailingURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
