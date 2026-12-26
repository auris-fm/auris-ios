import PocketCastsUtils
import XCTest
@testable import podcasts

/// The launch-time model download per the onboarding spec: it starts at first launch on
/// voice-supported languages, independent of voice-enabled and of the microphone permission;
/// refuses to start without enough free space; retries on its own after failure; and reports
/// progress as a percentage of the total bytes for the "Getting voice ready · N%" line.
final class ModelDownloadSchedulerTests: XCTestCase {

    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SchedulerTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    // MARK: - start conditions

    func test_scheduler_independentOfMicrophone_kicksDownloadAtLaunch() async {
        // The scheduler must not consult VoiceControlService or the microphone: a fresh
        // install with voice never enabled still downloads. It is constructed with a plan
        // and a downloader; no other subsystem participates.
        let downloader = CountingDownloader(result: .success(()))
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 10),
            downloader: downloader,
            storageDir: dir
        )
        await scheduler.startAndWait()
        XCTAssertEqual(downloader.startedFiles.count, 1, "one plan file downloaded at launch")
    }

    func test_scheduler_alreadyVerified_doesNotRedownload() async {
        let downloader = CountingDownloader(result: .success(()))
        let verified = StubVerifiedCheck(verified: true)
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 10),
            downloader: downloader,
            storageDir: dir,
            verifiedCheck: verified
        )
        await scheduler.startAndWait()
        XCTAssertTrue(downloader.startedFiles.isEmpty, "verified models are never redownloaded")
        XCTAssertEqual(scheduler.state, .ready)
    }

    // MARK: - free space

    func test_scheduler_insufficientFreeSpace_refusesAndReportsNeeded() async {
        let downloader = CountingDownloader(result: .success(()))
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 1_000_000),
            downloader: downloader,
            storageDir: dir,
            freeSpace: { _ in 100 }
        )
        await scheduler.startAndWait()
        XCTAssertTrue(downloader.startedFiles.isEmpty, "must not start without room")
        XCTAssertEqual(scheduler.state, .needsFreeSpace(needed: 1_000_000))
    }

    func test_scheduler_unknownFreeSpace_proceedsWithTheDownload() async {
        let downloader = CountingDownloader(result: .success(()))
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 1_000_000),
            downloader: downloader,
            storageDir: dir,
            freeSpace: { _ in nil }
        )
        await scheduler.startAndWait()
        XCTAssertEqual(downloader.startedFiles.count, 1,
                       "a capacity that cannot be read must not park the download in needsFreeSpace")
        XCTAssertEqual(scheduler.state, .ready)
    }

    func test_scheduler_retryAfterFreeSpaceFreed_startsDownload() async {
        let downloader = CountingDownloader(result: .success(()))
        var space: UInt64 = 100
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 1_000_000),
            downloader: downloader,
            storageDir: dir,
            freeSpace: { _ in space }
        )
        await scheduler.startAndWait()
        XCTAssertEqual(scheduler.state, .needsFreeSpace(needed: 1_000_000))

        space = 2_000_000
        await scheduler.retryAndWait()
        XCTAssertEqual(downloader.startedFiles.count, 1, "starts once the space is there")
        XCTAssertEqual(scheduler.state, .ready)
    }

    // MARK: - retries

    func test_scheduler_failedDownload_retriesWithBackoffWithoutRestart() async throws {
        let clock = StubBackoffClock()
        let downloader = CountingDownloader(
            results: [.failure(ModelError.downloadFailed), .success(())]
        )
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 10),
            downloader: downloader,
            storageDir: dir,
            clock: clock
        )
        await scheduler.startAndWait()
        try await clock.flushPending()
        XCTAssertEqual(downloader.startedFiles.count, 2, "the failed plan retries on its own")
        XCTAssertEqual(scheduler.state, .ready)
        XCTAssertEqual(clock.delays, [3], "one backoff before the retrying attempt succeeds")
    }

    func test_scheduler_persistentFailure_surfacesErrorState() async throws {
        let clock = StubBackoffClock()
        let downloader = CountingDownloader(
            results: [
                .failure(ModelError.downloadFailed),
                .failure(ModelError.downloadFailed),
                .failure(ModelError.downloadFailed),
            ]
        )
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 10),
            downloader: downloader,
            storageDir: dir,
            clock: clock,
            maxPlanAttempts: 3
        )
        await scheduler.startAndWait()
        try await clock.flushPending()
        guard case .failed(let error) = scheduler.state else {
            return XCTFail("expected .failed, got \(scheduler.state)")
        }
        XCTAssertTrue(error is ModelError)
    }

    // MARK: - progress

    func test_scheduler_reportsProgressPercentOfTotalBytes() async throws {
        let downloader = ProgressingDownloader(totalBytes: 100)
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 100),
            downloader: downloader,
            storageDir: dir
        )
        await scheduler.startAndWait()
        XCTAssertEqual(scheduler.state, .ready)
        XCTAssertEqual(scheduler.lastReportedPercent, 100)
        XCTAssertTrue(downloader.progressHandlerWasUsed, "progress flows from the downloader's callback")
    }

    func test_scheduler_logsProgressOncePerWholePercent() async throws {
        // The downloader streams sub-percent callbacks many times a second (2,860 lines in
        // three minutes on a real install). The file log must carry one line per whole
        // percent change, not one per callback.
        let downloader = DenseProgressDownloader()
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 100),
            downloader: downloader,
            storageDir: dir
        )
        let before = await FileLog.shared.logFileAsString()
        await scheduler.startAndWait()
        XCTAssertEqual(scheduler.state, .ready)
        FileLog.shared.forceFlush()
        let after = await FileLog.shared.logFileAsString()
        let ours = after.dropFirst(before.count).split(separator: "\n").filter { $0.contains("[Onboarding] progress ") }
        // 1000 callbacks across 0→100%: whole percents land on 100 distinct values
        // (plus the explicit 100% at the end, already reached). Allow the endpoints.
        XCTAssertLessThanOrEqual(ours.count, 101, "one log line per whole percent, got \(ours.count)")
        XCTAssertGreaterThanOrEqual(ours.count, 2, "progress is still logged at all")
    }

    // MARK: - state before start

    func test_scheduler_beforeStart_stateIsIdle() {
        let scheduler = ModelDownloadScheduler(
            plan: Self.plan(totalBytes: 10),
            downloader: CountingDownloader(result: .success(())),
            storageDir: dir
        )
        XCTAssertEqual(scheduler.state, .idle)
    }

    // MARK: - helpers

    private static func plan(totalBytes: Int) -> ModelDownloadPlan {
        ModelDownloadPlan(
            files: [
                ModelDownloadPlan.File(
                    name: "router.bin",
                    bytes: UInt64(totalBytes),
                    url: URL(string: "https://example.invalid/router.bin")!,
                    sha256: ""
                )
            ]
        )
    }
}

