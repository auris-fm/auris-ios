@testable import podcasts
import XCTest

/// The staging build's log uploader (debug-log-upload.md, Client). Everything here runs against a
/// stub transport, so no test needs the staging route.
final class DebugLogSinkTests: XCTestCase {

    /// Answers with a fixed status, records what it was sent, and can park inside a request so a
    /// test can hold a send open.
    private final class StubTransport: URLProtocol, @unchecked Sendable {
        static let recorder = StubRecorder()
        static var status = 204
        /// When set, each request parks on this semaphore (up to 5s) before answering.
        static var parkOn: DispatchSemaphore?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let park = Self.parkOn { _ = park.wait(timeout: .now() + 5) }
            if let body = Self.recorder.record(request) {
                Self.recorder.recordSize(body.count)
                if let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    Self.recorder.recordBody(payload)
                }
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
        private(set) var payloadSizes: [Int] = []
        /// When each request reached the transport, in arrival order.
        private(set) var sendTimes: [Date] = []

        @discardableResult
        func record(_ request: URLRequest) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            requests.append(request)
            sendTimes.append(Date())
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

        func recordSize(_ size: Int) {
            lock.lock()
            payloadSizes.append(size)
            lock.unlock()
        }

        func reset() {
            lock.lock()
            requests = []
            bodies = []
            payloadSizes = []
            sendTimes = []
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
        StubTransport.parkOn = nil
        URLProtocol.registerClass(StubTransport.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(StubTransport.self)
        StubTransport.recorder.reset()
        StubTransport.parkOn = nil
        super.tearDown()
    }

    private func makeSink(transform: @escaping (String) -> String = { $0 }) -> DebugLogSink {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubTransport.self]
        return DebugLogSink(
            endpoint: URL(string: "https://api-staging.auris.fm/api/v1/debug/logs")!,
            fields: { self.fields },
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

    /// A turn settling clears the id only if it is still its own: with barge-in a newer turn
    /// is admitted while the older one settles, and an unconditional clear would erase the
    /// newer turn's attribution from lines logged after it.
    func testATurnSettlingKeepsANewerTurnsRequestID() async throws {
        let sink = makeSink()
        // Turn A is admitted and logged; turn B barges in and is admitted while A is
        // still settling; A then settles. A's clear must not erase B's attribution,
        // and B settling later must leave the log unattributed.
        sink.setCurrentRequestId("turn-a")
        sink.record(level: "info", tag: "", message: "a1")
        sink.setCurrentRequestId("turn-b")
        sink.record(level: "info", tag: "", message: "b1")
        sink.clearCurrentRequestId(if: "turn-a")
        sink.record(level: "info", tag: "", message: "b2")
        sink.clearCurrentRequestId(if: "turn-b")
        sink.record(level: "info", tag: "", message: "unattributed")
        await awaitFlush(sink)

        let lines = try XCTUnwrap(StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])
        XCTAssertEqual(lines.first?["request_id"] as? String, "turn-a")
        XCTAssertEqual(lines.dropFirst().first?["request_id"] as? String, "turn-b")
        XCTAssertEqual(lines.dropFirst(2).first?["request_id"] as? String, "turn-b")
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
    /// The queue keeps its newest lines: the first line sent is the first survivor.
    func testAFullQueueDropsTheOldestLinesAndReportsTheCount() async throws {
        let sink = makeSink()
        for index in 0..<(DebugLogSink.maxQueueLines + 25) {
            sink.record(level: "info", tag: "", message: "line \(index)")
        }
        await awaitFlush(sink)

        let body = try XCTUnwrap(StubTransport.recorder.bodies.first)
        XCTAssertEqual(body["dropped"] as? Int, 25)
        let lines = try XCTUnwrap(body["lines"] as? [[String: Any]])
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

    /// A batch is bounded by the route's byte limit, not just the line count, and a tick sends
    /// at most one: the rest of an over-limit queue waits for the next tick, so two sends are
    /// always at least a second apart.
    func testAnOverLimitQueueGoesOutOneBoundedBatchPerTick() async {
        let sink = makeSink()
        for index in 0..<150 {
            sink.record(level: "info", tag: "", message: String(repeating: "x", count: 1200) + " \(index)")
        }
        await awaitFlush(sink)

        XCTAssertEqual(StubTransport.recorder.payloadSizes.count, 1, "a tick sends exactly one batch")
        XCTAssertLessThanOrEqual(StubTransport.recorder.payloadSizes[0], DebugLogSink.maxBatchBytes, "the payload exceeded the route's byte limit")
        XCTAssertEqual(StubTransport.recorder.bodies.first?["dropped"] as? Int, 0)

        // The next tick takes the rest, still within the limit and still one payload.
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))
        await awaitFlush(sink)
        XCTAssertEqual(StubTransport.recorder.payloadSizes.count, 2)
        XCTAssertLessThanOrEqual(StubTransport.recorder.payloadSizes[1], DebugLogSink.maxBatchBytes)
    }

    /// Lines logged while a send is in flight must never be lost to the tick's own bookkeeping:
    /// the unsent tail of the drained batch goes back in front of everything newer (keep-newest),
    /// and a tail that no longer fits a full queue is counted as dropped, never silently kept.
    func testALineLoggedWhileASendIsInFlightKeepsTheQueueNewest() async throws {
        StubTransport.parkOn = DispatchSemaphore(value: 0)
        defer { StubTransport.parkOn = nil }
        let sink = makeSink()
        let old = String(repeating: "o", count: 1200)
        for index in 0..<200 {
            sink.record(level: "info", tag: "", message: old + " old\(index)")
        }
        let sendTask = sink.flush()
        try await Task.sleep(nanoseconds: 200_000_000)
        for index in 0..<DebugLogSink.maxQueueLines {
            sink.record(level: "info", tag: "", message: "new\(index)")
        }
        StubTransport.parkOn?.signal()
        _ = await sendTask?.value

        // The first payload is only the lines that fit; its lines are all old ones.
        let first = try XCTUnwrap(StubTransport.recorder.bodies.first)
        XCTAssertEqual(first["dropped"] as? Int, 0)
        let firstLines = try XCTUnwrap(first["lines"] as? [[String: Any]])
        XCTAssertTrue(try XCTUnwrap(firstLines.allSatisfy { ($0["message"] as? String)?.contains("old") ?? false }))
        let taken = firstLines.count

        // The tail could not fit the now-full queue: counted as dropped, and the queue's
        // newest lines go out next, oldest of them first.
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))
        await awaitFlush(sink)
        let second = try XCTUnwrap(StubTransport.recorder.bodies.last)
        XCTAssertEqual(second["dropped"] as? Int, 200 - taken, "the unsent tail that no longer fits is counted, not lost")
        let secondLines = try XCTUnwrap(second["lines"] as? [[String: Any]])
        XCTAssertEqual(secondLines.first?["message"] as? String, "new0")
        XCTAssertTrue(try XCTUnwrap(secondLines.allSatisfy { ($0["message"] as? String)?.hasPrefix("new") ?? false }))
    }

