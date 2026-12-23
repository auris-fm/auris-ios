import XCTest
@testable import PocketCastsServer

/// accounts.md "Terms acceptance": whether the signed-in session has accepted
/// the CURRENT terms is what holds uploads and signed-in requests — it is a
/// stored fact about the session, defaulting to current so a session that
/// never reported the field is never locked out.
final class TermsCurrentStateTests: XCTestCase {
    private let key = ServerConstants.UserDefaults.accountTermsCurrent
    private var previous: Any?

    override func setUp() {
        super.setUp()
        previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    override func tearDown() {
        if let previous {
            UserDefaults.standard.set(previous, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func test_defaultsToCurrent_whenNothingWasStored() {
        XCTAssertTrue(ServerSettings.accountTermsCurrent)
    }

    func test_signingIn_recordsTheSessionsTermsFact() {
        ServerSettings.accountTermsCurrent = false
        XCTAssertFalse(ServerSettings.accountTermsCurrent, "terms_current=false is remembered")
        ServerSettings.accountTermsCurrent = true
        XCTAssertTrue(ServerSettings.accountTermsCurrent)
    }

    func test_aSessionThatIsNoLongerAurisForgotsTheHold() {
        ServerSettings.accountTermsCurrent = false
        ServerSettings.clearAccountTermsCurrent()
        XCTAssertTrue(ServerSettings.accountTermsCurrent, "a fresh/legacy session is not held by a previous session's terms fact")
    }
}

/// The sign-in commit carries the session's terms fact into the stored state
/// (accounts.md "Terms acceptance"): a fresh sign-in to an existing account
/// that accepted an older version stores `false`, so uploads pause and the
/// notice can appear; a legacy response (nil) leaves the state at current.
final class TermsCurrentCommitTests: XCTestCase {
    private var previous: Any?

    override func setUp() {
        super.setUp()
        previous = UserDefaults.standard.object(forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.accountTermsCurrent)
    }

    override func tearDown() {
        if let previous {
            UserDefaults.standard.set(previous, forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        } else {
            UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        }
        super.tearDown()
    }

    private func commit(termsCurrent: Bool?) -> Bool {
        var response = AuthenticationResponse(token: "at", uuid: "uuid-1", email: "a@b.c", refreshToken: "rt")
        response.accountTermsCurrent = termsCurrent
        guard let attempt = ServerSettings.beginAuthentication(email: "a@b.c") else { return false }
        defer { ServerSettings.finishAuthentication(attempt) }
        return ServerSettings.commitAuthentication(response, for: attempt)
    }

    func test_commit_recordsTermsNotCurrent_andTheSignInKnowsToShowTheNotice() {
        XCTAssertTrue(commit(termsCurrent: false))
        XCTAssertFalse(ServerSettings.accountTermsCurrent,
                       "a session that has not accepted the current terms holds uploads and shows the notice")
    }

    func test_commit_recordsTermsCurrent() {
        ServerSettings.accountTermsCurrent = false
        XCTAssertTrue(commit(termsCurrent: true))
        XCTAssertTrue(ServerSettings.accountTermsCurrent, "acceptance through the session lifts the hold")
    }

    func test_commit_writesTheFactIntoTheSameDefaultsTheCommitWasGiven() throws {
        let suiteName = "TermsCurrentCommitTests-\(UUID().uuidString)"
        let scratch = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { scratch.removePersistentDomain(forName: suiteName) }
        var response = AuthenticationResponse(token: "at", uuid: "uuid-1", email: "a@b.d", refreshToken: "rt")
        response.accountTermsCurrent = false
        guard let attempt = ServerSettings.beginAuthentication(email: "a@b.d") else { return XCTFail("no attempt") }
        defer { ServerSettings.finishAuthentication(attempt) }
        XCTAssertTrue(ServerSettings.commitAuthentication(response, for: attempt, defaults: scratch))
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: scratch),
                       "the fact is read back from the scratch suite, not .standard")
        XCTAssertNil(UserDefaults.standard.object(forKey: ServerConstants.UserDefaults.accountTermsCurrent),
                     "and .standard was not touched")
    }

    func test_commit_withoutATermsFact_doesNotLock() {
        ServerSettings.accountTermsCurrent = false
        XCTAssertTrue(commit(termsCurrent: nil))
        XCTAssertFalse(ServerSettings.accountTermsCurrent,
                       "a legacy response carries no fact and does not invent one")
    }
}
