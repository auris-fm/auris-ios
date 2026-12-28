import Foundation
import XCTest
@testable import PocketCastsServer
@testable import podcasts
import PocketCastsUtils

/// An unattended acquire — the cloud token provider's background refresh
/// (`onlyIfMissingRefresh`) — with no refresh token stored has nothing to
/// refresh. It must return nothing without starting an authentication attempt
/// (whose `TOKEN_DEAUTH` would run `tokenCleanUp` → `SyncManager.signout`),
/// so a signed-in-looking session with no refresh token is not signed out by
/// a plain token read.
final class UnattendedAcquireTests: XCTestCase {
    private final class SendRecorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "UnattendedAcquireTests SendRecorder")
        private var storage: [String] = []
        func append(_ path: String) { queue.sync { storage.append(path) } }
        var paths: [String] { queue.sync { storage } }
    }

    private let credentialKeys = [ServerConstants.Values.syncingV2TokenKey, ServerConstants.Values.refreshTokenKey,
                                  ServerConstants.Values.syncingEmailKey, ServerConstants.Values.syncingPasswordKey,
                                  ServerConstants.Values.appleAuthUserIDKey]

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        restoreHostSessionAfterThisTest()
        for key in credentialKeys {
            XCTAssertTrue(KeychainHelper.removeKey(key))
        }
        // Signed in (an email), no access token and NO refresh token: the
        // state the cloud token provider's reader sees as empty.
        ServerSettings.setSyncingEmail(email: "unattended@example.com")
        ServerSettings.userId = "account-a"
    }

    /// The provider's own background acquire (`syncSessionAccessToken`) with
    /// no refresh token returns nil: nothing is sent and the session stays as
    /// it was.
    func test_unattendedAcquire_withNoRefreshToken_returnsNilWithoutSendingOrSigningOut() {
        let record = SendRecorder()
        let connection = URLConnection(mockHandler: { request in
            record.append(request.url?.path ?? "")
            return (nil, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
        })
        let helper = TokenHelper(urlConnection: connection, isLoggedIn: { true })

        XCTAssertNil(helper.acquireToken(onlyIfMissingRefresh: true))

        XCTAssertEqual(record.paths, [], "an unattended acquire with no refresh token has nothing to dial")
        XCTAssertEqual(ServerSettings.userId, "account-a", "and it does not sign the session out")
        XCTAssertEqual(ServerSettings.syncingEmail(), "unattended@example.com")
    }

    /// `token()` and `prepare()` through the provider's default reader and
    /// acquire: no refresh token → no signout, session state unchanged, after
    /// the background work has finished.
    func test_cloudProvider_withNoRefreshToken_doesNotSignOutOnTokenOrPrepare() async throws {
        let acquired = expectation(description: "background acquire finished")
        acquired.assertForOverFulfill = false
        let provider = CloudSyncSessionTokenProvider(acquire: {
            defer { acquired.fulfill() }
            return MainServerHandler.shared.syncSessionAccessToken()
        })

        let token = await provider.token()
        XCTAssertNil(token, "no token stored and no refresh token: fail closed")
        await fulfillment(of: [acquired], timeout: 3)
        // Let any main-queue cleanup the acquire might have queued run before checking.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 3)

        XCTAssertEqual(SyncManager.isUserLoggedIn(), true, "the background acquire must not sign the session out")
        XCTAssertEqual(ServerSettings.userId, "account-a")
        XCTAssertEqual(ServerSettings.syncingEmail(), "unattended@example.com")

        await provider.prepare()

        XCTAssertEqual(SyncManager.isUserLoggedIn(), true, "prepare() with no refresh token must not sign out either")
        XCTAssertEqual(ServerSettings.userId, "account-a")
        XCTAssertEqual(ServerSettings.syncingEmail(), "unattended@example.com")
    }
}
