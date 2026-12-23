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

    private var previous: Any?
    private var previousToken: String?
    private let key = ServerConstants.UserDefaults.accountTermsCurrent

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
    }

    override func tearDown() {
        if let previous { UserDefaults.standard.set(previous, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        ServerSettings.syncingV2Token = previousToken
        super.tearDown()
    }

    private func model(_ client: StubClient) -> TermsNoticeModel {
        TermsNoticeModel(client: client)
    }

    func test_theNoticeIsOnlyShownWhenTheTermsAreNotCurrent() {
        XCTAssertFalse(TermsNoticeModel.shouldPresent())
        ServerSettings.accountTermsCurrent = false
        XCTAssertTrue(TermsNoticeModel.shouldPresent())
    }

    func test_agree_postsAcceptance_andClearsTheHold() async {
        ServerSettings.accountTermsCurrent = false
        let client = StubClient()
        let outcome = await model(client).agree()
        XCTAssertEqual(client.calls, 1, "one POST /api/v1/account/terms")
        XCTAssertEqual(client.lastToken, "held-access-token", "acceptance carries the session's access token while held")
        XCTAssertTrue(ServerSettings.accountTermsCurrent, "acceptance clears the hold")
        XCTAssertEqual(outcome, .accepted)
    }

    func test_agreeFailure_keepsTheHold_andReports() async {
        ServerSettings.accountTermsCurrent = false
        let client = StubClient()
        client.error = AccountAPIError.api(status: 503, code: "unavailable")
        let outcome = await model(client).agree()
        XCTAssertFalse(ServerSettings.accountTermsCurrent, "a failed acceptance leaves the hold in place")
        guard case .failed = outcome else { return XCTFail("a failure must be reported: \(outcome)") }
    }

    func test_notNow_leavesTheHoldUntouched() async {
        ServerSettings.accountTermsCurrent = false
        let client = StubClient()
        let outcome = await model(client).notNow()
        XCTAssertEqual(client.calls, 0, "Not now records nothing")
        XCTAssertFalse(ServerSettings.accountTermsCurrent)
        XCTAssertEqual(outcome, .dismissed)
    }
}
