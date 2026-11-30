import XCTest

/// Proves the network-dependency guard works before the offline run trusts it.
/// The control request goes to a REAL public host: with the guard installed it
/// must be refused in-process (`NSURLErrorNotConnectedToInternet`), never
/// answered, and recorded. If this test fails, every "no network failures"
/// verdict is untrustworthy.
final class NetworkDependencyGuardControlTests: NetworkDependencyGuardTestCase {
    func test_deliberateRequestToRealHostIsRefusedAndRecorded() async throws {
        NetworkDependencyGuard.install()
        _ = NetworkDependencyGuard.drainViolations()

        // The guard fails THIS test for making the request (a connection error
        // alone could be swallowed by code under test). The failure is expected
        // here — this is the control proving the guard fires — so it is wrapped
        // as expected; the assertion below proves it was actually reported.
        XCTExpectFailure("the guard must fail this test for the deliberate real-host request") { issue in
            issue.compactDescription.contains("reached the real network")
        }

        let session = URLSession(configuration: NetworkDependencyGuard.guarded(.ephemeral))
        var request = URLRequest(url: URL(string: "https://api.pocketcasts.com/")!)
        request.timeoutInterval = 5

        let started = Date()
        do {
            // A refusal is the expected outcome; a response means the guard did
            // NOT claim the request and the run's offline verdict is void.
            _ = try await session.data(for: request)
            XCTFail("request to api.pocketcasts.com was ANSWERED — the guard did not claim it; offline run verdicts are void")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet,
                           "expected the guard's refusal, got a different URLError (a real network response or timeout)")
        }
        // Refusal must be local: nothing waited on the internet for it.
        XCTAssertLessThan(Date().timeIntervalSince(started), 3,
                          "refusal took too long — the request may have left the machine")

        let lines = NetworkDependencyGuard.drainViolations()
        XCTAssertEqual(lines.count, 1, "expected exactly one recorded violation")
        XCTAssertTrue(lines.first?.contains("api.pocketcasts.com") ?? false,
                      "recorded violation does not name the control URL: \(lines.first ?? "nil")")
    }

    func test_loopbackRequestsPassThroughTheGuard() throws {
        // The guard must decline loopback so local servers/fixtures still work.
        XCTAssertFalse(GuardURLProtocol.canInit(with: URLRequest(url: URL(string: "http://127.0.0.1:8080/")!)))
        XCTAssertFalse(GuardURLProtocol.canInit(with: URLRequest(url: URL(string: "http://localhost/x")!)))
        // And claim a real host.
        XCTAssertTrue(GuardURLProtocol.canInit(with: URLRequest(url: URL(string: "https://api.pocketcasts.com/")!)))
    }
}
