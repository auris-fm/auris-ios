@testable import podcasts
import XCTest

/// The staging build's log uploader (debug-log-upload.md, Client). Everything here runs against a
/// stub transport, so no test needs the staging route.
final class DebugLogSinkTests: XCTestCase {

    /// Answers with a fixed status and records what it was sent.
    private final class StubTransport: URLProtocol, @unchecked Sendable {
        static let recorder = StubRecorder()
        static var status = 204

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let body = Self.recorder.record(request),
               let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                Self.recorder.recordBody(payload)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    final class StubRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var requests: [URLRequest] = []
        private(set) var bodies: [[String: Any]] = []

        @discardableResult
        func record(_ request: URLRequest) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            requests.append(request)
            // URLProtocol hands the body over as a stream, not as `httpBody`.
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                stream.close()
                return data
            }
            return request.httpBody
        }

        func recordBody(_ body: [String: Any]) {
            lock.lock()
            bodies.append(body)
            lock.unlock()
        }

        func reset() {
            lock.lock()
            requests = []
            bodies = []
            lock.unlock()
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return requests.count
        }
    }

    private let fields = DebugLogSink.BatchFields(
        installId: "11111111-2222-3333-4444-555555555555",
        platform: "ios",
        appVersion: "8.0",
        build: "100",
        commit: "abcdef"
    )

    override func setUp() {
        super.setUp()
        StubTransport.recorder.reset()
        StubTransport.status = 204
        URLProtocol.registerClass(StubTransport.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubTransport.self)
        StubTransport.recorder.reset()
        super.tearDown()
    }

    private func makeSink(token: String? = "tok", transform: @escaping (String) -> String = { $0 }) -> DebugLogSink {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubTransport.self]
        return DebugLogSink(
            endpoint: URL(string: "https://api-staging.auris.fm/api/v1/debug/logs")!,
            fields: { self.fields },
            token: { token },
            session: URLSession(configuration: configuration),
            transform: transform
        )
    }

    private func awaitFlush(_ sink: DebugLogSink) async {
        await sink.flush()?.value
    }

    // MARK: - Sending

    func testALineIsSentWithTheBatchFields() async throws {
        let sink = makeSink()
        sink.record(level: "info", tag: "[Test]", message: "hello")
        await awaitFlush(sink)

        XCTAssertEqual(StubTransport.recorder.count, 1)
        let body = try XCTUnwrap(StubTransport.recorder.bodies.first)
        XCTAssertEqual(body["install_id"] as? String, fields.installId)
        XCTAssertEqual(body["platform"] as? String, "ios")
        XCTAssertEqual(body["app_version"] as? String, "8.0")
        XCTAssertEqual(body["build"] as? String, "100")
        XCTAssertEqual(body["commit"] as? String, "abcdef")
        let lines = try XCTUnwrap(body["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?["message"] as? String, "hello")
        XCTAssertEqual(lines.first?["level"] as? String, "info")
        XCTAssertEqual(lines.first?["tag"] as? String, "[Test]")
    }

    /// A line logged while a voice turn is active carries that turn's request id, so it can be
    /// found together with the turn's own lines.
    func testALineLoggedDuringAVoiceTurnCarriesItsRequestID() async throws {
        let sink = makeSink()
        sink.setCurrentRequestId("turn-1")
        sink.record(level: "info", tag: "", message: "during the turn")
        sink.setCurrentRequestId(nil)
        sink.record(level: "info", tag: "", message: "after the turn")
        await awaitFlush(sink)

        let lines = try XCTUnwrap(StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.first?["request_id"] as? String, "turn-1")
        XCTAssertNil(lines.last?["request_id"])
    }

    /// Redaction happens before anything leaves the device.
    func testALineIsRedactedBeforeItIsSent() async throws {
        let sink = makeSink(transform: DebugLogRedactor.redact)
        sink.record(level: "info", tag: "", message: "auth Bearer abc.def-123 for someone@example.com token eyJhbGciOi.eyJzdWIi.sig")
        await awaitFlush(sink)

        let message = try XCTUnwrap((StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])?.first?["message"] as? String)
        XCTAssertFalse(message.contains("abc.def-123"))
        XCTAssertFalse(message.contains("someone@example.com"))
        XCTAssertFalse(message.contains("eyJhbGciOi.eyJzdWIi.sig"))
        XCTAssertTrue(message.contains("<redacted-email>"))
    }

    /// A full queue drops the oldest lines and says how many, rather than growing without bound.
    func testAFullQueueDropsTheOldestLinesAndReportsTheCount() async throws {
        let sink = makeSink()
        for index in 0..<(DebugLogSink.maxQueueLines + 25) {
            sink.record(level: "info", tag: "", message: "line \(index)")
        }
        await awaitFlush(sink)

        let body = try XCTUnwrap(StubTransport.recorder.bodies.first)
        XCTAssertEqual(body["dropped"] as? Int, 25)
        let lines = try XCTUnwrap(body["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.count, DebugLogSink.maxBatchLines)
        XCTAssertEqual(lines.first?["message"] as? String, "line 25")
    }

    /// A line over 2 KiB is cut and marked, so the batch stays within the route's limit.
    func testALineOverTheLimitIsCutAndMarked() async throws {
        let sink = makeSink()
        let long = String(repeating: "x", count: DebugLogSink.maxLineBytes + 500)
        sink.record(level: "info", tag: "", message: long)
        await awaitFlush(sink)

        let line = try XCTUnwrap((StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])?.first)
        XCTAssertEqual(line["cut"] as? Bool, true)
        XCTAssertLessThanOrEqual((line["message"] as? String)?.utf8.count ?? .max, DebugLogSink.maxLineBytes)
    }

    // MARK: - Failure and sign-in

    func testNothingIsSentWhileSignedOut() async {
        let sink = makeSink(token: nil)
        sink.record(level: "info", tag: "", message: "signed out")
        await awaitFlush(sink)

        XCTAssertEqual(StubTransport.recorder.count, 0)
    }

    func testATransientFailureIsRetriedOnce() async {
        StubTransport.status = 503
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "flaky")
        await awaitFlush(sink)
        // The retry runs on its own task after the one-second spacing.
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))

        XCTAssertEqual(StubTransport.recorder.count, 2, "a 5xx is retried exactly once")
    }

    func testAClientErrorIsDroppedWithoutARetry() async {
        StubTransport.status = 400
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "bad batch")
        await awaitFlush(sink)
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))

        XCTAssertEqual(StubTransport.recorder.count, 1)
    }

    /// The uploader must never slow the app: 10,000 log calls on the calling thread return within
    /// a fixed bound.
    func testRecordingNeverBlocksTheLoggingThread() {
        let sink = makeSink()
        let started = Date()
        for index in 0..<10_000 {
            sink.record(level: "info", tag: "", message: "line \(index)")
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 2.0, "10,000 log calls took \(elapsed)s")
    }
}
