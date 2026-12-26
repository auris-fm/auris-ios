import XCTest
@testable import PocketCastsUtils
@testable import podcasts

/// The coordinator keeps the projection refresh it armed and cancels it when the
/// identity it was armed for is invalidated — sign-out, a login-state loss,
/// reinstalling the observers, removing them — and a new arm cancels the previous one.
/// A refresh armed for one identity must not still be running after that identity is
/// gone. Each control holds the projection response on the wire, acts on the
/// coordinator, and asserts the wire saw the cancellation.
final class VoiceSharingPendingRefreshCancellationTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var store: VoiceSharingEnrollmentStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "pending-refresh-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        HeldProjectionWire.reset()
        store = VoiceSharingEnrollmentStore(
            defaults: defaults,
            accountScopeProvider: { "account-a" },
            sessionIdentityProvider: { "gen-1" })
    }

    override func tearDownWithError() throws {
        HeldProjectionWire.reset()
        defaults.removePersistentDomain(forName: suiteName)
        try super.tearDownWithError()
    }

    /// (a) Sign-out while the launch refresh is on the wire: the armed refresh is
    /// cancelled and its projection never reaches the store.
    func test_signOutCancelsTheArmedProjectionRefresh() async throws {
        let center = RecordingNotificationCenter()
        let coordinator = makeCoordinator()
        let uninstall = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { true },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { true })
        defer { uninstall() }

        XCTAssertTrue(HeldProjectionWire.awaitStart(0), "premise: the cold-start refresh reached the wire")
        center.post(name: .serverUserWillBeSignedOut)

        XCTAssertTrue(HeldProjectionWire.awaitCancelled(0),
                      "sign-out cancels the refresh armed for the identity that just left")
        HeldProjectionWire.answer(0, epoch: "epoch-signed-out")
        await coordinator.settleObservedWork()
        XCTAssertNil(store.currentAuthoritativeState,
                     "a cancelled refresh never applies its projection")
    }

    /// Login-state loss is the same identity invalidation as sign-out for the refresh
    /// it armed: the in-flight fetch is cancelled.
    func test_loginStateLossCancelsTheArmedProjectionRefresh() async throws {
        let center = RecordingNotificationCenter()
        let coordinator = makeCoordinator()
        let uninstall = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { true },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { false })
        defer { uninstall() }

        XCTAssertTrue(HeldProjectionWire.awaitStart(0), "premise: the cold-start refresh reached the wire")
        center.post(name: .userLoginDidChange)

        XCTAssertTrue(HeldProjectionWire.awaitCancelled(0),
                      "a login-state loss cancels the refresh armed for the old identity")
        HeldProjectionWire.answer(0, epoch: "epoch-signed-out")
        await coordinator.settleObservedWork()
        XCTAssertNil(store.currentAuthoritativeState,
                     "a cancelled refresh never applies its projection")
    }

    /// Removing the installation cancels what it armed. The store fence is still
    /// intact here, so a refresh left running would be applied — the empty store
    /// proves the cancellation stopped it.
    func test_uninstallCancelsTheArmedProjectionRefresh() async throws {
        let center = RecordingNotificationCenter()
        let coordinator = makeCoordinator()
        let uninstall = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { true },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { true })

        XCTAssertTrue(HeldProjectionWire.awaitStart(0), "premise: the cold-start refresh reached the wire")
        uninstall()

        XCTAssertTrue(HeldProjectionWire.awaitCancelled(0),
                      "removing the observers cancels the refresh they armed")
        HeldProjectionWire.answer(0, epoch: "epoch-uninstalled")
        await coordinator.settleObservedWork()
        XCTAssertNil(store.currentAuthoritativeState,
                     "the cancelled refresh's projection is never applied")
    }

    /// Installing again invalidates the previous installation's refresh: only the
    /// latest installation's work survives.
    func test_reinstallCancelsThePreviousArmedProjectionRefresh() async throws {
        let center = RecordingNotificationCenter()
        let coordinator = makeCoordinator()
        let first = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { true },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { true })
        defer { first() }

        XCTAssertTrue(HeldProjectionWire.awaitStart(0), "premise: the first installation armed a refresh")
        let second = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { false },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { true })
        defer { second() }

        XCTAssertTrue(HeldProjectionWire.awaitCancelled(0),
                      "reinstalling cancels the refresh the previous installation armed")
        XCTAssertFalse(HeldProjectionWire.awaitStart(1, timeout: 0.2),
                       "the replacement installation does not arm a refresh of its own")
        HeldProjectionWire.answer(0, epoch: "epoch-reinstalled")
        await coordinator.settleObservedWork()
        XCTAssertNil(store.currentAuthoritativeState)
    }

    /// (b) Two arms: the first is cancelled, the second answers, and only the second
    /// projection is applied.
    func test_secondArmCancelsTheFirstAndOnlyTheSecondApplies() async throws {
        let center = RecordingNotificationCenter()
        let coordinator = makeCoordinator()
        let uninstall = coordinator.installIdentityInvalidation(
            onNotificationCenter: center,
            startupAuthReadable: { true },
            scheduledRefreshClient: makeClient(),
            loginStateReadable: { true })
        defer { uninstall() }

        XCTAssertTrue(HeldProjectionWire.awaitStart(0), "premise: the cold-start refresh reached the wire")
        center.post(name: .userLoginDidChange)

        XCTAssertTrue(HeldProjectionWire.awaitStart(1), "premise: the login notification armed a second refresh")
        XCTAssertTrue(HeldProjectionWire.awaitCancelled(0),
                      "the new arm cancels the refresh it replaces")
        HeldProjectionWire.answer(1, epoch: "epoch-second")
        HeldProjectionWire.answer(0, epoch: "epoch-first")
        await coordinator.settleObservedWork()

        XCTAssertEqual(store.currentAuthoritativeState?.membership.enrollmentEpoch, "epoch-second",
                       "only the latest arm's projection is applied")
    }

    // MARK: - Wiring

    private func makeCoordinator() -> VoiceSharingCoordinator {
        VoiceSharingCoordinator(enrollmentStore: store, scheduledWorkObserver: .init { _ in })
    }

    private func makeClient() -> VoiceSharingAccountClient {
        let session = HeldProjectionWire.session()
        addTeardownBlock { session.invalidateAndCancel() }
        return VoiceSharingAccountClient(
            baseURLProvider: { "https://unit.test" },
            tokenProvider: PendingRefreshToken(),
            session: session,
            sessionIdentity: { "gen-1" },
            membershipStore: store)
    }
}

