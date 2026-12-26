import Foundation
import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// accounts.md "Terms acceptance": while the session has not accepted the
/// current terms a signed-in request is HELD ON THE PHONE — not sent at all,
/// and the caller gets a local, offline-shaped error so no 401/refresh/sign-out
/// path reacts. Acceptance, deletion and refresh never come through this gate
/// (AccountApiClient carries its own credential).
final class TermsHoldTests: XCTestCase {
    private var previousToken: String?
    /// The terms fact lives in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        suiteName = "TermsHoldTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
        // Restored in a teardown block, so the network guard's end-of-test
        // leftover check (its own teardown block, registered first and therefore
        // run last) sees the host as this class found it.
        addTeardownBlock { [previousToken, defaults, suiteName] in
            defaults?.removePersistentDomain(forName: suiteName)
            ServerSettings.syncingV2Token = previousToken
        }
    }

    override func tearDown() {
        super.tearDown()
    }

    private func setTermsCurrent(_ current: Bool) {
        ServerSettings.setAccountTermsCurrent(current, defaults: defaults)
    }

    private final class SendRecorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "TermsHold SendRecorder")
        private var storage: [String] = []
        func append(_ path: String) { queue.sync { storage.append(path) } }
        var paths: [String] { queue.sync { storage } }
    }

    private func helper(_ record: SendRecorder) -> TokenHelper {
        TokenHelper(
            urlConnection: URLConnection(mockHandler: { request in
                record.append(request.url?.path ?? "")
                return (nil, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            }),
            isLoggedIn: { true },
            defaults: defaults)
    }

    private func call(_ helper: TokenHelper, path: String) async -> Error? {
        await withCheckedContinuation { continuation in
            helper.callSecureUrl(request: URLRequest(url: URL(string: "https://api.auris.fm\(path)")!)) { _, _, error in
                continuation.resume(returning: error)
            }
        }
    }

    func test_heldSession_sendsNothing_andAnswersWithAnOfflineShapedError() async throws {
        setTermsCurrent(false)
        let record = SendRecorder()
        let error = await call(helper(record), path: "/api/v1/sync")

        XCTAssertEqual(record.paths, [], "a held request never leaves the device")
        let nsError = try XCTUnwrap(error as NSError?)
        XCTAssertEqual(nsError.domain, NSURLErrorDomain)
        XCTAssertTrue(nsError.isConnectivityError, "callers treat the hold like being offline, so nothing retries or signs out")
    }

    /// The hold is one gate for EVERYTHING that goes through TokenHelper —
    /// sync, cloud, uploads. The routes a held person needs (acceptance,
    /// deletion, refresh) do not go through TokenHelper at all: AccountApiClient
    /// carries its own credential, so the gate needs no exempt list.
    func test_theHold_isOneGate_forEveryTokenHelperPath() async throws {
        setTermsCurrent(false)
        let record = SendRecorder()
        let helper = helper(record)
        for path in ["/api/v1/sync", "/api/v1/account/terms", "/api/v1/account", "/api/v1/account/refresh", "/api/v1/voice-sharing/recordings"] {
            let error = await call(helper, path: path)
            let nsError = try XCTUnwrap(error as NSError?)
            XCTAssertTrue(nsError.isConnectivityError, "\(path) is held while the terms are not current")
        }
        XCTAssertEqual(record.paths, [], "nothing leaves the device through TokenHelper while held")
    }

    func test_acceptance_liftsTheHold() async throws {
        setTermsCurrent(false)
        let record = SendRecorder()
        let helper = helper(record)
        _ = await call(helper, path: "/api/v1/sync")
        XCTAssertEqual(record.paths, [])

        setTermsCurrent(true)
        let error = await call(helper, path: "/api/v1/sync")
        XCTAssertNil(error)
        XCTAssertEqual(record.paths, ["/api/v1/sync"])
    }
}

