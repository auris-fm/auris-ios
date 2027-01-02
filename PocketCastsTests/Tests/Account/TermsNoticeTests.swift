import XCTest
import PocketCastsUtils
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
        /// The session a current-server `200` carries; nil reads as `204`.
        var session: AccountSession?
        /// Runs mid-request, so a test can start a competing sign-in while
        /// the acceptance is in flight.
        var duringRequest: (() -> Void)?
        private(set) var calls = 0
        private(set) var lastToken: String?
        func acceptTerms(accessToken: String) async throws -> AccountSession? {
            calls += 1
            lastToken = accessToken
            duringRequest?()
            if let error { throw error }
            accepted = true
            return session
        }
    }

    /// The terms fact lives in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        restoreHostSessionAfterThisTest()
        suiteName = "TermsNoticeTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { [defaults, suiteName] in
            defaults?.removePersistentDomain(forName: suiteName)
        }
        ServerSettings.syncingV2Token = "held-access-token"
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

    /// A current server answers with a renewed session, and an explicit
    /// sign-in started while the accept request is in flight supersedes the
    /// attempt: agree fails and the hold stays. The generation guard refuses
    /// the commit before any keychain read or write.
    func test_agree_200WithRefusedCommit_failsAndKeepsTheHold() async {
        setTermsCurrent(false)
        let client = StubClient()
        client.session = AccountSession(accessToken: "new-access", refreshToken: "", expiresInBackground: 3600,
                                        accountId: "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        client.duringRequest = {
            let signIn = ServerSettings.beginAuthentication(email: "x@y.z")
            ServerSettings.finishAuthentication(signIn!)
        }
        let outcome = await model(client, freshToken: { "held-access-token" }).agree()
        XCTAssertEqual(outcome, .failed(L10n.aurisTermsNoticeNoSession))
        XCTAssertFalse(termsCurrent())
    }

    /// A current server's `200` session commits through agree: the access
    /// token swaps in the host session, the hold releases, and agree reports
    /// accepted. This is the suite's one case driving the full 200 path
    /// (decode → `commitAuthentication` → `.accepted`); the host session is
    /// restored by the shared teardown.
    func test_agree_200_commitsAndReleasesTheHold() async {
        setTermsCurrent(false)
        // The commit keeps the stored refresh token when the body has none,
        // and refuses without one — the snapshot restores whatever the host
        // had, so the test can plant a stored refresh.
        KeychainHelper.save(string: "stored-host-refresh", key: ServerConstants.Values.refreshTokenKey,
                            accessibility: kSecAttrAccessibleAfterFirstUnlock)
        XCTAssertNotEqual(ServerSettings.syncingV2Token, "renewed-access")
        let client = StubClient()
        client.session = AccountSession(accessToken: "renewed-access", refreshToken: "", expiresInBackground: 3600,
                                        accountId: ServerSettings.userId ?? "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        let outcome = await model(client, freshToken: { "held-access-token" }).agree()
        XCTAssertEqual(outcome, .accepted)
        XCTAssertEqual(ServerSettings.syncingV2Token, "renewed-access", "the renewed access token swapped in")
        XCTAssertEqual(try? KeychainHelper.string(for: ServerConstants.Values.refreshTokenKey),
                       "stored-host-refresh", "the stored refresh token is kept")
        XCTAssertTrue(termsCurrent())
    }

    /// An older server's `204` still means accepted, with terms current.
    func test_agree_204_returnsAcceptedWithTermsCurrent() async {
        setTermsCurrent(false)
        let client = StubClient()
        let outcome = await model(client).agree()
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

/// The notice's presentation lifecycle: once shown, the presenter is busy
/// until the alert goes away. "See changes" closes the alert without
/// accepting, so the presenter must not stay locked out — and coming back
/// to the foreground presents the notice again while the terms are not
/// current.
@MainActor
final class TermsNoticePresenterTests: XCTestCase {
    private final class AcceptingStub: TermsAccepting {
        func acceptTerms(accessToken: String) async throws -> AccountSession? { nil }
    }

    private final class FailingStub: TermsAccepting {
        func acceptTerms(accessToken: String) async throws -> AccountSession? { throw URLError(.notConnectedToInternet) }
    }

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "TermsNoticePresenterTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        ServerSettings.setAccountTermsCurrent(false, defaults: defaults)
    }

    override func tearDown() async throws {
        // Leave the presenter free for the next test: dismiss whatever is up
        // and close the notice the way "See changes" does (nothing accepted).
        if let root = try? keyWindowRoot(), root.presentedViewController != nil {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                root.dismiss(animated: false) { continuation.resume() }
            }
        }
        TermsNoticePresenter.seeChanges(openURL: { _ in })
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func keyWindowRoot() throws -> UIViewController {
        let root = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .first
        return try XCTUnwrap(root, "the test host has a key window with a root controller")
    }

    private func waitForPresentation(on root: UIViewController) async -> UIAlertController? {
        for _ in 0..<50 {
            if let alert = root.presentedViewController as? UIAlertController { return alert }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    private func dismissPresentation(on root: UIViewController) async {
        guard root.presentedViewController != nil else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            root.dismiss(animated: false) { continuation.resume() }
        }
    }

    func test_afterSeeChanges_theNoticePresentsAgain() async throws {
        let root = try keyWindowRoot()

        TermsNoticePresenter.presentIfNeeded(from: root, client: AcceptingStub(), defaults: defaults)
        let first = await waitForPresentation(on: root)
        XCTAssertNotNil(first, "the notice is presented while the terms are not current")

        // "See changes" closes the alert (UIKit dismisses on any action) and
        // opens the dated Terms page. Nothing was accepted.
        await dismissPresentation(on: root)
        TermsNoticePresenter.seeChanges(openURL: { _ in })

        TermsNoticePresenter.presentIfNeeded(from: root, client: AcceptingStub(), defaults: defaults)
        let second = await waitForPresentation(on: root)
        XCTAssertNotNil(second, "after See changes the notice is due again — the presenter is not locked out")
    }

    func test_returningToTheForeground_presentsTheNoticeAgain() async throws {
        TermsNoticePresenter.observeFactChanges(defaults: defaults)
        let root = try keyWindowRoot()

        TermsNoticePresenter.presentIfNeeded(from: root, client: AcceptingStub(), defaults: defaults)
        _ = await waitForPresentation(on: root)
        await dismissPresentation(on: root)
        TermsNoticePresenter.seeChanges(openURL: { _ in })
        XCTAssertNil(root.presentedViewController)

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        let again = await waitForPresentation(on: root)
        XCTAssertNotNil(again, "back in the foreground, a held session sees the notice again")
    }

    func test_agreeFailure_isShownFromWhateverIsOnScreen() async throws {
        let root = try keyWindowRoot()
        let first = UIViewController()
        await present(first, from: root)

        TermsNoticePresenter.presentIfNeeded(from: first, client: FailingStub(), defaults: defaults)
        let notice = await waitForPresentation(on: first)
        XCTAssertNotNil(notice, "the notice is presented while the terms are not current")

        // The Agree tap closes the notice; while the acceptance call is in
        // flight the user navigates on and `first` is gone.
        await dismissPresentation(on: first)
        await dismissPresentation(on: root)

        let model = TermsNoticeModel(client: FailingStub(), defaults: defaults)
        await TermsNoticePresenter.completeAgree(model: model, defaults: defaults)

        let failure = await waitForPresentation(on: root)
        XCTAssertEqual(failure?.title, L10n.aurisTermsNoticeFailedTitle,
                       "a failed Agree is reported on whatever is on screen now, not lost with the old controller")
    }

    /// Opening the notice spends the one-shot notification allowance (accounts.md
    /// "After Not now") — the reset case: a later background refusal may post one again.
    func test_presentingTheNotice_clearsTheNotifiedFlag() async throws {
        TermsRecoveryNotifier.markNotified(defaults: defaults)
        XCTAssertTrue(TermsRecoveryNotifier.wasNotified(defaults: defaults))
        let root = try keyWindowRoot()

        TermsNoticePresenter.presentIfNeeded(from: root, client: AcceptingStub(), defaults: defaults)
        let notice = await waitForPresentation(on: root)
        XCTAssertNotNil(notice)
        XCTAssertFalse(TermsRecoveryNotifier.wasNotified(defaults: defaults),
                       "presenting the notice clears the one-shot allowance")
        await dismissPresentation(on: root)
    }

    private func present(_ controller: UIViewController, from root: UIViewController) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            root.present(controller, animated: false) { continuation.resume() }
        }
    }
}
