import XCTest

/// Proves the network-dependency guard works before any offline verdict trusts
/// it. The control request goes to a RESERVED test hostname (RFC 2606
/// `.invalid`, never resolved, never a live service): with the guard installed
/// it must be refused in-process, never answered, and recorded — even through
/// an ORDINARY, unmodified production-style session whose error is swallowed.
final class NetworkDependencyGuardControlTests: NetworkDependencyGuardTestCase {
    /// RFC 2606 reserved TLD; the request never leaves the machine even without
    /// the guard (DNS cannot resolve it), so the control isolates the guard's
    /// behaviour from any live service.
    private let controlURL = URL(string: "https://unit-guard-control.invalid/")!

    /// End-to-end control through the INSTALLED path only: the Obj-C `+load`
    /// bootstrap is the sole installer — this test does not call install().
    /// An ordinary `URLSession(configuration: .default)` session, exactly as
    /// production builds one, makes a request whose error is swallowed and the
    /// caller returns immediately. The guard must (1) refuse the request
    /// in-process, (2) record it, and (3) fail THIS test — wrapped in
    /// XCTExpectFailure so a matcher miss turns the suite red. Synchronous on
    /// the main thread on purpose: XCTExpectFailure does not absorb issues
    /// recorded across an async `await` boundary (measured), but does absorb
    /// them in a synchronous test, which is also exactly the hard case — the
    /// caller blocks on the request, and the loader must still deliver the
    /// failure without a main-queue round trip.
    func test_ordinarySessionRequestToReservedHostIsRefusedRecordedAndFailsThisTest() {
        _ = NetworkDependencyGuard.drainViolations()

        XCTExpectFailure("the guard must fail this test for the deliberate request") { issue in
            issue.compactDescription.contains("reached the real network")
        }

        let session = URLSession(configuration: .default)
        let finished = DispatchSemaphore(value: 0)
        // The code under test swallows the error and returns immediately —
        // the pattern that makes a connection error alone insufficient.
        let task = session.dataTask(with: controlURL) { _, _, _ in finished.signal() }
        task.resume()
        _ = finished.wait(timeout: .now() + 10)
        _ = task.error // swallowed, like production code does

        let lines = NetworkDependencyGuard.drainViolations()
        XCTAssertEqual(lines.count, 1, "expected exactly one recorded violation, got \(lines)")
        XCTAssertTrue(lines.first?.contains("unit-guard-control.invalid") ?? false,
                      "recorded violation does not name the control URL: \(lines.first ?? "nil")")
    }

    /// Proves the immediate-fail path: a violation recorded from the test's
    /// own (synchronous) execution context becomes an unexpected failure the
    /// matcher absorbs; a matcher miss turns this suite red.
    private final class IssueSeen {
        private let lock = NSLock()
        private var value = false
        var seen: Bool { lock.withLock { value } }
        func hit() { lock.withLock { value = true } }
    }

    func test_immediateFailureIsRecordedAgainstTheRunningTest() {
        _ = NetworkDependencyGuard.drainViolations()

        // The matcher runs while the expectation is active — inside THIS test
        // method. Hitting it proves the guard attached the failure to the
        // running case during record(), independent of the base class's
        // teardown drain (which is emptied below, so it cannot carry this
        // control).
        let seen = IssueSeen()
        XCTExpectFailure("the guard must fail the offending test immediately") { issue in
            let match = issue.compactDescription.contains("reached the real network")
            if match { seen.hit() }
            return match
        }
        let request = URLRequest(url: controlURL)
        let line = NetworkDependencyGuard.record(request)
        XCTAssertNotNil(line, "a non-loopback request must be recorded as a violation")
        XCTAssertTrue(Thread.isMainThread, "this proof depends on the synchronous main-thread context")
        _ = NetworkDependencyGuard.drainViolations()
        XCTAssertTrue(seen.seen, "the failure must be attached during record(), not later via teardown")
    }

    func test_existingStubStillWinsOverTheGuard() async throws {
        _ = NetworkDependencyGuard.drainViolations()

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingStubURLProtocol.self]
        NetworkDependencyGuard.assertStubbed(config, stub: RecordingStubURLProtocol.self)

        let session = URLSession(configuration: config)
        let (data, _) = try await session.data(from: URL(string: "https://unit-guard-control.invalid/stub")!)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "stub-ok",
                       "the stub should have answered before the guard saw the request")
        XCTAssertTrue(NetworkDependencyGuard.drainViolations().isEmpty,
                      "the guard must not record requests a stub already handled")
    }

    func test_loopbackPassesThroughAndRealHostIsClaimed() {
        XCTAssertFalse(GuardURLProtocol.canInit(with: URLRequest(url: URL(string: "http://127.0.0.1:8080/")!)),
                       "loopback must fall through to the real handler")
        XCTAssertFalse(GuardURLProtocol.canInit(with: URLRequest(url: URL(string: "http://localhost/x")!)),
                       "loopback must fall through to the real handler")
        XCTAssertTrue(GuardURLProtocol.canInit(with: URLRequest(url: controlURL)),
                      "a non-loopback host must be claimed by the guard")
    }
}

/// Minimal stub proving stubs keep precedence over the guard.
private final class RecordingStubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Data("stub-ok".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
