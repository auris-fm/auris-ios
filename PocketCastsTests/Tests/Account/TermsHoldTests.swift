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
    private var previousTerms: Any?
    private var previousToken: String?
    private let termsKey = ServerConstants.UserDefaults.accountTermsCurrent

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        previousTerms = UserDefaults.standard.object(forKey: termsKey)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
    }

    override func tearDown() {
        if let previousTerms { UserDefaults.standard.set(previousTerms, forKey: termsKey) }
        else { UserDefaults.standard.removeObject(forKey: termsKey) }
        ServerSettings.syncingV2Token = previousToken
        super.tearDown()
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
            isLoggedIn: { true })
    }

    private func call(_ helper: TokenHelper, path: String) async -> Error? {
        await withCheckedContinuation { continuation in
            helper.callSecureUrl(request: URLRequest(url: URL(string: "https://api.auris.fm\(path)")!)) { _, _, error in
                continuation.resume(returning: error)
            }
        }
    }

    func test_heldSession_sendsNothing_andAnswersWithAnOfflineShapedError() async throws {
        ServerSettings.accountTermsCurrent = false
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
        ServerSettings.accountTermsCurrent = false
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
        ServerSettings.accountTermsCurrent = false
        let record = SendRecorder()
        let helper = helper(record)
        _ = await call(helper, path: "/api/v1/sync")
        XCTAssertEqual(record.paths, [])

        ServerSettings.accountTermsCurrent = true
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
    private var previousExpiry: Any?
    private var previousUserId: String?
    private var previousTerms: Any?
    private let termsKey = ServerConstants.UserDefaults.accountTermsCurrent

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        previousToken = ServerSettings.syncingV2Token
        previousRefresh = try ServerSettings.refreshToken()
        previousExpiry = UserDefaults.standard.object(forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)
        previousUserId = ServerSettings.userId
        previousTerms = UserDefaults.standard.object(forKey: termsKey)
    }

    override func tearDown() {
        ServerSettings.syncingV2Token = previousToken
        ServerSettings.setRefreshToken(previousRefresh)
        if let previousExpiry { UserDefaults.standard.set(previousExpiry, forKey: ServerConstants.UserDefaults.accessTokenExpiresAt) }
        else { UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.accessTokenExpiresAt) }
        ServerSettings.userId = previousUserId
        // The held-token cases store the terms fact; leaving it behind holds every
        // later suite's signed-in requests (they share the test host's defaults).
        if let previousTerms { UserDefaults.standard.set(previousTerms, forKey: termsKey) }
        else { UserDefaults.standard.removeObject(forKey: termsKey) }
        super.tearDown()
    }

    private func helper(refresh: @escaping (String) async throws -> AuthenticationResponse) -> TokenHelper {
        TokenHelper(urlConnection: URLConnection(mockHandler: { _ in (nil, nil) }), isLoggedIn: { true }, accountRefresh: refresh)
    }

    private func session(token: String, refresh: String, expiresIn: Int = 900) -> AuthenticationResponse {
        AuthenticationResponse(session: AccountSession(
            accessToken: token, refreshToken: refresh, expiresInBackground: expiresIn,
            accountId: "uuid-1", accountEmail: "a@b.c", accountTermsCurrent: false))
    }

    func test_liveToken_isReturnedAsIs_noRefresh() async throws {
        ServerSettings.accountTermsCurrent = false
        ServerSettings.userId = "uuid-1"
        ServerSettings.setSyncingEmail(email: "a@b.c")
        let committed = session(token: "live-token", refresh: "rt-1")
        let attempt = try XCTUnwrap(ServerSettings.beginAuthentication(email: "a@b.c"))
        XCTAssertTrue(ServerSettings.commitAuthentication(committed, for: attempt))

        var refreshes = 0
        let token = try await helper(refresh: { _ in refreshes += 1; return self.session(token: "new", refresh: "rt-2") }).freshAccessToken()
        XCTAssertEqual(token, "live-token")
        XCTAssertEqual(refreshes, 0, "a live token is not refreshed")
    }

    func test_expiredToken_isRefreshedThroughTheRefreshRoute_thenReturned() async throws {
        ServerSettings.accountTermsCurrent = false
        ServerSettings.userId = "uuid-1"
        ServerSettings.setSyncingEmail(email: "a@b.c")
        // The session was committed with a 15-minute expiry; age it by moving the expiry into the past.
        let committed = session(token: "expired-token", refresh: "rt-1")
        let attempt = try XCTUnwrap(ServerSettings.beginAuthentication(email: "a@b.c"))
        XCTAssertTrue(ServerSettings.commitAuthentication(committed, for: attempt))
        UserDefaults.standard.set(Date().addingTimeInterval(-60).timeIntervalSince1970, forKey: ServerConstants.UserDefaults.accessTokenExpiresAt)

        var presentedRefresh: String?
        let token = try await helper(refresh: { refresh in
            presentedRefresh = refresh
            return self.session(token: "fresh-token", refresh: "rt-2")
        }).freshAccessToken()
        XCTAssertEqual(presentedRefresh, "rt-1", "refresh presents the stored refresh token")
        XCTAssertEqual(token, "fresh-token", "the expired token is refreshed while held")
        XCTAssertEqual(ServerSettings.syncingV2Token, "fresh-token", "the new session is committed")
        XCTAssertFalse(TokenHelper.accessTokenIsExpired(), "and its expiry is recorded from expires_in")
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