/// While held, nothing else refreshes the access token — held requests
/// return before TokenHelper's refresh path. `freshAccessToken()` is the
/// one path the held person's acceptance and deletion use: it returns a
/// live token as-is and refreshes an expired one through the exempt
/// refresh route, committing the new session.
final class FreshAccessTokenTests: XCTestCase {
    private var previousToken: String?
    private var previousRefresh: String?
    private var previousUserId: String?
    /// The session's stored facts (the terms fact and the access-token expiry)
    /// live in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        suiteName = "FreshAccessTokenTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        previousToken = ServerSettings.syncingV2Token
        previousRefresh = try ServerSettings.refreshToken()
        previousUserId = ServerSettings.userId
        let previousEmail = ServerSettings.syncingEmail()
        addTeardownBlock { [previousToken, previousRefresh, previousUserId, previousEmail, defaults, suiteName] in
            ServerSettings.syncingV2Token = previousToken
            ServerSettings.setRefreshToken(previousRefresh)
            ServerSettings.userId = previousUserId
            ServerSettings.setSyncingEmail(email: previousEmail)
            defaults?.removePersistentDomain(forName: suiteName)
        }
    }

    override func tearDown() {
        super.tearDown()
    }

    private func setTermsCurrent(_ current: Bool) {
        ServerSettings.setAccountTermsCurrent(current, defaults: defaults)
    }

    private func helper(refresh: @escaping (String) async throws -> AuthenticationResponse) -> TokenHelper {
        TokenHelper(urlConnection: URLConnection(mockHandler: { _ in (nil, nil) }), isLoggedIn: { true }, accountRefresh: refresh, defaults: defaults)
    }

    private func session(token: String, refresh: String, expiresIn: Int = 900) -> AuthenticationResponse {
        AuthenticationResponse(session: AccountSession(
            accessToken: token, refreshToken: refresh, expiresInBackground: expiresIn,
            accountId: "uuid-1", accountEmail: "a@b.c", accountTermsCurrent: false))
    }

    func test_liveToken_isReturnedAsIs_noRefresh() async throws {
        setTermsCurrent(false)
        ServerSettings.userId = "uuid-1"
        ServerSettings.setSyncingEmail(email: "a@b.c")
        let committed = session(token: "live-token", refresh: "rt-1")
        let attempt = try XCTUnwrap(ServerSettings.beginAuthentication(email: "a@b.c"))
        XCTAssertTrue(ServerSettings.commitAuthentication(committed, for: attempt, defaults: defaults))

        var refreshes = 0
        let token = try await helper(refresh: { _ in refreshes += 1; return self.session(token: "new", refresh: "rt-2") }).freshAccessToken()
        XCTAssertEqual(token, "live-token")
        XCTAssertEqual(refreshes, 0, "a live token is not refreshed")
    }

    func test_expiredToken_isRefreshedThroughTheRefreshRoute_thenReturned() async throws {
        setTermsCurrent(false)
        ServerSettings.userId = "uuid-1"
        ServerSettings.setSyncingEmail(email: "a@b.c")
        // The session was committed with a 15-minute expiry; age it by moving the expiry into the past.
        let committed = session(token: "expired-token", refresh: "rt-1")
        let attempt = try XCTUnwrap(ServerSettings.beginAuthentication(email: "a@b.c"))
        XCTAssertTrue(ServerSettings.commitAuthentication(committed, for: attempt, defaults: defaults))
        defaults.set(Date().addingTimeInterval(-60).timeIntervalSince1970, forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)

        var presentedRefresh: String?
        let token = try await helper(refresh: { refresh in
            presentedRefresh = refresh
            return self.session(token: "fresh-token", refresh: "rt-2")
        }).freshAccessToken()
        XCTAssertEqual(presentedRefresh, "rt-1", "refresh presents the stored refresh token")
        XCTAssertEqual(token, "fresh-token", "the expired token is refreshed while held")
        XCTAssertEqual(ServerSettings.syncingV2Token, "fresh-token", "the new session is committed")
        XCTAssertFalse(TokenHelper.accessTokenIsExpired(defaults: defaults), "and its expiry is recorded from expires_in")
    }

    func test_aTokenNearExpiry_countsAsExpired() {
        let suite = "access-token-expiry-margin-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        // Live with room to spare.
        defaults.set(now.addingTimeInterval(120).timeIntervalSince1970, forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)
        XCTAssertFalse(TokenHelper.accessTokenIsExpired(now: now, defaults: defaults))
        // Within the 60 s margin: counts as expired so an accept sent now does not arrive after expiry.
        defaults.set(now.addingTimeInterval(30).timeIntervalSince1970, forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)
        XCTAssertTrue(TokenHelper.accessTokenIsExpired(now: now, defaults: defaults))
        // No recorded expiry reads as expired.
        defaults.removeObject(forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)
        XCTAssertTrue(TokenHelper.accessTokenIsExpired(now: now, defaults: defaults))
    }

}
