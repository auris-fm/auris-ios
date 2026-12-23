import XCTest
@testable import PocketCastsServer
@testable import podcasts

/// accounts.md "Terms acceptance": the updated-terms notice offers
/// "Agree to updated Terms" (POST /api/v1/account/terms, which clears the
/// hold on success) and "Not now" (which leaves the recorded version and the
/// hold untouched). The decision logic is unit-tested apart from UIKit.
final class TermsNoticeTests: XCTestCase {
    private final class StubClient: TermsAccepting {
        var accepted = false
        var error: Error?
        private(set) var calls = 0
        private(set) var lastToken: String?
        func acceptTerms(accessToken: String) async throws {
            calls += 1
            lastToken = accessToken
            if let error { throw error }
            accepted = true
        }
    }

    private var previousToken: String?
    /// The terms fact lives in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        suiteName = "TermsNoticeTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        ServerSettings.syncingV2Token = previousToken
        super.tearDown()
    }

    private func termsCurrent() -> Bool {
        ServerSettings.accountTermsCurrent(defaults: defaults)
    }

    private func setTermsCurrent(_ current: Bool) {
        ServerSettings.setAccountTermsCurrent(current, defaults: defaults)
    }

    private func model(_ client: StubClient, freshToken: @escaping () async throws -> String = { "held-access-token" }) -> TermsNoticeModel {
        TermsNoticeModel(client: client, freshToken: freshToken, defaults: defaults)
    }

    func test_theNoticeIsOnlyShownWhenTheTermsAreNotCurrent() {
        XCTAssertFalse(TermsNoticeModel.shouldPresent(defaults: defaults))
        setTermsCurrent(false)
        XCTAssertTrue(TermsNoticeModel.shouldPresent(defaults: defaults))
    }

    func test_agree_postsAcceptance_andClearsTheHold() async {
        setTermsCurrent(false)
        let client = StubClient()
        let outcome = await model(client).agree()
        XCTAssertEqual(client.calls, 1, "one POST /api/v1/account/terms")
        XCTAssertEqual(client.lastToken, "held-access-token", "acceptance carries the session's access token while held")
        XCTAssertTrue(termsCurrent(), "acceptance clears the hold")
        XCTAssertEqual(outcome, .accepted)
    }

    func test_agreeFailure_keepsTheHold_andReports() async {
        setTermsCurrent(false)
        let client = StubClient()
        client.error = AccountAPIError.api(status: 503, code: "unavailable")
        let outcome = await model(client).agree()
        XCTAssertFalse(termsCurrent(), "a failed acceptance leaves the hold in place")
        guard case .failed = outcome else { return XCTFail("a failure must be reported: \(outcome)") }
    }

    func test_agree_usesTheFreshToken_soAnExpiredAccessTokenIsRefreshedFirst() async {
        setTermsCurrent(false)
        let client = StubClient()
        var refreshes = 0
        let outcome = await model(client, freshToken: { refreshes += 1; return "refreshed-access-token" }).agree()
        XCTAssertEqual(refreshes, 1, "the acceptance path asks for a fresh token")
        XCTAssertEqual(client.lastToken, "refreshed-access-token")
        XCTAssertEqual(outcome, .accepted)
    }

    func test_agree_whenTheSessionCannotBeRefreshed_reportsSignedInAgain() async {
        setTermsCurrent(false)
        let client = StubClient()
        let outcome = await model(client, freshToken: { throw APIError.TOKEN_DEAUTH }).agree()
        XCTAssertEqual(client.calls, 0, "no anonymous acceptance is attempted")
        XCTAssertEqual(outcome, .failed(L10n.aurisTermsNoticeNoSession))
    }

    /// The reviewer's blocking case: while held, nothing else refreshes an
    /// expired access token, so agree() asks freshToken() for one and carries
    /// it — the person who has been held past expiry can still accept.
    func test_agreeAfterExpiry_usesTheRefreshedToken() async {
        setTermsCurrent(false)
        let client = StubClient()
        var refreshes = 0
        let outcome = await model(client, freshToken: {
            refreshes += 1
            return "fresh-after-refresh"
        }).agree()
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(client.lastToken, "fresh-after-refresh")
        XCTAssertEqual(outcome, .accepted)
        XCTAssertTrue(termsCurrent())
    }

    func test_notNow_leavesTheHoldUntouched() async {
        setTermsCurrent(false)
        let client = StubClient()
        let outcome = await model(client).notNow()
        XCTAssertEqual(client.calls, 0, "Not now records nothing")
        XCTAssertFalse(termsCurrent())
        XCTAssertEqual(outcome, .dismissed)
    }
}
