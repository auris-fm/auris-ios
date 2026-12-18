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
    private var shouldIgnoreRange = false
    private let lock = NSLock()
    private(set) var rangeStarts: [UInt64] = []
    private(set) var servedBytes: UInt64 = 0
    private var listener: NWListener?
    private var portValue: UInt16 = 0
    private let queue = DispatchQueue(label: "RangeLoopbackServer")

    init(body: Data = RangeLoopbackServer.body) {
        self.bodyData = body
    }

    func start(ignoringRange: Bool = false) throws -> URL {
        shouldIgnoreRange = ignoringRange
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
        let (status, payload, contentRange): (String, Data, String?)
        lock.lock()
        if let rangeStart, rangeStart < total {
            rangeStarts.append(rangeStart)
            if shouldIgnoreRange {
                // A server that ignores Range: the full body with 200.
                status = "200 OK"
                payload = bodyData
                contentRange = nil
                servedBytes += total
            } else {
                let suffix = bodyData.suffix(from: Int(rangeStart))
                status = "206 Partial Content"
                payload = suffix
                contentRange = "bytes \(rangeStart)-\(total - 1)/\(total)"
                servedBytes += UInt64(suffix.count)
            }
        } else {
            status = "200 OK"
            payload = bodyData
            contentRange = nil
            servedBytes += total
        }
        lock.unlock()
        var head = "HTTP/1.1 \(status)\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n"
        if let contentRange {
            head += "Content-Range: \(contentRange)\r\nAccept-Ranges: bytes\r\n"
        }
        head += "\r\n"
        connection.send(content: .init(Data(head.utf8) + payload), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// The plan download must survive a force-quit mid-file (Merlin's run restarted from
/// 0% on every relaunch): partial bytes persist as `<final>.part` in the plan root,
/// the next run asks the server for ONLY the missing bytes with an HTTP `Range`
/// request, requires `206` + a matching `Content-Range`, and otherwise starts that
/// file over. The final SHA-256 check still gates the install, so a bad resume can
/// never place a corrupt model.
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

    /// Red on any tree whose plan path cannot resume: it would re-fetch all 10,000
    /// bytes without a Range header while a 4,000-byte partial already sits on disk.
    func test_aPartialFetchResumesWithRangeAndInstallsVerifiedBytes() async throws {
        let url = try server.start()
        let part = dir.appendingPathComponent("sensevoice-model/model.bin.part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(RangeLoopbackServer.body.prefix(4_000)).write(to: part)

        let downloader = ModelDownloader()
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        XCTAssertEqual(server.rangeStarts, [4_000], "resume must ask for exactly the missing bytes")
        XCTAssertEqual(server.servedBytes, 6_000, "only the missing suffix may be served")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body)
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "the partial must be consumed, not left behind")
    }

    /// A CORRUPT partial must never be resumed into the final file. The resume succeeds
    /// and the bytes still fail SHA-256: those bytes are thrown away and the SAME run
    /// fetches the whole file again, so the next launch does not inherit the damage.
    func test_aCorruptPartialFailsTheChecksumAndTheFileIsFetchedWhole() async throws {
        let url = try server.start()
        let part = dir.appendingPathComponent("sensevoice-model/model.bin.part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Right length and position, wrong content.
        try Data(repeating: 0x00, count: 4_000).write(to: part)

        let downloader = ModelDownloader()
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        // The recovery is a WHOLE fetch, so it sends no Range at all: one resume, then a
        // plain GET for the entire body. That total byte count is the proof.
        XCTAssertEqual(server.rangeStarts, [4_000],
                       "the corrupt bytes are never resumed a second time")
        XCTAssertEqual(server.servedBytes, 6_000 + 10_000,
                       "after the checksum failure the whole file is fetched")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body,
                       "the installed file is the real content, not the corrupt prefix")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "the corrupt partial is gone")
    }

    /// A server that ignores Range (answers 200) must not produce a corrupt install:
    /// the client restarts that file from scratch and the checksum still gates it.
    func test_aServerThatIgnoresRange_restartsTheFileAndStillVerifies() async throws {
        let url = try server.start(ignoringRange: true)
        let part = dir.appendingPathComponent("sensevoice-model/model.bin.part")
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(RangeLoopbackServer.body.prefix(4_000)).write(to: part)

        let downloader = ModelDownloader()
        let result = await downloader.download(files: files(url: url), progress: nil, to: dir)
        guard case .success = result else { return XCTFail("download failed: \(result)") }

        XCTAssertEqual(server.rangeStarts, [4_000], "a resume is still attempted first")
        XCTAssertEqual(server.servedBytes, 10_000, "the file restarts when the server answers 200")
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("sensevoice-model/model.bin")), RangeLoopbackServer.body)
    }
}
