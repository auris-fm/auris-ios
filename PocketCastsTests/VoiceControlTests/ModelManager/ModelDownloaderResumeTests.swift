import CryptoKit
import Foundation
import Network
import XCTest
@testable import podcasts

/// A loopback HTTP server that answers Range requests the way a model host must:
/// `Range: bytes=N-` gets `206` + `Content-Range` + the suffix from N. It records
/// every range start it saw and every body byte it served, so a test can prove the
/// client asked only for the missing bytes.
private final class RangeLoopbackServer {
    enum ServerError: Error { case notReady, startFailed(Error) }

    static let body = Data((0..<10_000).map { UInt8(($0 * 31 + 7) % 251) })

    private let bodyData: Data
    private var corruptSuffix = false
    /// After the first (corrupt) response every further request gets a `404`: the
    /// recovery fetch fails, so the plan must surface that failure, not a generic one.
    private var corruptThenFail = false
    /// The first response sends only this many body bytes (with the full Content-Length)
    /// and closes the connection: a dropped connection mid-file.
    private var truncateFirstAt: Int?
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

    func start(corruptSuffix: Bool = false, corruptThenFail: Bool = false, truncateFirstAt: Int? = nil) throws -> URL {
        self.corruptSuffix = corruptSuffix
        self.corruptThenFail = corruptThenFail
        self.truncateFirstAt = truncateFirstAt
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
            served = Data(bodyData.suffix(from: Int(rangeStart)))
        } else {
            served = bodyData
        }
        if corruptSuffix || corruptThenFail, requestCount == 1 {
            // The resource moved: same length, different bytes — first fetch only,
            // so the recovery fetch can succeed.
            served = Data(repeating: 0xAB, count: served.count)
        }
        if corruptThenFail, requestCount > 1 {
            let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            lock.unlock()
            connection.send(content: .init(Data(head.utf8)), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let declareLength = served.count
        if let truncateFirstAt, requestCount == 1, truncateFirstAt < served.count {
            // The connection drops mid-file: the body stops short of its Content-Length.
            served = Data(served.prefix(truncateFirstAt))
        }
        var head: String
        if rangeStart != nil {
            head = "HTTP/1.1 206 Partial Content\r\nContent-Length: \(declareLength)\r\n"
            head += "Content-Range: bytes \(rangeStart!)-\(total - 1)/\(total)\r\nAccept-Ranges: bytes\r\n"
        } else {
            head = "HTTP/1.1 200 OK\r\nContent-Length: \(declareLength)\r\nAccept-Ranges: bytes\r\n"
        }
        head += "ETag: \"test\"\r\nConnection: close\r\n\r\n"
        lock.unlock()

        let account: (Int) -> Void = { [weak self] n in
            guard let self else { return }
            self.lock.lock(); self.servedBytes += UInt64(n); self.lock.unlock()
        }
        account(served.count)
        connection.send(content: .init(Data(head.utf8) + served),
                        completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// The plan download must survive an interruption mid-file: the background session
/// keeps transfers alive across a kill; a finished download arrives parked and is
/// claimed; and a task the system DID cancel hands back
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

    /// A CORRUPT transfer must never be installed. The fetch completes and the bytes
    /// still fail SHA-256 (the resource moved, or a resume mixed two versions): those
    /// bytes are thrown away and the SAME run fetches the whole file again.
    func test_aCorruptTransferFailsTheChecksumAndTheFileIsFetchedWhole() async throws {
        let url = try server.start(corruptSuffix: true)
        let transport = BackgroundModelTransport(identifier: "fm.auris.model-downloads.tests-\(UUID().uuidString)")
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        // First fetch served corrupt bytes; the recovery is a WHOLE fetch of good
        // bytes — from byte 0, with no Range, so a kept bad resume prefix could never
        // poison the retry.
        XCTAssertEqual(server.requestCount, 2, "the corrupt bytes are discarded and fetched once more")
        XCTAssertTrue(server.rangeStarts.isEmpty, "the refetch must be whole: no Range header on the recovery fetch")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body,
                       "the installed file is the real content, not the corrupt transfer")
    }

    /// A refetch that FAILS surfaces its own error, not a generic `downloadFailed`:
    /// the caller (retry button, status surface) must be able to tell "bad bytes"
    /// from "server gone". The recovery fetch here answers `404`.
    func test_aFailedRefetchSurfacesItsOwnError() async throws {
        let url = try server.start(corruptThenFail: true)
        let transport = BackgroundModelTransport(identifier: "fm.auris.model-downloads.tests-\(UUID().uuidString)")
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .failure(let error) = result, case podcasts.ModelError.httpStatus(let code) = error else {
            return XCTFail("the plan must fail with the refetch's HTTP status, got: \(result)")
        }
        XCTAssertEqual(code, 404, "the surfaced error must be the refetch's own status")
    }

    /// A dropped connection mid-file must resume from the byte it reached, not start over:
    /// the connection dies after 4 000 of 10 000 bytes, the transport's session picks the
    /// transfer up again with the resume data URLSession handed back — the server sees a
    /// Range request starting at 4 000 and serves only the remaining 6 000 bytes.
    func test_aDroppedConnection_resumesFromTheByteItReached_noSecondFullFetch() async throws {
        let url = try server.start(truncateFirstAt: 4_000)
        let transport = BackgroundModelTransport(identifier: "fm.auris.model-downloads.tests-\(UUID().uuidString)")
        let downloader = ModelDownloader(transport: transport)
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("the interrupted transfer must still finish: \(result)") }
        XCTAssertEqual(server.rangeStarts.first, 4_000,
                       "the second request asks the server only for the missing bytes (Range start = bytes already received)")
        XCTAssertEqual(server.servedBytes, UInt64(RangeLoopbackServer.body.count),
                       "the server served the body once in total: the 4 000 received bytes + the remaining 6 000")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body,
                       "the resumed download reassembles the complete file")
    }

}
