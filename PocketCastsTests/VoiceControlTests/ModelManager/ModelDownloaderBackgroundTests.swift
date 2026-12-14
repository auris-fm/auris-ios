import XCTest
@testable import podcasts

/// The plan download rides a background URLSession so it continues while the app is
/// suspended (onboarding spec: "Runs in the background. Leaving the app does not stop it.").
/// The transport is a protocol so the tests stub the transfer; the real implementation's
/// session configuration is asserted directly.
final class ModelDownloaderBackgroundTests: XCTestCase {

    // MARK: - session configuration

    func test_backgroundSession_configuredForAutonomousDownload() {
        let session = BackgroundModelFileTransport.makeSession()
        let config = session.configuration
        XCTAssertEqual(config.identifier ?? "", "fm.auris.model-downloads")
        XCTAssertEqual(config.identifier, BackgroundModelFileTransport.sessionConfiguration.identifier,
                       "one shared configuration: the AppDelegate handler must recognize this identifier")
        XCTAssertFalse(config.isDiscretionary, "must not be deferred to the system's discretion")
        XCTAssertTrue(config.allowsCellularAccess, "no mobile-data prompt; the download runs on any network")
        XCTAssertTrue(config.isDiscretionary == false && config.allowsCellularAccess == true)
        XCTAssertNotNil(session.delegate as? BackgroundModelFileTransportDelegate,
                        "the session's delegate must be the transport's handler")
    }

    func test_backgroundSessionConfiguration_matchesIdentifier_inAppDelegateContract() {
        // The AppDelegate's `backgroundSessionCompletionHandler` contract keys on the
        // identifier; the transport's configuration must be the one the system reports.
        XCTAssertEqual(BackgroundModelFileTransport.sessionIdentifier, "fm.auris.model-downloads")
        XCTAssertEqual(BackgroundModelFileTransport.sessionConfiguration.identifier,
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
        let delegate = BackgroundModelFileTransportDelegate()
        // An empty ephemeral session: the live-task check sees no tasks, so the parked
        // result / gone-task paths are exercised deterministically.
        delegate.session = URLSession(configuration: .ephemeral)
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
    }

    func test_adoptedTask_gone_failsImmediately_noHang() async throws {
        let delegate = BackgroundModelFileTransportDelegate()
        delegate.session = URLSession(configuration: .ephemeral)
        do {
            _ = try await delegate.awaitAdoptedTask(url: URL(string: "https://example.invalid/gone.bin")!, identifier: 999)
            XCTFail("a task that no longer exists must fail, not hang")
        } catch {
            // expected
        }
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

    func inFlightTaskIdentifiers(matching urls: [URL]) async -> [URL: Int] {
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

