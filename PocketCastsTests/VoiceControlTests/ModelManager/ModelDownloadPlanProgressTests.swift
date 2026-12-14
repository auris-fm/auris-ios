import XCTest
@testable import podcasts

/// Spec review findings for part 1's core (mirroring Android's review):
/// progress is bytes-weighted and monotonic; the free-space gate counts only files still
/// missing on disk; progress survives a plan-level retry without going back.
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
        let payload = Data("payload".utf8)
        let sha = Self.sha256Hex(payload)
        let transport = StubTransportSequence(contents: [payload], errorBefore: ModelError.downloadFailed)
        let downloader = ModelDownloader(transport: transport)
        let target = dir
        let files = [
            ModelDownloadPlan.File(name: "a.bin", bytes: 5_000, url: URL(string: "https://example.invalid/a")!, sha256: sha),
        ]
        var seen: [Int] = []
        _ = await downloader.download(files: files, progress: { seen.append(Int(($0 * 100).rounded())) }, to: target)
        _ = await downloader.download(files: files, progress: { seen.append(Int(($0 * 100).rounded())) }, to: target)
        XCTAssertEqual(seen, seen.sorted(), "a retried download never reports a lower percent")
        XCTAssertEqual(seen.last, 100)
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
            ],
            verifiedAfterDownload: true
        )
        let clock = StubBackoffClock()
        // Room for only the missing file — the plan must still start.
        let scheduler = ModelDownloadScheduler(
            plan: plan,
            downloader: CountingDownloader(result: .success(())),
            storageDir: target,
            freeSpace: { _ in 5_000 },
            clock: clock
        )
        await scheduler.startIfSupportedAndWait(languageSupported: true)
        XCTAssertEqual(scheduler.state, ModelDownloadScheduler.State.ready, "space needed is measured against the missing files only")
    }

    static func sha256Hex(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import CryptoKit

/// Serves each requested URL the next content; throws `errorBefore` on the first request
/// (before serving), so the second `download` call succeeds.
final class StubTransportSequence: ModelFileTransport {
    private let contents: [Data]
    private let errorBefore: Error?
    private var served = 0

    init(contents: [Data], errorBefore: Error? = nil) {
        self.contents = contents
        self.errorBefore = errorBefore
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        if let errorBefore, served == 0 {
            served += 1
            throw errorBefore
        }
        let data = contents[min(served, contents.count - 1)]
        served += 1
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-seq-\(UUID().uuidString).bin")
        try data.write(to: tmp)
        return tmp
    }
}
