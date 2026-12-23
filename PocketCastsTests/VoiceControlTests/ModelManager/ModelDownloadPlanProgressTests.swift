import XCTest
@testable import podcasts

/// The plan download's progress and free-space contract: progress is bytes-weighted and
/// monotonic; the free-space gate counts only files still missing on disk; progress
/// survives a plan-level retry without going back.
final class ModelDownloadPlanProgressTests: XCTestCase {

    private var dir: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("PlanProgressTests-\(UUID().uuidString)", isDirectory: true)
    }

    func test_progress_isWeightedByBytes_acrossFiles() async throws {
        let small = Data("s".utf8)
        let big = Data(repeating: UInt8(97), count: 4_000)
        let transport = StubTransportSequence(contents: [small, big])
        let downloader = ModelDownloader(transport: transport)
        let target = dir
        let files = [
            ModelDownloadPlan.File(name: "a.bin", bytes: 1_000, url: URL(string: "https://example.invalid/a")!, sha256: Self.sha256Hex(small)),
            ModelDownloadPlan.File(name: "b.bin", bytes: 9_000, url: URL(string: "https://example.invalid/b")!, sha256: Self.sha256Hex(big)),
        ]
        var seen: [Int] = []
        let result = await downloader.download(files: files, progress: { seen.append(Int(($0 * 100).rounded())) }, to: target)
        guard case .success = result else { return XCTFail("expected success") }
        // After the 1k file: 10% of the total. After the 9k file: 100%.
        XCTAssertEqual(seen, [10, 100], "progress weights each file by its declared byte size")
    }

    func test_progress_neverGoesBack_acrossARetry() async throws {
        // The first run completes the big file (60%) and then fails on the second one;
        // the retry must go on from 60%, never report a lower percent. A run that failed
        // before reporting anything would make "never goes back" hold trivially.
        let big = Data(repeating: UInt8(97), count: 6_000)
        let b = Data(repeating: UInt8(98), count: 2_000)
        let transport = StubByURL(contentsByURL: [
            URL(string: "https://example.invalid/a")!: big,
            URL(string: "https://example.invalid/b")!: b,
        ], failFirstFetchOf: URL(string: "https://example.invalid/b")!)
        let downloader = ModelDownloader(transport: transport)
        let files = [
            ModelDownloadPlan.File(name: "a.bin", bytes: 6_000, url: URL(string: "https://example.invalid/a")!, sha256: Self.sha256Hex(big)),
            ModelDownloadPlan.File(name: "b.bin", bytes: 4_000, url: URL(string: "https://example.invalid/b")!, sha256: Self.sha256Hex(b)),
        ]
        var seen: [Int] = []
        _ = await downloader.download(files: files, progress: { seen.append(Int(($0 * 100).rounded())) }, to: dir)
        _ = await downloader.download(files: files, progress: { seen.append(Int(($0 * 100).rounded())) }, to: dir)
        XCTAssertGreaterThan(seen.count, 1, "premise: the first run reported progress before failing")
        XCTAssertEqual(seen, seen.sorted(), "a retried download never reports a lower percent: \(seen)")
        XCTAssertEqual(seen.last, 100)
    }

    func test_progress_retry_firstReportAtOrAboveEarlierMax() async throws {
        // Three files; the first run installs the largest (60%) then fails; the retry's
        // first report must be at or above the earlier maximum, never back at 20%.
        let big = Data(repeating: UInt8(97), count: 6_000)
        let b = Data(repeating: UInt8(98), count: 2_000)
        let c = Data(repeating: UInt8(99), count: 2_000)
        let transport = StubByURL(contentsByURL: [
            URL(string: "https://example.invalid/a")!: big,
            URL(string: "https://example.invalid/b")!: b,
            URL(string: "https://example.invalid/c")!: c,
        ], failFirstFetchOf: URL(string: "https://example.invalid/b")!)
        let downloader = ModelDownloader(transport: transport)
        let files = [
            ModelDownloadPlan.File(name: "a.bin", bytes: 6_000, url: URL(string: "https://example.invalid/a")!, sha256: Self.sha256Hex(big)),
            ModelDownloadPlan.File(name: "b.bin", bytes: 2_000, url: URL(string: "https://example.invalid/b")!, sha256: Self.sha256Hex(b)),
            ModelDownloadPlan.File(name: "c.bin", bytes: 2_000, url: URL(string: "https://example.invalid/c")!, sha256: Self.sha256Hex(c)),
        ]
        var firstRun: [Int] = []
        _ = await downloader.download(files: files, progress: { firstRun.append(Int(($0 * 100).rounded())) }, to: dir)
        XCTAssertEqual(firstRun, [60], "the first run reports the largest file's share then fails")

        var secondRun: [Int] = []
        let result = await downloader.download(files: files, progress: { secondRun.append(Int(($0 * 100).rounded())) }, to: dir)
        guard case .success = result else { return XCTFail("expected the retry to succeed") }
        XCTAssertFalse(secondRun.isEmpty)
        XCTAssertGreaterThanOrEqual(secondRun.first!, 60,
                                    "the retry's first report accounts for the already-installed 60%")
        XCTAssertEqual(secondRun.last, 100)
    }

    func test_freeSpace_gate_countsOnlyFilesStillMissing() async throws {
        let payload = Data("already-here".utf8)
        let sha = Self.sha256Hex(payload)
        let target = dir
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try payload.write(to: target.appendingPathComponent("have.bin"))
        let plan = ModelDownloadPlan(
            files: [
                ModelDownloadPlan.File(name: "have.bin", bytes: 1_000, url: URL(string: "https://example.invalid/h")!, sha256: sha),
                ModelDownloadPlan.File(name: "missing.bin", bytes: 4_000, url: URL(string: "https://example.invalid/m")!, sha256: sha),
            ]
        )
        let clock = StubBackoffClock()
        // Room for the missing file only (4 000 needed, 5 000 total): a gate that counted
        // the already-installed file too would refuse. 4 500 sits between the two.
        let scheduler = ModelDownloadScheduler(
            plan: plan,
            downloader: CountingDownloader(result: .success(())),
            storageDir: target,
            freeSpace: { _ in 4_500 },
            clock: clock
        )
        await scheduler.startAndWait()
        XCTAssertEqual(scheduler.state, ModelDownloadScheduler.State.ready, "space needed is measured against the missing files only")
    }

    static func sha256Hex(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import CryptoKit

/// Serves each requested URL the next content; throws `errorBefore` on the first request
/// (before serving), so the second `download` call succeeds.
/// Serves each URL its own content; fails the FIRST fetch of one URL (simulating a
/// mid-plan failure), then serves it normally on the retry.


/// Fires byte-progress events during fetch, like the background session's didWriteData.
final class StubWithByteProgress: ModelFileTransport {
    private let contents: [URL: Data]
    private let reports: [(URL, Int64)]
    private var handler: ((URL, Int64) -> Void)?
    private var fired = 0
    private let lock = NSLock()

    init(contentsByURL: [URL: Data], byteReports: [(URL, Int64)], totalOverride: Int64? = nil) {
        self.contents = contentsByURL
        self.reports = byteReports
    }

    var bytesProgressHandler: ((URL, Int64) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        lock.lock()
        let i = fired
        fired += 1
        let handler = self.handler
        lock.unlock()
        if i < reports.count {
            handler?(reports[i].0, reports[i].1)
        }
        guard let data = contents[url] else { throw ModelError.downloadFailed }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-progress-\(UUID().uuidString).bin")
        try data.write(to: tmp)
        return tmp
    }
}
final class StubByURL: ModelFileTransport {
    private let contents: [URL: Data]
    private let failFirstFetchOf: URL
    private var failedAlready = false

    init(contentsByURL: [URL: Data], failFirstFetchOf: URL) {
        self.contents = contentsByURL
        self.failFirstFetchOf = failFirstFetchOf
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        if url == failFirstFetchOf && !failedAlready {
            failedAlready = true
            throw ModelError.downloadFailed
        }
        guard let data = contents[url] else { throw ModelError.downloadFailed }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-url-\(UUID().uuidString).bin")
        try data.write(to: tmp)
        return tmp
    }
}

final class StubTransportSequence: ModelFileTransport {
    private let contents: [Data]
    private let errorBefore: Error?
    private let errorAtIndex: Int?
    private var served = 0

    init(contents: [Data], errorBefore: Error? = nil, errorAtIndex: Int? = nil) {
        self.contents = contents
        self.errorBefore = errorBefore
        self.errorAtIndex = errorAtIndex
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        if let errorBefore, served == 0 {
            served += 1
            throw errorBefore
        }
        if let errorAtIndex, served == errorAtIndex {
            served += 1
            throw ModelError.downloadFailed
        }
        let data = contents[min(served, contents.count - 1)]
        served += 1
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-seq-\(UUID().uuidString).bin")
        try data.write(to: tmp)
        return tmp
    }
}