    /// Refilling the ring after a drain that put lines back must count only real evictions:
    /// slots left stale by the drain must not be reported as dropped lines.
    func testAQueueThatRefillsAfterAPutBackCountsOnlyRealEvictions() async throws {
        let sink = makeSink()
        let heavy = String(repeating: "h", count: 1200)
        for index in 0..<250 {
            sink.record(level: "info", tag: "", message: heavy + " old\(index)")
        }
        await awaitFlush(sink)
        let taken = (StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])?.count ?? 0
        XCTAssertLessThan(taken, 250, "the byte limit must split, leaving a tail to put back")

        // The tail went back in front; filling past capacity now evicts exactly the overflow.
        for index in 0..<DebugLogSink.maxQueueLines {
            sink.record(level: "info", tag: "", message: "new\(index)")
        }
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))
        await awaitFlush(sink)

        let second = try XCTUnwrap(StubTransport.recorder.bodies.last)
        let evictions = 250 - taken
        XCTAssertEqual(second["dropped"] as? Int, evictions, "only the \(evictions) genuinely evicted lines are counted")
        let secondLines = try XCTUnwrap(second["lines"] as? [[String: Any]])
        XCTAssertEqual(secondLines.first?["message"] as? String, "new0")
    }

    /// The byte limit splits at the exact line, with every comma and the whole fixed prefix
    /// counted: Android's running total hid two undercounts (missing commas, a zero-byte
    /// prefix) until a test like this compared the real encoded body to the arithmetic.
    func testTheByteLimitSplitsAtTheExactLineAndCountsEveryComma() async throws {
        let sink = makeSink()
        let fields = self.fields
        let lineText = String(repeating: "y", count: 1000)
        for index in 0..<200 {
            sink.record(level: "info", tag: "", message: lineText + " \(index)")
        }

        // The arithmetic the take is supposed to match: the empty body's fixed prefix (minus
        // its empty `[]`), each line's encoded size, and one comma between lines.
        let empty = try XCTUnwrap(DebugLogSink.body(
            DebugLogSink.OutgoingBatch(payloadLines: [], dropped: 0),
            fields: fields
        ))
        // The empty body is the framing: its `[]` is exactly the brackets the real body keeps.
        let prefix = empty.count
        let sizes = (0..<200).map { index -> Int in
            let (text, cut) = DebugLogSink.cutToLimit(lineText + " \(index)")
            let line = DebugLogSink.Payload.Line(
                ts: "2026-12-17T09:24:35.123Z", level: "info", tag: "", message: text,
                requestId: nil, cut: cut ? true : nil
            )
            return DebugLogSink.lineSize(line)
        }
        var expected = 0
        var total = prefix
        for size in sizes {
            let addition = size + (expected == 0 ? 0 : 1)
            guard total + addition <= DebugLogSink.maxBatchBytes, expected + 1 <= DebugLogSink.maxBatchLines else { break }
            total += addition
            expected += 1
        }
        XCTAssertGreaterThan(expected, 0)
        XCTAssertLessThan(expected, 200, "the byte limit, not the line count, must decide the split")

        await awaitFlush(sink)
        let sentBody = StubTransport.recorder.payloadSizes.first ?? 0
        let lines = try XCTUnwrap(StubTransport.recorder.bodies.first?["lines"] as? [[String: Any]])
        XCTAssertLessThanOrEqual(sentBody, DebugLogSink.maxBatchBytes)
        XCTAssertEqual(sentBody, total, "the real body must match prefix + lines + commas exactly")
        XCTAssertEqual(lines.count, expected, "the split must land on the exact line the arithmetic says")

        // The queue resumes exactly where the split left off.
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))
        await awaitFlush(sink)
        let nextLines = try XCTUnwrap(StubTransport.recorder.bodies.last?["lines"] as? [[String: Any]])
        XCTAssertEqual(nextLines.first?["message"] as? String, lineText + " \(expected)")
    }

    /// The drop count rides on the first batch of a full queue only, so the server cannot add
    /// it up once per batch.
    func testTheDropCountRidesOnlyOnTheFirstBatchOfAFullQueue() async throws {
        let sink = makeSink()
        for index in 0..<(DebugLogSink.maxQueueLines + 25) {
            sink.record(level: "info", tag: "", message: String(repeating: "x", count: 1200) + " \(index)")
        }
        await awaitFlush(sink)
        XCTAssertEqual(try XCTUnwrap(StubTransport.recorder.bodies.first?["dropped"] as? Int), 25)

        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))
        await awaitFlush(sink)
        XCTAssertEqual(try XCTUnwrap(StubTransport.recorder.bodies.last?["dropped"] as? Int), 0)
    }

    // MARK: - Failure

    /// The staging route takes no credential: the request must go out with no Authorization
    /// header at all, signed in or not.
    func testARequestCarriesNoAuthorizationHeader() async throws {
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "anonymous")
        await awaitFlush(sink)

        let request = try XCTUnwrap(StubTransport.recorder.requests.last)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"),
                     "the unsigned route must receive no Authorization header")
    }

    func testATransientFailureIsRetriedOnce() async {
        StubTransport.status = 503
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "flaky")
        // The retry is inline in the same ordered flow, so awaiting the flush covers it.
        await awaitFlush(sink)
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

    /// A background flush inside the spacing window must still send — no timer will come for
    /// those lines — but it waits out the window rather than breaking the one-second spacing.
    func testABackgroundFlushWaitsOutTheSpacingThenSends() async throws {
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "first")
        await awaitFlush(sink)
        XCTAssertEqual(StubTransport.recorder.count, 1)

        sink.record(level: "info", tag: "", message: "leaving")
        let started = Date()
        let task = sink.flush(waitOutSpacing: true)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 0.5, "the flush must not block its caller while waiting")
        await task?.value

        XCTAssertEqual(StubTransport.recorder.count, 2, "a background flush must send inside the window")
        let firstSendAt = try XCTUnwrap(StubTransport.recorder.sendTimes.first)
        let secondSendAt = try XCTUnwrap(StubTransport.recorder.sendTimes.last)
        XCTAssertGreaterThanOrEqual(secondSendAt.timeIntervalSince(firstSendAt),
                                    DebugLogSink.minimumSendSpacing,
                                    "sends must still be at least a second apart")
    }

    /// The worker's rate limit answers 429; like any client refusal it drops the batch without
    /// a retry — a junk guard must not multiply the junk.
    func testARateLimitRefusalIsDroppedWithoutARetry() async {
        StubTransport.status = 429
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "limited")
        await awaitFlush(sink)
        try? await Task.sleep(nanoseconds: UInt64(DebugLogSink.minimumSendSpacing * 1_100_000_000))

        XCTAssertEqual(StubTransport.recorder.count, 1)
    }

    /// The uploader must never slow the app: 10,000 log calls return within a fixed bound even
    /// while a send is genuinely stalled inside its request, and the test cleans up after itself.
    func testRecordingNeverBlocksWhileASendIsStalled() async throws {
        StubTransport.parkOn = DispatchSemaphore(value: 0)
        defer { StubTransport.parkOn = nil }
        let sink = makeSink()
        sink.record(level: "info", tag: "", message: "the stalled one")
        let sendTask = sink.flush()
        // Give the sender time to reach the parked request.
        try await Task.sleep(nanoseconds: 200_000_000)

        let started = Date()
        for index in 0..<10_000 {
            sink.record(level: "info", tag: "", message: "line \(index)")
        }
        let elapsed = Date().timeIntervalSince(started)
        StubTransport.parkOn?.signal()
        _ = await sendTask?.value
        XCTAssertLessThan(elapsed, 2.0, "10,000 log calls took \(elapsed)s while a send was stalled")
    }
}
