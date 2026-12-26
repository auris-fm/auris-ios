import XCTest
@testable import PocketCastsServer

/// Proves the end-of-test leftover-state rule before any clean run trusts it.
///
/// The check lives in `TestNameObserver` (`NetworkDependencyGuard.swift`), in a
/// teardown block registered when the test starts — so it runs after the test's own
/// teardown blocks: a test that ends with more host session state than it started
/// with (a signed-in host account or a stored access token) is failed BY ITS OWN
/// NAME instead of the innocent test that runs after it.
final class HostSessionLeakGuardControlTests: XCTestCase {
    private let clean = HostSessionState(syncingEmail: nil, accessToken: nil)

    func test_cleanStartAndEnd_reportsNothing() {
        XCTAssertNil(HostSessionState.leakIssue(started: clean, ended: clean),
                     "a test that leaves the host as it found it is not a leak")
    }

    func test_accountLeftBehind_isReportedNamingTheAccount() {
        let leaked = HostSessionState(syncingEmail: "leaker@example.com", accessToken: nil)
        let issue = HostSessionState.leakIssue(started: clean, ended: leaked)
        XCTAssertNotNil(issue, "a test that signs the host in and does not restore it is a leak")
        XCTAssertTrue(issue?.compactDescription.contains("signed-in host account") ?? false,
                      "the issue must say what was left behind: \(issue?.compactDescription ?? "nil")")
        XCTAssertTrue(issue?.compactDescription.contains("leaker@example.com") ?? false,
                      "the issue must name the account left behind: \(issue?.compactDescription ?? "nil")")
    }

    func test_accessTokenLeftBehind_isReported() {
        let leaked = HostSessionState(syncingEmail: nil, accessToken: "stored-token")
        let issue = HostSessionState.leakIssue(started: clean, ended: leaked)
        XCTAssertNotNil(issue, "a test that stores an access token and does not restore it is a leak")
        XCTAssertTrue(issue?.compactDescription.contains("stored access token") ?? false,
                      "the issue must say what was left behind: \(issue?.compactDescription ?? "nil")")
    }

    func test_bothLeftBehind_areReportedTogether() {
        let leaked = HostSessionState(syncingEmail: "leaker@example.com", accessToken: "stored-token")
        let issue = HostSessionState.leakIssue(started: clean, ended: leaked)
        XCTAssertTrue(issue?.compactDescription.contains("signed-in host account") ?? false)
        XCTAssertTrue(issue?.compactDescription.contains("stored access token") ?? false)
    }

    func test_testRunningAfterALeaker_isNotBlamed() {
        let dirty = HostSessionState(syncingEmail: "leaker@example.com", accessToken: "stored-token")
        XCTAssertNil(HostSessionState.leakIssue(started: dirty, ended: dirty),
                     "a test that starts and ends with the same leftover state did not cause it")
    }

    func test_hostStateReadsTheHostStores() {
        XCTAssertEqual(HostSessionState.read(),
                       HostSessionState(syncingEmail: ServerSettings.syncingEmail(),
                                        accessToken: ServerSettings.syncingV2Token))
    }
}