// MARK: - stubs

/// Counts `download(files:)` calls; records the file names actually requested.
final class CountingDownloader: ModelDownloadPlanExecuting {
    private let results: [Result<Void, Error>]
    private var index = 0
    private(set) var startedFiles: [String] = []
    var progressHandlerWasUsed = false

    init(results: [Result<Void, Error>]) {
        self.results = results
    }

    convenience init(result: Result<Void, Error>) {
        self.init(results: [result])
    }

    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?,
        to directory: URL
    ) async -> Result<Void, Error> {
        progressHandlerWasUsed = progress != nil
        let result = results[min(index, results.count - 1)]
        index += 1
        // Count every start, including failed attempts: the retry assertions check calls.
        startedFiles.append(contentsOf: files.map(\.name))
        progress?(1.0)
        return result
    }
}

/// Reports fractional progress so the percent math is exercised.
private final class ProgressingDownloader: ModelDownloadPlanExecuting {
    let totalBytes: Int
    private(set) var progressHandlerWasUsed = false

    init(totalBytes: Int) {
        self.totalBytes = totalBytes
    }

    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?,
        to directory: URL
    ) async -> Result<Void, Error> {
        progressHandlerWasUsed = progress != nil
        for fraction in [0.25, 0.5, 0.75, 1.0] {
            progress?(fraction)
        }
        return .success(())
    }
}

/// Emits 1,000 evenly-spaced fractional updates across 0→100%.
private final class DenseProgressDownloader: ModelDownloadPlanExecuting {
    func download(
        files: [ModelDownloadPlan.File],
        progress: ((Double) -> Void)?,
        to directory: URL
    ) async -> Result<Void, Error> {
        for i in 0...1000 {
            progress?(Double(i) / 1000)
        }
        return .success(())
    }
}

private struct StubVerifiedCheck: ModelVerifiedChecking {
    let verified: Bool
    func isVerified() -> Bool { verified }
}

final class StubBackoffClock: BackoffClocking, @unchecked Sendable {
    private(set) var delays: [UInt64] = []
    private var pendings: [Task<Void, Never>] = []
    private let lock = NSLock()

    func sleep(seconds: UInt64) async {
        lock.lock()
        delays.append(seconds)
        lock.unlock()
    }

    /// Runs the scheduler's deferred retry attempts, which the scheduler parks on this clock.
    func flushPending() async {
        // The scheduler awaits its own retries against this clock; nothing buffered here
        // because sleep() only records. Kept for interface symmetry with a real clock.
    }
}
