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

    func test_ordinarySessionRequestToReservedHostIsRefusedAndRecorded() async throws {
        NetworkDependencyGuard.install()
        _ = NetworkDependencyGuard.drainViolations()

        // An ORDINARY session, exactly like production code builds one: a
        // default configuration, untouched by the guard API. The factory
        // swizzle must have armed it at bundle load. (.shared is not usable
        // for the control: the host app creates it before this bundle loads,
        // so its resolved protocol stack predates the guard — see the
        // guard's header.) Immediate-fail is suspended here because
        // XCTExpectFailure does not absorb issues recorded across the async
        // await boundary (measured); this control's own test proves the
        // immediate-fail path separately and synchronously below.
        NetworkDependencyGuard.suspendImmediateFailure(true)
        defer { NetworkDependencyGuard.suspendImmediateFailure(false) }

        let session = URLSession(configuration: .default)
        do {
            // The code under test swallows the error and carries on — the
            // pattern that makes a connection error alone insufficient.
            _ = try? await session.data(from: controlURL)
        }

        let lines = NetworkDependencyGuard.drainViolations()
        XCTAssertEqual(lines.count, 1, "expected exactly one recorded violation, got \(lines)")
        XCTAssertTrue(lines.first?.contains("unit-guard-control.invalid") ?? false,
                      "recorded violation does not name the control URL: \(lines.first ?? "nil")")
    }

    /// Proves the immediate-fail path: a violation recorded from the test's
    /// own (synchronous) execution context becomes an unexpected failure the
    /// matcher absorbs; a matcher miss turns this suite red.
    func test_immediateFailureIsRecordedAgainstTheRunningTest() {
        NetworkDependencyGuard.install()
        _ = NetworkDependencyGuard.drainViolations()

        XCTExpectFailure("the guard must fail the offending test immediately") { issue in
            issue.compactDescription.contains("reached the real network")
        }
        let request = URLRequest(url: controlURL)
        let line = NetworkDependencyGuard.record(request)
        XCTAssertNotNil(line, "a non-loopback request must be recorded as a violation")
        XCTAssertTrue(Thread.isMainThread, "this proof depends on the synchronous main-thread context")
    }

    func test_existingStubStillWinsOverTheGuard() async throws {
        NetworkDependencyGuard.install()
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
