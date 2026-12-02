import Foundation
import Security
import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

fileprivate extension URL {
    static var userLogin: URL {
        return ServerHelper.asUrl(ServerConstants.Urls.api() + "user/login_pocket_casts")
    }
    static var userUpdate: URL {
        return ServerHelper.asUrl(ServerConstants.Urls.main() + "user/update")
    }
}

class TokenHelperTests: XCTestCase {
    private var previous: [String: String] = [:]
    private var previousUserID: String?
    private var previousIncompleteWrite = false
    private var setUpCompleted = false
    private let credentialKeys = [ServerConstants.Values.syncingV2TokenKey, ServerConstants.Values.refreshTokenKey,
                                  ServerConstants.Values.syncingEmailKey, ServerConstants.Values.syncingPasswordKey, ServerConstants.Values.appleAuthUserIDKey]

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Checked before any shared state is captured or changed, so a skipped test leaves the host untouched.
        setUpCompleted = false
        try skipWithoutKeychainEntitlement()
        // Past the probe, tearDown must restore whatever setUp captured, even if the capture below throws.
        setUpCompleted = true
        previousUserID = ServerSettings.userId
        previousIncompleteWrite = UserDefaults.standard.bool(forKey: "AurisIncompleteCredentialWrite")
        ServerSettings.invalidateAuthentication {}
        for key in credentialKeys {
            previous[key] = try KeychainHelper.string(for: key)
            XCTAssertTrue(KeychainHelper.removeKey(key))
        }
        UserDefaults.standard.set(false, forKey: "AurisIncompleteCredentialWrite")
    }

    override func tearDownWithError() throws {
        // Only a skipped setUp bypasses this: it captured nothing, so restoring would overwrite the host's real state.
        guard setUpCompleted else { return try super.tearDownWithError() }
        for key in credentialKeys {
            XCTAssertTrue(KeychainHelper.save(string: previous[key], key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock))
        }
        ServerSettings.userId = previousUserID
        UserDefaults.standard.set(previousIncompleteWrite, forKey: "AurisIncompleteCredentialWrite")
        try super.tearDownWithError()
    }


    @MainActor
    func testBackgroundSignoutCompletesCredentialClearBeforeMainAndPreservesWatchRestore() async throws {
        ServerSettings.setSyncingEmail(email: "old@example.com")
        ServerSettings.saveSyncingPassword("old-password")
        ServerSettings.setRefreshToken("old-refresh")
        ServerSettings.syncingV2Token = "old-access"
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            SyncManager.signout()
            returned.signal()
        }
        let completed = returned.wait(timeout: .now() + 1)
        XCTAssertEqual(completed, .success)
        guard completed == .success else { return }
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "AurisIncompleteCredentialWrite"),
                       "a successful clear must not depend on a future main-queue block or next launch")
        for key in credentialKeys { XCTAssertNil(try KeychainHelper.string(for: key)) }

        // WCSession can restore these plain fields immediately after signout returns.
        ServerSettings.setSyncingEmail(email: "watch@example.com")
        ServerSettings.saveSyncingPassword("watch-password")
        ServerSettings.setRefreshToken("watch-refresh")
        XCTAssertEqual(ServerSettings.syncingEmail(), "watch@example.com")
        let drained = expectation(description: "main notification effects completed")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(ServerSettings.syncingEmail(), "watch@example.com")
        XCTAssertEqual(ServerSettings.syncingPassword(), "watch-password")
        XCTAssertEqual(try ServerSettings.refreshToken(), "watch-refresh", "queued effects must not clear restored credentials again")
    }

    @MainActor
    func testBackgroundSignoutImmediatelyRejectsLateLoginAndSkipsEffectsAfterNewLogin() async throws {
        let pending = try XCTUnwrap(ServerSettings.beginAuthentication(email: "old@example.com"))
        let returned = DispatchSemaphore(value: 0)
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(forName: .serverUserWillBeSignedOut, object: nil, queue: nil) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        DispatchQueue.global().async {
            SyncManager.signout()
            returned.signal()
        }
        let completed = returned.wait(timeout: .now() + 1)
        XCTAssertEqual(completed, .success)
        guard completed == .success else { return }
        XCTAssertFalse(ServerSettings.commitAuthentication(
            AuthenticationResponse(token: "late-access", uuid: "old-account", email: "old@example.com", refreshToken: "late-refresh"),
            for: pending, password: "old-password"
        ), "signout intent invalidates a pending login before its queued effects run")
        let newer = try XCTUnwrap(ServerSettings.beginAuthentication(email: "new@example.com"))
        XCTAssertTrue(ServerSettings.commitAuthentication(
            AuthenticationResponse(token: "new-access", uuid: "new-account", email: "new@example.com", refreshToken: "new-refresh"),
            for: newer, password: "new-password"
        ))
        let drained = expectation(description: "queued signout had its chance")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(notifications, 0, "a superseded signout must not notify or clear the newer session")
        XCTAssertEqual(ServerSettings.syncingEmail(), "new@example.com")
        XCTAssertEqual(try ServerSettings.refreshToken(), "new-refresh")
    }

    @MainActor
    func testBackgroundSignoutAllowsNotificationObserverToReenterAuthentication() async {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        let notified = expectation(description: "signout observer ran without a background auth lock")
        let observer = NotificationCenter.default.addObserver(forName: .serverUserWillBeSignedOut, object: nil, queue: nil) { _ in
            XCTAssertTrue(Thread.isMainThread)
            let canReenter = ServerSettings.authenticationLockAvailableForTesting()
            XCTAssertTrue(canReenter, "notification must not synchronously wait on main while holding the auth lock")
            // Keep the RED variant bounded rather than blocking main on the disputed lock.
            if canReenter { _ = ServerSettings.syncingEmail() }
            notified.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        DispatchQueue.global().async { SyncManager.signout() }
        await fulfillment(of: [notified], timeout: 2)
        XCTAssertFalse(SyncManager.isUserLoggedIn())
    }

    @MainActor
    func testBackgroundRejectedRenewalReturnsBeforeMainCleanupAndCannotClearNewLogin() async throws {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("rejected-password")
        // The bound must stay a BLOCK on main: the contract is that a rejected
        // background renewal returns WITHOUT main-thread cooperation, so main
        // must be unavailable while it runs. Only the bound's LENGTH was the
        // flake: 1 s measured machine load on a nice-ed host, so it is now
        // generous (30 s). A correct renewal finishes in milliseconds; a
        // regression that waits on main (main.sync, or a main-queue signal)
        // deadlocks and fails the control at the timeout.
        let helper = TokenHelper(urlConnection: URLConnection { request in
            let data = try JSONSerialization.data(withJSONObject: ["errorMessageId": APIError.INCORRECT_PASSWORD.rawValue])
            return (data, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil))
        }, backgroundState: { false })
        let returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = helper.acquireToken()
            returned.signal()
        }
        let completed = returned.wait(timeout: .now() + 30)
        XCTAssertEqual(completed, .success, "renewal must release its lock without waiting for main effects")
        guard completed == .success else { return }

        let migration = TokenHelper(urlConnection: URLConnection { request in
            (nil, HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil))
        }, backgroundState: { true })
        XCTAssertNil(migration.acquireToken(onlyIfMissingRefresh: true), "main migration can acquire the released renewal lock")

        let login = try XCTUnwrap(ServerSettings.beginAuthentication(email: "new@example.com"))
        XCTAssertTrue(ServerSettings.commitAuthentication(
            AuthenticationResponse(token: "new-access", uuid: "new-account", email: "new@example.com", refreshToken: "new-refresh"),
            for: login, password: "new-password"
        ))
        let mainEffectsDrained = expectation(description: "queued cleanup had its chance")
        DispatchQueue.main.async { mainEffectsDrained.fulfill() }
        await fulfillment(of: [mainEffectsDrained], timeout: 2)
        XCTAssertEqual(ServerSettings.syncingEmail(), "new@example.com")
        XCTAssertEqual(try ServerSettings.refreshToken(), "new-refresh")
    }

    func testFirstLaunchClearAllowsPlainAccountRegistration() {
        SyncManager.clearTokensFromKeyChain()
        ServerSettings.setSyncingEmail(email: "registered@example.com")
        ServerSettings.saveSyncingPassword("registered-password")
        XCTAssertEqual(ServerSettings.syncingEmail(), "registered@example.com")
        XCTAssertEqual(ServerSettings.syncingPassword(), "registered-password")
        XCTAssertTrue(SyncManager.isUserLoggedIn())
    }

    func testRejectedStoredPasswordSignsOutForDefinitiveAccountErrors() {
        for error in [APIError.INCORRECT_PASSWORD, .EMAIL_NOT_FOUND] {
            ServerSettings.setSyncingEmail(email: "test@test.com")
            ServerSettings.saveSyncingPassword("rejected-password")
            UserDefaults.standard.set(false, forKey: "AurisIncompleteCredentialWrite")
            XCTAssertTrue(SyncManager.isUserLoggedIn(), "test premise: an existing password session")
            let helper = TokenHelper(urlConnection: URLConnection { request in
                let data = try JSONSerialization.data(withJSONObject: ["errorMessageId": error.rawValue])
                return (data, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil))
            }, backgroundState: { false })
            XCTAssertNil(helper.acquireToken())
            XCTAssertFalse(SyncManager.isUserLoggedIn())
            XCTAssertNil(ServerSettings.syncingPassword())
        }
    }

    func testRejectedPasswordResponseCannotSignOutASupersedingLogin() throws {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("old-password")
        let helper = TokenHelper(urlConnection: URLConnection { request in
            let login = try XCTUnwrap(ServerSettings.beginAuthentication(email: "new@example.com"))
            let response = AuthenticationResponse(token: "new-access", uuid: "new-account", email: "new@example.com", refreshToken: "new-refresh")
            XCTAssertTrue(ServerSettings.commitAuthentication(response, for: login, password: "new-password"))
            let data = try JSONSerialization.data(withJSONObject: ["errorMessageId": APIError.INCORRECT_PASSWORD.rawValue])
            return (data, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil))
        }, backgroundState: { false })
        XCTAssertNil(helper.acquireToken())
        XCTAssertEqual(ServerSettings.syncingEmail(), "new@example.com")
        XCTAssertEqual(ServerSettings.syncingV2Token, "new-access")
        XCTAssertEqual(try ServerSettings.refreshToken(), "new-refresh")
    }

    @MainActor
    func testMainThreadMigrationDoesNotWaitOnRenewalsMainThreadStateQuery() {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("1234")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "background renewal finished")
        let stateLock = NSLock()
        var queryTimedOut = false
        let helper = TokenHelper(urlConnection: URLConnection { request in
            (nil, HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil))
        }, backgroundState: {
            if Thread.isMainThread { return true }
            entered.signal()
            let timedOut = release.wait(timeout: .now() + 2) == .timedOut
            stateLock.withLock { queryTimedOut = timedOut }
            return true
        })
        DispatchQueue.global().async {
            _ = helper.acquireToken()
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        // The background caller is deliberately parked in its main-state query. This
        // main-thread migration must acquire/release the renewal lock before we unpark it.
        XCTAssertNil(helper.acquireToken(onlyIfMissingRefresh: true))
        release.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertFalse(stateLock.withLock { queryTimedOut }, "renewal held its lock while waiting on main")
    }

    func testPasswordMigrationBackoffIsSharedAndResetsForANewSession() {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("legacy-password")
        let now = Date()
        var attempts = 0
        let failedAttempt = { attempts += 1 }
        ServerSettings.refreshPasswordSessionIfNeeded(now: now, acquire: failedAttempt)
        ServerSettings.refreshPasswordSessionIfNeeded(now: now.addingTimeInterval(1), acquire: failedAttempt)
        XCTAssertEqual(attempts, 1, "a failed migration must not repeat at every credential lookup")
        ServerSettings.refreshPasswordSessionIfNeeded(now: now.addingTimeInterval(61), acquire: failedAttempt)
        XCTAssertEqual(attempts, 2, "a transient failure becomes eligible after the retry interval")

        SyncManager.clearTokensFromKeyChain()
        ServerSettings.setSyncingEmail(email: "new@example.com")
        ServerSettings.saveSyncingPassword("new-password")
        ServerSettings.refreshPasswordSessionIfNeeded(now: now.addingTimeInterval(62), acquire: failedAttempt)
        XCTAssertEqual(attempts, 3, "a different session does not inherit the prior session's backoff")
    }

    func testConcurrentPasswordMigrationIsSuppressedEvenPastTheRetryDeadline() {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("legacy-password")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "first migration returned")
        let now = Date()
        let stateLock = NSLock()
        var released = false
        DispatchQueue.global().async {
            ServerSettings.refreshPasswordSessionIfNeeded(now: now) {
                entered.signal()
                let succeeded = release.wait(timeout: .now() + 2) == .success
                stateLock.withLock { released = succeeded }
            }
            finished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 1), .success)
        ServerSettings.refreshPasswordSessionIfNeeded(now: now.addingTimeInterval(120)) {
            XCTFail("an in-flight migration must suppress another provider's attempt")
        }
        release.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertTrue(stateLock.withLock { released }, "test release must beat the bounded cleanup timeout")
    }

    func testRenewalCanOmitAccountFieldsButCannotChangeTheCapturedAccount() throws {
        for (email, uuid, accepted) in [(nil, nil, true), ("other@example.com", nil, false), (nil, "other-account", false)] as [(String?, String?, Bool)] {
            ServerSettings.setSyncingEmail(email: "test@test.com")
            ServerSettings.userId = "uuid-test"
            ServerSettings.setRefreshToken("refresh-existing")
            ServerSettings.syncingV2Token = "access-existing"
            let helper = TokenHelper(urlConnection: URLConnection { request in
                var response = Api_TokenLoginResponse()
                response.accessToken = "access-renewed"
                if let email { response.email = email }
                if let uuid { response.uuid = uuid }
                return (try response.serializedData(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            }, backgroundState: { true })
            XCTAssertEqual(helper.acquireToken(), accepted ? "access-renewed" : nil)
            XCTAssertEqual(ServerSettings.syncingV2Token, accepted ? "access-renewed" : "access-existing")
            XCTAssertEqual(try ServerSettings.refreshToken(), "refresh-existing")
            XCTAssertEqual(ServerSettings.syncingEmail(), "test@test.com")
            XCTAssertEqual(ServerSettings.userId, "uuid-test")
        }
    }

    func testSSORenewalUsesRefreshGrantAndPreservesAnOmittedRefreshToken() throws {
        // The watch restores credentials through these plain setters after signout.
        SyncManager.clearTokensFromKeyChain()
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.userId = "uuid-test"
        ServerSettings.setRefreshToken("refresh-existing")
        ServerSettings.syncingV2Token = "access-existing"
        XCTAssertTrue(SyncManager.isUserLoggedIn())
        XCTAssertEqual(try ServerSettings.refreshToken(), "refresh-existing")
        var requests = 0
        let helper = TokenHelper(urlConnection: URLConnection { request in
            requests += 1
            XCTAssertEqual(request.url, ServerHelper.asUrl(ServerConstants.Urls.api() + "user/token"))
            let body = try Api_UserTokenRequest(serializedBytes: XCTUnwrap(request.httpBody))
            XCTAssertEqual(body.refreshToken, "refresh-existing")
            XCTAssertEqual(body.grantType, "refresh_token")
            var response = Api_TokenLoginResponse()
            response.accessToken = "access-renewed"
            response.uuid = "uuid-test"
            response.email = "test@test.com"
            return (try response.serializedData(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
        }, backgroundState: { true })
        XCTAssertEqual(helper.acquireToken(), "access-renewed")
        XCTAssertEqual(try ServerSettings.refreshToken(), "refresh-existing")
        XCTAssertEqual(ServerSettings.syncingV2Token, "access-renewed")
        XCTAssertEqual(requests, 1)
    }

    /// Tests the acquirePasswordToken function
    func testAcquirePasswordToken() {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("1234")

        let tokenHelper = TokenHelper(urlConnection: URLConnection { request in
            let url = ServerHelper.asUrl(ServerConstants.Urls.api() + "user/login_pocket_casts")
            if request.url == url {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=UTF8")
                let body = try XCTUnwrap(request.httpBody)
                let decoded = try JSONSerialization.jsonObject(with: body) as? [String: String]
                XCTAssertEqual(decoded?["email"], "test@test.com")
                XCTAssertEqual(decoded?["password"], "1234")
                let data = try JSONSerialization.data(withJSONObject: ["accessToken": "1234", "refreshToken": "refresh-1234", "uuid": "uuid-test", "email": "test@test.com"])
                return (data, response)
            } else {
                throw NSError()
            }
        })
        do {
            let response = try tokenHelper.acquirePasswordToken()
            XCTAssertEqual(response?.token, "1234")
            XCTAssertEqual(response?.email, "test@test.com")
            XCTAssertEqual(response?.refreshToken, "refresh-1234")
            XCTAssertNotNil(response?.uuid, "Should receive UUID")
        } catch {
            XCTFail("Acquire Password Token shouldn't fail: \(error)")
        }
    }

    /// Tests the acquireAsyncToken function with
    func testAcquireAsyncToken() {
        ServerSettings.setSyncingEmail(email: "test@test.com")
        ServerSettings.saveSyncingPassword("1234")

        let tokenHelper = TokenHelper(urlConnection: URLConnection { request in
            let url = ServerHelper.asUrl(ServerConstants.Urls.api() + "user/login_pocket_casts")
            if request.url == url {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=UTF8")
                let body = try XCTUnwrap(request.httpBody)
                let decoded = try JSONSerialization.jsonObject(with: body) as? [String: String]
                XCTAssertEqual(decoded?["email"], "test@test.com")
                XCTAssertEqual(decoded?["password"], "1234")
                let data = try JSONSerialization.data(withJSONObject: ["accessToken": "1234", "refreshToken": "refresh-1234", "uuid": "uuid-test", "email": "test@test.com"])
                return (data, response)
            } else {
                throw NSError()
            }
        })

        let expectation = XCTestExpectation(description: "Waiting on asyncAcquireToken to complete")
        tokenHelper.asyncAcquireToken { result in
            switch result {
            case .success(let response):
                XCTAssertEqual(response?.token, "1234")
                XCTAssertEqual(response?.email, "test@test.com")
            XCTAssertEqual(response?.refreshToken, "refresh-1234")
                XCTAssertNotNil(response?.uuid, "Should receive UUID")
            case .failure(let error):
                XCTFail("Failed async acquire with error: \(error)")
            }
            expectation.fulfill()
        }
        wait(for: [expectation])
    }

    func testCallSecureURL() {

        let tokenHelper = TokenHelper(urlConnection: URLConnection { request in
            switch request.url {
            case URL.userUpdate:
                let response = HTTPURLResponse(url: .userUpdate, statusCode: 200, httpVersion: nil, headerFields: nil)
                // Any data will do here, just to see if it makes it through
                let data = "Test".data(using: .utf8)
                return (data, response)
            default:
                throw NSError()
            }
        }, isLoggedIn: { false })

        let expectation = XCTestExpectation(description: "Waiting on callSecureUrl to complete")
        tokenHelper.callSecureUrl(request: URLRequest(url: .userUpdate)) { response, data, error in
            if let error {
                XCTFail("Failed async acquire with error: \(error)")
            } else {
                XCTAssertNotNil(response, "Should have received response")
                XCTAssertNotNil(data, "Should have received data")
            }
            expectation.fulfill()
        }
        wait(for: [expectation])
    }

    /// End-to-end logged-in request path: a stored access token is attached as Bearer by
    /// performCallSecureUrl and the request reaches the connection without an acquire. Keeps
    /// the isLoggedIn branch covered now that testCallSecureURL injects the logged-out check.
    func testCallSecureURLAttachesStoredTokenWhenLoggedIn() throws {
        ServerSettings.syncingV2Token = "stored-access"

        let tokenHelper = TokenHelper(urlConnection: URLConnection { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer stored-access",
                           "the stored token rides as the Bearer credential")
            let response = HTTPURLResponse(url: .userUpdate, statusCode: 200, httpVersion: nil, headerFields: nil)
            return ("Test".data(using: .utf8), response)
        }, isLoggedIn: { true })

        let expectation = XCTestExpectation(description: "Waiting on logged-in callSecureUrl to complete")
        tokenHelper.callSecureUrl(request: URLRequest(url: .userUpdate)) { response, data, error in
            if let error {
                XCTFail("Failed logged-in call with error: \(error)")
            } else {
                XCTAssertNotNil(response, "Should have received response")
                XCTAssertNotNil(data, "Should have received data")
            }
            expectation.fulfill()
        }
        wait(for: [expectation])
    }
}
