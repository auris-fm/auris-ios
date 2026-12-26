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

    func test_cleaningUpSomeoneElsesLeak_isNotABlame() {
        let dirty = HostSessionState(syncingEmail: "leaker@example.com", accessToken: "stored-token")
        XCTAssertNil(HostSessionState.leakIssue(started: dirty, ended: clean),
                     "a test that ends with the host cleaner than it found it is not a leaker")
    }

    func test_replacingSomeoneElsesLeakWithAnother_isReported() {
        let dirty = HostSessionState(syncingEmail: "leaker@example.com", accessToken: nil)
        let ended = HostSessionState(syncingEmail: "second@example.com", accessToken: nil)
        let issue = HostSessionState.leakIssue(started: dirty, ended: ended)
        XCTAssertNotNil(issue, "a test that changes the leftover account and does not put it back is a leak")
        XCTAssertTrue(issue?.compactDescription.contains("second@example.com") ?? false)
    }

    func test_replacingALeftoverTokenWithAnother_isReported() {
        let dirty = HostSessionState(syncingEmail: nil, accessToken: "stored-token")
        let ended = HostSessionState(syncingEmail: nil, accessToken: "other-token")
        let issue = HostSessionState.leakIssue(started: dirty, ended: ended)
        XCTAssertNotNil(issue, "a test that replaces the leftover token and does not put it back is a leak")
        XCTAssertTrue(issue?.compactDescription.contains("syncingV2Token") ?? false)
    }

    func test_hostStateReadsTheHostStores() {
        XCTAssertEqual(HostSessionState.read(),
                       HostSessionState(syncingEmail: ServerSettings.syncingEmail(),
                                        accessToken: ServerSettings.syncingV2Token))
    }
}

/// The hook itself, not just the rule: a test that leaves a host account behind and
/// restores it only in `tearDown()` — which runs AFTER the guard's teardown block —
/// must be failed by the guard, naming this test. `XCTExpectFailure` absorbs the
/// failure so the control is green (a matcher miss turns the suite red), and the
/// `tearDown()` restore leaves the host as it was found.
final class HostSessionLeakGuardWiringControlTests: XCTestCase {
    private var previousEmail: String?

    override func setUp() {
        super.setUp()
        previousEmail = ServerSettings.syncingEmail()
    }

    override func tearDown() {
        ServerSettings.setSyncingEmail(email: previousEmail)
        super.tearDown()
    }

    func test_aTestThatLeavesAHostAccountAndRestoresItInTearDownIsFailedByName() {
        XCTExpectFailure("the guard must fail this test for the account it leaves behind") { issue in
            issue.compactDescription.contains("left a signed-in host account")
                && issue.compactDescription.contains("leak-guard-control@example.com")
        }
        ServerSettings.setSyncingEmail(email: "leak-guard-control@example.com")
        // No teardown block: the restore happens in tearDown(), after the guard's block.
    }
}
