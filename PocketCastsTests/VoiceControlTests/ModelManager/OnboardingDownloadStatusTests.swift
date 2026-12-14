import CryptoKit
import XCTest
@testable import podcasts

/// Review-blocker coverage for part 1's push: the router LFM rides the plan, every file
/// has a declared size, Ready is disk-backed, and the background-session relaunch
/// contract holds.
final class OnboardingDownloadStatusTests: XCTestCase {

    private var root: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("StatusTests-\(UUID().uuidString)", isDirectory: true)
    }

    private func release(modelBytes: Int64 = 247_000_000) throws -> LfmRelease {
        let json = """
        {"version":"v9","quant":"q8","assets":{
          "model.gguf":{"url":"https://download.auris.fm/function-call/v9/model.gguf","bytes":\(modelBytes),"sha256":"\(Self.sha256Hex(Data("router".utf8)))"},
          "classifier.bin":{"url":"https://download.auris.fm/function-call/v9/classifier.bin","bytes":2000000,"sha256":"\(Self.sha256Hex(Data("classifier".utf8)))"},
          "label_map.json":{"url":"https://download.auris.fm/function-call/v9/label_map.json","bytes":30000,"sha256":"\(Self.sha256Hex(Data("labels".utf8)))"}},
         "router_input_format":"english_v1"}
        """
        return try parseLfmManifest(json)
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
        ], verifiedAfterDownload: true)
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
            }
        )
        status.manifestRetryDelayNanos = 1_000_000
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
