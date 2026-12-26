import Foundation
import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// accounts.md "Terms acceptance": while the session has not accepted the
/// current terms, a signed-in request is held on the phone. `TokenHelper`'s
/// request gate covers the URLs it sends itself, but sync and up-next
/// (`ApiBaseTask`), background sync (`BackgroundSyncManager`) and the cloud
/// credential path build their own requests. They all read the session bearer
/// at ONE accessor — `TokenHelper.requestBearer()` — which returns nothing
/// while held, so each path behaves as signed out and sends nothing.
final class SessionBearerHoldTests: XCTestCase {
    private final class SendRecorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "SessionBearerHold SendRecorder")
        private var storage: [String] = []
        func append(_ path: String) { queue.sync { storage.append(path) } }
        var paths: [String] { queue.sync { storage } }
    }

    private var previousToken: String?
    /// The terms fact lives in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        suiteName = "SessionBearerHoldTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
        // Restored in a teardown block, so the network guard's end-of-test
        // leftover check (which runs in its own teardown block, registered
        // first, and therefore last) sees the host as this class found it.
        addTeardownBlock { [previousToken, defaults, suiteName] in
            ServerSettings.syncingV2Token = previousToken
            defaults?.removePersistentDomain(forName: suiteName)
        }
    }

    override func tearDown() {
        super.tearDown()
    }

    private func setTermsCurrent(_ current: Bool) {
        ServerSettings.setAccountTermsCurrent(current, defaults: defaults)
    }

    private func urlConnection(_ record: SendRecorder) -> URLConnection {
        URLConnection(mockHandler: { request in
            record.append(request.url?.path ?? "")
            return (nil, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
        })
    }

    private func tokenHelper(_ urlConnection: URLConnection) -> TokenHelper {
        TokenHelper(urlConnection: urlConnection, isLoggedIn: { true }, defaults: defaults)
    }

    func test_requestBearer_isTheStoredToken_whileTheTermsAreCurrent() {
        setTermsCurrent(true)
        let record = SendRecorder()
        let helper = tokenHelper(urlConnection(record))
        XCTAssertEqual(helper.requestBearer(), "held-access-token")
    }

    /// The stored-bearer read (the cloud token provider's default reader)
    /// hands out the stored token while current and nothing while held.
    func test_storedBearer_isTheStoredToken_whileTheTermsAreCurrent() {
        setTermsCurrent(true)
        let record = SendRecorder()
        let helper = tokenHelper(urlConnection(record))
        XCTAssertEqual(helper.storedBearer(), "held-access-token")
        XCTAssertEqual(record.paths, [])
    }

    func test_storedBearer_returnsNothing_whileHeld() {
        setTermsCurrent(false)
        let record = SendRecorder()
        let helper = tokenHelper(urlConnection(record))
        XCTAssertNil(helper.storedBearer(), "a held session hands no bearer to a request")
        XCTAssertEqual(record.paths, [], "and nothing leaves the phone")
    }

    /// A signed-out session has no token; the stored-bearer read returns nil
    /// and does NOT start an acquire (the cloud provider's own background
    /// acquire is what runs then — and it is `onlyIfMissingRefresh`, which
    /// sends no bearer).
    func test_storedBearer_whenSignedOut_returnsNothingWithoutAcquiring() {
        setTermsCurrent(true)
        ServerSettings.syncingV2Token = nil
        let record = SendRecorder()
        let helper = TokenHelper(urlConnection: urlConnection(record), isLoggedIn: { false }, defaults: defaults)
        XCTAssertNil(helper.storedBearer())
        XCTAssertEqual(record.paths, [], "a plain read never dials")
    }

    func test_requestBearer_returnsNothing_whileHeld() {
        setTermsCurrent(false)
        let record = SendRecorder()
        let helper = tokenHelper(urlConnection(record))
        XCTAssertNil(helper.requestBearer(), "a held session hands no bearer to a request")
        XCTAssertEqual(record.paths, [], "and nothing leaves the phone")
    }

    /// A sync task (sync, up-next and the other ApiBaseTask subclasses) gets
    /// its bearer from the one accessor: held, it acquires nothing and sends
    /// nothing, and reports the token as failed exactly like being signed out.
    func test_heldSession_syncTaskSendsNothing() {
        setTermsCurrent(false)
        let record = SendRecorder()
        let connection = urlConnection(record)
        let task = SyncTask(urlConnection: connection, tokenHelper: tokenHelper(connection))

        task.runTaskSynchronously()

        XCTAssertEqual(record.paths, [], "a held sync task must not send anything")
        XCTAssertEqual(task.status, .failed, "it behaves as signed out")
    }

    /// Background sync builds its own request with the bearer: held, it
    /// schedules nothing (no session, no download task) and does not advance
    /// its throttle timestamp.
    func test_heldSession_backgroundSyncSchedulesNothing() {
        setTermsCurrent(false)
        let record = SendRecorder()
        let manager = BackgroundSyncManager(tokenHelper: tokenHelper(urlConnection(record)))

        manager.performBackgroundRefresh(subscribedPodcasts: [])

        XCTAssertNil(manager.lastBgSyncDate, "a held background refresh is skipped before any task is scheduled")
        XCTAssertTrue(manager.pendingTasks.isEmpty)
        XCTAssertEqual(record.paths, [])
    }
}
