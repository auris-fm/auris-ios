import CryptoKit
import Foundation
import Network
import XCTest
@testable import podcasts

/// A loopback HTTP server that answers Range requests the way a model host must:
/// `Range: bytes=N-` gets `206` + `Content-Range` + the suffix from N. It records
/// every range start it saw and every body byte it served, so a test can prove the
/// client asked only for the missing bytes. In `trickle` mode it sends the header
/// plus a first chunk, then waits for `releaseTrickle()` before the rest — so a test
/// can cancel a fetch while it is genuinely in flight.
private final class RangeLoopbackServer {
    enum ServerError: Error { case notReady, startFailed(Error) }

    static let body = Data((0..<10_000).map { UInt8(($0 * 31 + 7) % 251) })

    private let bodyData: Data
    private var corruptSuffix = false
    private var trickle = false
    private let trickleGate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private(set) var rangeStarts: [UInt64] = []
    private(set) var servedBytes: UInt64 = 0
    private(set) var requestCount = 0
    private var listener: NWListener?
    private var portValue: UInt16 = 0
    private let queue = DispatchQueue(label: "RangeLoopbackServer")

    init(body: Data = RangeLoopbackServer.body) {
        self.bodyData = body
    }

    func start(corruptSuffix: Bool = false, trickle: Bool = false) throws -> URL {
        self.corruptSuffix = corruptSuffix
        self.trickle = trickle
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state else { return }
            self?.lock.lock()
            self?.portValue = listener.port?.rawValue ?? 0
            self?.lock.unlock()
            ready.signal()
        }
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, portValue != 0 else { throw ServerError.notReady }
        self.listener = listener
        return URL(string: "http://127.0.0.1:\(portValue)/model.bin")!
    }

    func stop() {
        listener?.cancel()
    }

    func releaseTrickle() {
        trickleGate.signal()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffered: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, error in
            guard let self, error == nil else { connection.cancel(); return }
            var accumulated = buffered
            if let data { accumulated += data }
            if accumulated.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(on: connection, rangeStart: Self.rangeStart(in: accumulated))
            } else {
                self.receiveRequest(on: connection, buffered: accumulated)
            }
        }
    }

    private static func rangeStart(in request: Data) -> UInt64? {
        let text = String(data: request, encoding: .utf8) ?? ""
        for line in text.split(separator: "\r\n") where line.lowercased().hasPrefix("range:") {
            let value = line.split(separator: ":", maxSplits: 1).last.map { $0.drop(while: { $0 == " " }) } ?? ""
            guard value.hasPrefix("bytes=") else { return nil }
            let digits = value.dropFirst("bytes=".count).prefix(while: { $0.isNumber })
            return UInt64(digits)
        }
        return nil
    }

    private func respond(on connection: NWConnection, rangeStart: UInt64?) {
        let total = UInt64(bodyData.count)
        lock.lock()
        requestCount += 1
        var served: Data
        if let rangeStart, rangeStart < total {
            rangeStarts.append(rangeStart)
            var suffix = Data(bodyData.suffix(from: Int(rangeStart)))
            if corruptSuffix, rangeStart > 0 {
                // The resource moved between runs: same length, different bytes.
                suffix = Data(repeating: 0xAB, count: suffix.count)
            }
            served = suffix
        } else {
            served = bodyData
        }
        servedBytes += UInt64(served.count)
        var head = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(served.count)\r\n"
        head += "Content-Range: bytes \(rangeStart ?? 0)-\(total - 1)/\(total)\r\nAccept-Ranges: bytes\r\n"
        head += "ETag: \"test\"\r\nConnection: close\r\n\r\n"
        let first = Data(head.utf8) + served.prefix(4_000)
        let rest = served.suffix(served.count - min(4_000, served.count))
        lock.unlock()

        if trickle {
            connection.send(content: .init(first), completion: .contentProcessed { [trickleGate] _ in
                // Wait for the test to say the transfer may finish.
                _ = trickleGate.wait(timeout: .now() + 10)
                connection.send(content: .init(rest), completion: .contentProcessed { _ in connection.cancel() })
            })
        } else {
            connection.send(content: .init(Data(head.utf8) + served), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

/// The plan download must survive a force-quit mid-file (Merlin's run restarted from
/// 0% on every relaunch). ONE download path (spec, after the force-quit gate on
/// `auris-tests`): the background session keeps transfers alive, a finished download
/// arrives parked and is claimed, and a task the system DID cancel hands back
/// `NSURLSessionDownloadTaskResumeData` on the error at relaunch — the transport
/// resumes it with `downloadTask(withResumeData:)`, asking the server only for the
/// missing bytes (URLSession sends the `Range` itself). No resume data means that
/// file starts over. The final SHA-256 check still gates the install, so a bad
/// resume can never place a corrupt model.
final class ModelDownloaderResumeTests: XCTestCase {
    private var dir: URL!
    private var server: RangeLoopbackServer!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResumeTests-\(UUID().uuidString)")
        server = RangeLoopbackServer(body: RangeLoopbackServer.body)
    }

    override func tearDown() {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private var sha: String {
        SHA256.hash(data: RangeLoopbackServer.body).map { String(format: "%02x", $0) }.joined()
    }

    private func files(url: URL) -> [ModelDownloadPlan.File] {
        return [
            ModelDownloadPlan.File(
                name: "sensevoice-model/model.bin",
                bytes: UInt64(RangeLoopbackServer.body.count),
                url: url,
                sha256: sha
            )
        ]
    }

    /// A REAL fetch, cancelled while genuinely in flight: the error carries resume
    /// data, and the plan's next fetch asks the server ONLY for the missing bytes.
    /// This is the platform path the whole design now rides — it must keep working
    /// with the hand-written `.part`/`Range` client code gone.
    func test_aCancelledFetchLeavesResumeDataThatFetchesOnlyTheRemainingBytes() async throws {
        let url = try server.start(trickle: true)
        let config = URLSessionConfiguration.ephemeral
        let transport = BackgroundModelFileTransport()
        let session = URLSession(configuration: config, delegate: transport, delegateQueue: nil)

        let first = Task<URL, Error> { try await transport.fetchToTemporary(url: url) }
        // Wait until the transfer is truly mid-flight (the first chunk is served).
        let deadline = Date().addingTimeInterval(10)
        while server.servedBytes < 4_000 && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(server.servedBytes, 4_000, "the transfer did not start")

        // Cancel the RUNNING task the way the system does when it must: with resume data.
        let resumed: Data? = await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                guard let task = tasks.first as? URLSessionDownloadTask else {
                    return continuation.resume(returning: nil)
                }
                task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
            }
        }
        XCTAssertNotNil(resumed, "cancelling an in-flight download produced no resume data")
        do { _ = try await first.value; XCTFail("the cancelled fetch should have thrown") }
        catch is CancellationError {} catch {}

        // The plan, on the SAME transport (that is where the resume data lives).
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        XCTAssertEqual(server.rangeStarts, [4_000], "the resume must ask for exactly the missing bytes")
        XCTAssertEqual(server.servedBytes, 10_000, "only the missing suffix may be served on the resume")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body)
    }

    /// A CORRUPT resume must never be installed. The resumed transfer succeeds and the
    /// bytes still fail SHA-256 (the resource moved between runs): those bytes are
    /// thrown away and the SAME run fetches the whole file again. Red on
    /// `8a14bee562`, where the plan simply returned `downloadFailed` and every later
    /// launch kept failing on the same bad state.
    func test_aCorruptResumeFailsTheChecksumAndTheFileIsFetchedWhole() async throws {
        let url = try server.start(corruptSuffix: true)
        let config = URLSessionConfiguration.ephemeral
        let transport = BackgroundModelFileTransport()
        let session = URLSession(configuration: config, delegate: transport, delegateQueue: nil)

        let first = Task<URL, Error> { try await transport.fetchToTemporary(url: url) }
        let deadline = Date().addingTimeInterval(10)
        while server.servedBytes < 4_000 && Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        let resumed: Data? = await withCheckedContinuation { continuation in
            session.getAllTasks { tasks in
                guard let task = tasks.first as? URLSessionDownloadTask else {
                    return continuation.resume(returning: nil)
                }
                task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
            }
        }
        XCTAssertNotNil(resumed)
        do { _ = try await first.value; XCTFail("the cancelled fetch should have thrown") }
        catch is CancellationError {} catch {}

        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        // First fetch (4,000 served before the cancel), the corrupt resume (6,000), then
        // a whole fetch that sends no Range at all (10,000 more).
        XCTAssertEqual(server.rangeStarts, [4_000], "the corrupt bytes are never resumed a second time")
        XCTAssertEqual(server.servedBytes, 4_000 + 6_000 + 10_000,
                       "after the checksum failure the whole file is fetched")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body,
                       "the installed file is the real content, not the corrupt resume")
    }
}
