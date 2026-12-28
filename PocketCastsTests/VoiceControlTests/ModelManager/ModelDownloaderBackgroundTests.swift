import XCTest
@testable import podcasts

/// The plan download rides a background URLSession so it continues while the app is
/// suspended (onboarding spec: "Runs in the background. Leaving the app does not stop it.").
/// The transport is a protocol so the tests stub the transfer; the real implementation's
/// session configuration is asserted directly.
final class ModelDownloaderBackgroundTests: XCTestCase {

    // MARK: - session configuration

    func test_backgroundSession_configuredForAutonomousDownload() {
        let config = BackgroundModelFileTransport.sessionConfiguration()
        XCTAssertEqual(config.identifier, BackgroundModelFileTransport.sessionIdentifier)
        XCTAssertFalse(config.isDiscretionary, "must not be deferred to the system's discretion")
        XCTAssertTrue(config.allowsCellularAccess, "no mobile-data prompt; the download runs on any network")
        let identifier = "fm.auris.model-downloads.tests-\(UUID().uuidString)"
        let delegate = BackgroundModelFileTransportDelegate(identifier: identifier)
        let session = delegate.makeSession()
        XCTAssertEqual(session.configuration.identifier, identifier)
        XCTAssertTrue(session.delegate as AnyObject === delegate,
                      "the session's delegate must be the transport's handler")
    }

    func test_backgroundSessionConfiguration_matchesIdentifier_inAppDelegateContract() {
        // The AppDelegate's `backgroundSessionCompletionHandler` contract keys on the
        // identifier; the transport's configuration must be the one the system reports.
        XCTAssertEqual(BackgroundModelFileTransport.sessionIdentifier, "fm.auris.model-downloads")
        XCTAssertEqual(BackgroundModelFileTransport.sessionConfiguration().identifier,
                       BackgroundModelFileTransport.sessionIdentifier)
    }

    // MARK: - plan download through the transport

