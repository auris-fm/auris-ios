import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// accounts.md "Terms acceptance": whether the signed-in session has accepted
/// the CURRENT terms is what holds uploads and signed-in requests — it is a
/// stored fact about the session, defaulting to current so a session that
/// never reported the field is never locked out.
final class TermsCurrentStateTests: XCTestCase {
    /// The terms fact lives in this suite, never in the test host's defaults:
    /// a leftover `false` there holds every later suite's signed-in requests.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "TermsCurrentStateTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func test_defaultsToCurrent_whenNothingWasStored() {
        XCTAssertTrue(ServerSettings.accountTermsCurrent(defaults: defaults))
    }

    func test_signingIn_recordsTheSessionsTermsFact() {
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults), "terms_current=false is remembered")
        ServerSettings.setAccountTermsCurrent(true, defaults: defaults)
        XCTAssertTrue(ServerSettings.accountTermsCurrent(defaults: defaults))
    }

    func test_aSessionThatIsNoLongerAurisForgotsTheHold() {
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        ServerSettings.clearAccountTermsCurrent(defaults: defaults)
        XCTAssertTrue(ServerSettings.accountTermsCurrent(defaults: defaults), "a fresh/legacy session is not held by a previous session's terms fact")
    }
}

/// The sign-in commit carries the session's terms fact into the stored state
/// (accounts.md "Terms acceptance"): a fresh sign-in to an existing account
/// that accepted an older version stores `false`, so uploads pause and the
/// notice can appear; a legacy response (nil) leaves the state at current.
final class TermsCurrentCommitTests: XCTestCase {
    /// The commit's stored facts (the terms fact among them) live in this
    /// suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var previousCredentials: [String: String?] = [:]
    private let credentialKeys = [ServerConstants.Values.syncingEmailKey,
                                  ServerConstants.Values.syncingPasswordKey,
                                  ServerConstants.Values.syncingV2TokenKey,
                                  ServerConstants.Values.refreshTokenKey]

    override func setUp() {
        super.setUp()
        suiteName = "TermsCurrentCommitTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        previousCredentials = Dictionary(uniqueKeysWithValues: credentialKeys.map { key in
            (key, try? KeychainHelper.string(for: key))
        })
        // The commit writes the credentials to the keychain, the one part of the
        // session it cannot keep in this suite: restored in a teardown block so
        // the network guard's end-of-test leftover check (registered first, and
        // therefore run last) sees the host as this class found it.
        addTeardownBlock { [previousCredentials] in
            for (key, value) in previousCredentials {
                if let value {
                    KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock)
                } else {
                    KeychainHelper.removeKey(key)
                }
            }
        }
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func commit(termsCurrent: Bool?) -> Bool {
        var response = AuthenticationResponse(token: "at", uuid: "uuid-1", email: "a@b.c", refreshToken: "rt")
        response.accountTermsCurrent = termsCurrent
        guard let attempt = ServerSettings.beginAuthentication(email: "a@b.c") else { return false }
        defer { ServerSettings.finishAuthentication(attempt) }
        return ServerSettings.commitAuthentication(response, for: attempt, defaults: defaults)
    }

    func test_commit_recordsTermsNotCurrent_andTheSignInKnowsToShowTheNotice() {
        XCTAssertTrue(commit(termsCurrent: false))
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults),
                       "a session that has not accepted the current terms holds uploads and shows the notice")
    }

    func test_commit_recordsTermsCurrent() {
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        XCTAssertTrue(commit(termsCurrent: true))
        XCTAssertTrue(ServerSettings.accountTermsCurrent(defaults: defaults), "acceptance through the session lifts the hold")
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
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        XCTAssertTrue(commit(termsCurrent: nil))
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults),
                       "a legacy response carries no fact and does not invent one")
    }
}

/// accounts.md "Terms acceptance": a refresh that reports `terms_current =
/// false` is a change the notice must hear about ("after a refresh"), so the
/// fact turning false posts `.accountTermsNotCurrent` exactly once; a write
/// that does not turn it false, or one into another defaults domain, posts
/// nothing.
final class TermsNotCurrentNotificationTests: XCTestCase {
    /// The terms fact lives in this suite, never in the test host's defaults.
    /// The post names the domain it was written to, so an observer on this
    /// suite hears only this session's writes (the app observes `.standard`).
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var scratchName = ""
    private var scratch: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "TermsNotCurrentNotificationTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        scratchName = "TermsNotCurrentNotificationTests-scratch-\(UUID().uuidString)"
        scratch = UserDefaults(suiteName: scratchName)
        scratch.removePersistentDomain(forName: scratchName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        scratch.removePersistentDomain(forName: scratchName)
        super.tearDown()
    }

    private func observe(_ count: LockedCounter) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .accountTermsNotCurrent, object: defaults, queue: .main) { _ in
            count.increment()
        }
    }

    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func increment() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    func test_factTurningFalse_postsTheNoticeNotification_once() async {
        let counter = LockedCounter()
        let token = observe(counter)
        defer { NotificationCenter.default.removeObserver(token) }

        // The post is asynchronous: let any previous test's post land first,
        // then take the baseline this test counts from.
        await pump()
        let baseline = counter.value

        ServerSettings.setAccountTermsCurrent(true, defaults: defaults)
        await pump()
        XCTAssertEqual(counter.value, baseline, "staying current posts nothing")

        let posted = expectation(description: "notice cue posted")
        let token2 = NotificationCenter.default.addObserver(forName: .accountTermsNotCurrent, object: defaults, queue: .main) { _ in posted.fulfill() }
        defer { NotificationCenter.default.removeObserver(token2) }
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        await fulfillment(of: [posted], timeout: 2)
        XCTAssertEqual(counter.value, baseline + 1, "turning false is the notice's cue")

        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
        await pump()
        XCTAssertEqual(counter.value, baseline + 1, "written false again, still nothing new")

        ServerSettings.setAccountTermsCurrent(true, defaults: defaults)
        await pump()
        XCTAssertEqual(counter.value, baseline + 1, "accepting (turning true) posts nothing")
    }

    func test_aScratchSuiteWrite_postsNothing() async {
        let counter = LockedCounter()
        let token = observe(counter)
        defer { NotificationCenter.default.removeObserver(token) }
        // The fact's post is asynchronous: a previous test's post may still be
        // in flight. Let it land, take the baseline, then write to the scratch
        // domain and prove the count did not move.
        await pump()
        let baseline = counter.value

        ServerSettings.setAccountTermsCurrent(false, defaults: scratch)
        await pump()
        XCTAssertEqual(counter.value, baseline, "another domain is not the app's session")
    }

    private func pump() async {
        for _ in 0..<5 { await Task.yield() }
    }
}