private struct PendingRefreshToken: CloudTokenProviding {
    func token() async -> String? { "token" }
    func prepare() async {}
    func handleUnauthorized(rejectedToken: String?) async {}
}

/// Holds every projection response on the wire until the test answers it, records
/// whether the transport cancelled the load (`stopLoading`), and lets the test wait
/// on start / cancellation with a bounded wait instead of a fixed sleep.
private final class HeldProjectionWire: URLProtocol {
    private static let condition = NSCondition()
    private static var started = 0
    private static var live: [Int: HeldProjectionWire] = [:]
    private static var answered: Set<Int> = []
    private static var cancelled: Set<Int> = []

    private var index = -1

    static func reset() {
        condition.lock()
        started = 0
        live = [:]
        answered = []
        cancelled = []
        condition.unlock()
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldProjectionWire.self]
        return URLSession(configuration: configuration)
    }

    /// True once `count` requests have reached the wire (a bounded wait: false on timeout).
    static func awaitStart(_ count: Int, timeout: TimeInterval = 5) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while started <= count {
            if !condition.wait(until: deadline) { return started > count }
        }
        return true
    }

    /// True once request `index` was cancelled (a bounded wait: false on timeout).
    static func awaitCancelled(_ index: Int, timeout: TimeInterval = 5) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while !cancelled.contains(index) {
            if !condition.wait(until: deadline) { return cancelled.contains(index) }
        }
        return true
    }

    /// Lets the held response for `index` through, carrying a projection under `epoch`.
    static func answer(_ index: Int, epoch: String) {
        condition.lock()
        let wire = live[index]
        answered.insert(index)
        condition.unlock()
        wire?.reply(epoch: epoch)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        HeldProjectionWire.condition.lock()
        index = HeldProjectionWire.started
        HeldProjectionWire.started += 1
        HeldProjectionWire.live[index] = self
        HeldProjectionWire.condition.broadcast()
        HeldProjectionWire.condition.unlock()
        // Deliberately no reply: the load stays on the wire until the test answers it.
    }

    override func stopLoading() {
        HeldProjectionWire.condition.lock()
        if index >= 0, !HeldProjectionWire.answered.contains(index) {
            HeldProjectionWire.cancelled.insert(index)
        }
        HeldProjectionWire.condition.broadcast()
        HeldProjectionWire.condition.unlock()
    }

    private func reply(epoch: String) {
        guard let url = request.url else { return }
        let body: [String: Any] = [
            "schema_version": 1, "plan": "free",
            "voice_sharing_enrolled": true, "enrollment_epoch": epoch,
            "accepted_disclosure_version": "voice-sharing-v1",
            "withdrawal_state": "active",
        ]
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}