    func test_download_writesFileVerifiesHashAndRenamesAtomically() async throws {
        let payload = Data("model-bytes".utf8)
        let sha = Self.sha256Hex(payload)
        let transport = StubTransport(content: payload)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgDownloadTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = URL(string: "https://example.invalid/model.bin")!
        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "model.bin", bytes: UInt64(payload.count), url: url, sha256: sha)],
            to: dir
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        let final = dir.appendingPathComponent("model.bin")
        XCTAssertEqual(try Data(contentsOf: final), payload, "the fetched bytes land under the plan's name")
        XCTAssertTrue(ModelVerifier.verify(fileAt: final, expectedSHA256: sha), "hash verified after the move")
    }

    func test_download_createsMissingSubdirectories_forSubdirNamedPlanFiles() async throws {
        // Plan files are named "subdir/file" under the model root (onboarding spec).
        // A fresh root has no subdirectories, yet the install must not fail on the move.
        let payload = Data("nested".utf8)
        let transport = StubTransport(content: payload)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgDownloadSubdirTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = URL(string: "https://example.invalid/model.bin")!
        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "sensevoice-model/model.bin", bytes: UInt64(payload.count), url: url, sha256: "")],
            to: dir
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        let final = dir.appendingPathComponent("sensevoice-model/model.bin")
        XCTAssertEqual(try Data(contentsOf: final), payload, "the file lands inside the newly created subdirectory")
    }

    func test_download_transportFailure_propagatesWithoutLeavingFinalFile() async throws {
        let transport = StubTransport(error: ModelError.downloadFailed)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgDownloadTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = await downloader.download(
            files: [ModelDownloadPlan.File(
                name: "model.bin",
                bytes: 10,
                url: URL(string: "https://example.invalid/model.bin")!,
                sha256: ""
            )],
            to: dir
        )
        guard case .failure = result else { return XCTFail("expected failure") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.bin").path),
                       "a failed transfer leaves no final file")
    }

    /// A good pinned file already on disk is left alone: no fetch. Otherwise a check that
    /// always re-downloaded would pass the corrupt-replacement test below too.
    func test_download_goodPinnedFileAlreadyOnDisk_isNotFetchedAgain() async throws {
        let payload = Data("good-model-bytes".utf8)
        let sha = Self.sha256Hex(payload)
        let transport = StubTransport(content: payload)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgSkipTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try payload.write(to: dir.appendingPathComponent("model.bin"))

        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "model.bin", bytes: UInt64(payload.count), url: URL(string: "https://example.invalid/model.bin")!, sha256: sha)],
            to: dir
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertTrue(transport.requestedURLs.isEmpty, "a good pinned file is not re-downloaded")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("model.bin")), payload)
    }

    /// A pinned file on disk in a corrupt state must be replaced by a real fetch: the plan
    /// skips only files that pass their pin, and the install drops the stale file.
    func test_download_corruptPinnedFileOnDisk_isReplacedByAFetch() async throws {
        let good = Data("good-model-bytes".utf8)
        let corrupt = Data("corrupt-garbage".utf8)
        let sha = Self.sha256Hex(good)
        let transport = StubTransport(content: good)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgReplaceTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try corrupt.write(to: dir.appendingPathComponent("model.bin"))

        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "model.bin", bytes: UInt64(good.count), url: URL(string: "https://example.invalid/model.bin")!, sha256: sha)],
            to: dir
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertEqual(transport.requestedURLs.count, 1, "the corrupt file is fetched again")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("model.bin")), good,
                       "the corrupt file is replaced by the pinned bytes")
    }

    /// A temp that can't be read to hash is NOT a checksum mismatch: no whole-refetch is
    /// attempted, the unreadable temp is dropped rather than left in tmp, and the plan fails
    /// with the read error so its retry fetches again.
    func test_download_unreadableTemp_isAReadErrorNotAMismatch() async throws {
        let transport = UnreadableTransport()
        defer { transport.cleanUp() }
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgUnreadableTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = await downloader.download(
            files: [ModelDownloadPlan.File(
                name: "model.bin", bytes: 1,
                url: URL(string: "https://example.invalid/model.bin")!,
                sha256: String(repeating: "a", count: 64)
            )],
            to: dir
        )
        guard case .failure(let error) = result else { return XCTFail("expected failure, got \(result)") }
        guard let modelError = error as? ModelError, case .unreadableFile = modelError else {
            return XCTFail("expected ModelError.unreadableFile, got \(error)")
        }
        XCTAssertEqual(transport.requestedURLs.count, 1, "a read error is not a mismatch: no whole-refetch")
        XCTAssertEqual(transport.made.count, 1)
        for temp in transport.made {
            XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path),
                           "the unreadable temp is dropped, not orphaned in tmp")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.bin").path),
                       "nothing is installed from an unreadable temp")
    }

    func test_download_adoptsAliveTask_noSecondFetch() async throws {
        let payload = Data("survivor".utf8)
        let sha = Self.sha256Hex(payload)
        let transport = AdoptingTransport(content: payload, url: URL(string: "https://example.invalid/a.bin")!)
        let downloader = ModelDownloader(transport: transport)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BgAdoptTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "a.bin", bytes: UInt64(payload.count), url: transport.url, sha256: sha)],
            to: dir
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertTrue(transport.fetchCalls.isEmpty,
                      "a surviving task is adopted, never fetched a second time")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("a.bin")), payload,
                       "the adopted task's bytes install once")
        XCTAssertFalse(transport.leftoverTemps, "adoption leaves nothing in tmp")
    }

    // MARK: - adopted task finishing before awaitAdoptedTask registers

    func test_adoptedTask_finishesBeforeAwait_returnsParkedResult_noHang() async throws {
        // An empty ephemeral session: the live-task check sees no tasks, so the parked
        // result / gone-task paths are exercised deterministically.
        let delegate = BackgroundModelFileTransportDelegate(session: URLSession(configuration: .ephemeral))
        let url = URL(string: "https://example.invalid/a.bin")!
        let task = URLSession(configuration: .ephemeral).downloadTask(with: url)
        // The adopted task completes (the delegate moves the bytes to tmp) before anyone
        // awaits it: the result must be parked and handed over without a hang.
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("adopt-src-\(UUID().uuidString)")
        try Data("survivor".utf8).write(to: source)
        delegate.urlSession(URLSession(configuration: .ephemeral), downloadTask: task,
                            didFinishDownloadingTo: source)
        let tmp = try await delegate.awaitAdoptedTask(url: url, identifier: task.taskIdentifier)
        XCTAssertEqual(try Data(contentsOf: tmp), Data("survivor".utf8))
        try FileManager.default.removeItem(at: tmp) // the claimer owns the file
    }

    func test_adoptedTask_gone_failsImmediately_noHang() async throws {
        let delegate = BackgroundModelFileTransportDelegate(session: URLSession(configuration: .ephemeral))
        do {
            _ = try await delegate.awaitAdoptedTask(url: URL(string: "https://example.invalid/gone.bin")!, identifier: 999)
            XCTFail("a task that no longer exists must fail, not hang")
        } catch {
            // expected
        }
    }
    // MARK: - a download that finished while the app was dead installs once, zero fetches

    func test_finishedWhileDead_parkedByURL_claimedBeforeFetch_noTmpLeak() async throws {
        let delegate = BackgroundModelFileTransportDelegate(session: URLSession(configuration: .ephemeral))
        let url = URL(string: "https://example.invalid/dead.bin")!
        let task = URLSession(configuration: .ephemeral).downloadTask(with: url)
        // The system redelivers the finished task's bytes on re-presentation — nobody is
        // awaiting, so the result is parked. It must be claimable by URL.
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("dead-src-\(UUID().uuidString)")
        try Data("dead-finished".utf8).write(to: source)
        delegate.urlSession(URLSession(configuration: .ephemeral), downloadTask: task,
                            didFinishDownloadingTo: source)
        let parked = await delegate.claimFinishedDownload(url: url)
        let file = try XCTUnwrap(parked, "the finished download must be parked by URL")
        XCTAssertEqual(try Data(contentsOf: file), Data("dead-finished".utf8))
        // The claimer owns the file from here (the downloader installs it) — consume it.
        try FileManager.default.removeItem(at: file)
        // A second, never-claimed parked download: end-of-plan cleanup removes its temp.
        let url2 = URL(string: "https://example.invalid/never-claimed.bin")!
        // The parked temp exists on disk (the redelivered bytes) before cleanup: it
        // appears as a NEW model-dl-* file between parking and cleanup (tmp is shared,
        // so scope to the delta).
        func modelDlTemps() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
                .filter { $0.hasPrefix("model-dl-") })
        }
        let before = try modelDlTemps()
        let source3 = FileManager.default.temporaryDirectory
            .appendingPathComponent("dead-src3-\(UUID().uuidString)")
        try Data("never-claimed".utf8).write(to: source3)
        let task3 = URLSession(configuration: .ephemeral).downloadTask(with: url2)
        delegate.urlSession(URLSession(configuration: .ephemeral), downloadTask: task3,
                            didFinishDownloadingTo: source3)
        XCTAssertFalse(try modelDlTemps().subtracting(before).isEmpty,
                       "the redelivered copy sits in tmp until it is claimed or discarded")
        let parkedFiles = try modelDlTemps().subtracting(before)
        await delegate.discardUnclaimedResults()
        let afterDiscard = await delegate.claimFinishedDownload(url: url2)
        XCTAssertNil(afterDiscard, "discard clears unclaimed parked results")
        // …and the "tmp empty" half of the ruling: the parked temp is really gone.
        let leftovers = try modelDlTemps().intersection(parkedFiles)
        XCTAssertTrue(leftovers.isEmpty,
                      "discard must remove unclaimed parked temps, got \(leftovers)")
        // Claiming consumes: a second claim of the first URL is nil.
        let again = await delegate.claimFinishedDownload(url: url)
        XCTAssertNil(again, "claiming consumes the parked result")
    }

    final class ParkedTransport: ModelFileTransport {
        let parked: [URL: URL]
        private(set) var fetchCalls: [URL] = []
        private(set) var discarded = false
        let lock = NSLock()

        init(parked: [URL: URL]) { self.parked = parked }

        func fetchToTemporary(url: URL) async throws -> URL {
            lock.withLock { fetchCalls.append(url) }
            throw ModelError.downloadFailed
        }

        func claimFinishedDownload(url: URL) async -> URL? {
            lock.withLock { parked[url] }
        }

        func discardUnclaimedResults() async {
            lock.withLock { discarded = true }
        }
    }

    func test_download_claimsParkedFinishedDownload_noSecondFetch() async throws {
        let a = Data(repeating: 0xA1, count: 1000)
        let url = URL(string: "https://example.invalid/parked.bin")!
        let parkedTmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("parked-\(UUID().uuidString).bin")
        try a.write(to: parkedTmp)
        let transport = ParkedTransport(parked: [url: parkedTmp])
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("parked-target-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "parked.bin", bytes: 1000, url: url, sha256: Self.sha256Hex(a))],
            progress: nil,
            to: target
        )
        guard case .success = result else { return XCTFail("expected success, got \(result)") }
        XCTAssertTrue(transport.lock.withLock { transport.fetchCalls }.isEmpty,
                      "a finished download is claimed, never fetched a second time")
        XCTAssertTrue(transport.discarded, "the plan ends with unclaimed-temp cleanup")
    }

    func test_aFailedPlan_stillDiscardsUnclaimedTemps() async throws {
        let transport = ParkedTransport(parked: [:])
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("fail-discard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(
            files: [ModelDownloadPlan.File(name: "never.bin", bytes: 10, url: URL(string: "https://example.invalid/never.bin")!, sha256: "")],
            progress: nil,
            to: target
        )
        guard case .failure = result else { return XCTFail("expected failure, got \(result)") }
        XCTAssertTrue(transport.discarded,
                      "a failed plan must run the unclaimed-temp cleanup on every exit, not only on success")
    }

    /// The progress fraction is clamped at the source: a retry race must never move the
    /// line past 100% (the scheduler would print "101%").
    func test_progressFractionNeverExceedsOne() {
        let box = LockedBox<[Double]>([])
        let accounting = ProgressAccounting(doneBytes: 0, totalBytes: 100, progress: { fraction in box.withLock { $0.append(fraction) } })
        accounting.update(url: URL(string: "https://example.invalid/over.bin")!, bytes: 250)
        accounting.markAllDone()
        let reported = box.withLock { $0 }
        XCTAssertFalse(reported.isEmpty, "the over-counting update must still report")
        if let worst = reported.max() {
            XCTAssertLessThanOrEqual(worst, 1.0, "the fraction must never exceed 1, got \(worst)")
        }
    }

    // MARK: - the liveness check must not defeat a racing completion

    func test_staleLivenessFailure_doesNotDefeatParkedSuccess() async throws {
        let delegate = BackgroundModelFileTransportDelegate(session: URLSession(configuration: .ephemeral))
        let url = URL(string: "https://example.invalid/race.bin")!
        let task = URLSession(configuration: .ephemeral).downloadTask(with: url)
        // The completion arrives with no waiter registered: parked as a success.
        let source = FileManager.default.temporaryDirectory
            .appendingPathComponent("race-src-\(UUID().uuidString)")
        try Data("race".utf8).write(to: source)
        delegate.urlSession(URLSession(configuration: .ephemeral), downloadTask: task,
                            didFinishDownloadingTo: source)
        // A liveness failure firing for the same task afterwards must not erase the
        // parked success: the check loses to a completion.
        delegate.failIfStillPending(task.taskIdentifier, ModelError.downloadFailed)
        let tmp = try await delegate.awaitAdoptedTask(url: url, identifier: task.taskIdentifier)
        XCTAssertEqual(try Data(contentsOf: tmp), Data("race".utf8))
        try FileManager.default.removeItem(at: tmp) // the claimer owns the file
    }

    // MARK: - helpers

    static func sha256Hex(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

import CryptoKit

/// Serves one URL from an "in-flight" adopted task; any other URL is a bug (second fetch).
final class AdoptingTransport: ModelFileTransport {
    let url: URL
    private let content: Data
    private(set) var fetchCalls: [URL] = []
    private(set) var leftoverTemps = false

    init(content: Data, url: URL) {
        self.content = content
        self.url = url
    }

    func adoptInFlightTasks(matching urls: [URL]) async -> [URL: Int] {
        urls.contains(url) ? [url: 7] : [:]
    }

    func awaitAdoptedTask(url: URL, identifier: Int) async throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("adopted-\(UUID().uuidString).bin")
        try content.write(to: tmp)
        return tmp
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        fetchCalls.append(url)
        leftoverTemps = true
        throw ModelError.downloadFailed
    }
}

/// Records the requested URL and serves fixed content (or a fixed error).
/// Hands back an existing temp file the process cannot read (mode 000), simulating a hash
/// read error.
final class UnreadableTransport: ModelFileTransport {
    private(set) var requestedURLs: [URL] = []
    private(set) var made: [URL] = []

    func fetchToTemporary(url: URL) async throws -> URL {
        requestedURLs.append(url)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("unreadable-\(UUID().uuidString).bin")
        try Data("x".utf8).write(to: tmp)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: tmp.path)
        made.append(tmp)
        return tmp
    }

    func cleanUp() {
        for url in made {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
    }
}

final class StubTransport: ModelFileTransport {
    let content: Data?
    let error: Error?
    private(set) var requestedURLs: [URL] = []

    init(content: Data? = nil, error: Error? = nil) {
        self.content = content
        self.error = error
    }

    func fetchToTemporary(url: URL) async throws -> URL {
        requestedURLs.append(url)
        if let error { throw error }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("stub-\(UUID().uuidString).bin")
        try (content ?? Data()).write(to: tmp)
        return tmp
    }
}
