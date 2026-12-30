import Foundation
import ObjectiveC.runtime
import XCTest
@testable import PocketCastsServer

/// A test-bundle-only guard against unit tests reaching the real network.
///
/// How it works: at test-bundle load the Objective-C `+load` hook in
/// `NetworkDependencyGuardBootstrap.m` (the runtime invokes `+load` on every
/// class in the bundle image — Swift classes don't get one, and the target's
/// generated Info.plist has no principal class) calls the installer, which
/// swizzles `URLSession`'s session factories
/// (`sessionWithConfiguration:` and `sessionWithConfiguration:delegate:delegateQueue:`).
/// Each factory receives the caller's configuration; before creating the
/// session it appends `GuardURLProtocol` to that configuration's
/// `protocolClasses` through the normal SETTER — no getter swizzle, which is
/// important because Apple's private configuration subclass does not route
/// through a swizzled getter. Every session built after bundle load —
/// `.default`, `.ephemeral`, or a hand-built configuration — therefore carries
/// the guard as the LAST protocol class, behind whatever stubs the caller set.
/// The guard claims only requests no stub handled and that are not loopback:
/// by construction, requests bound for the internet. It records the URL and
/// the running test's name, fails THAT test immediately (recording an
/// `XCTIssue` on it, so a swallowed connection error cannot hide the network
/// use), and answers with a connection error so nothing hangs.
///
/// Coverage, stated precisely: this sees every session created through the
/// `sessionWithConfiguration` factories after bundle load — `.default`,
/// `.ephemeral`, and hand-built configurations. `URLSession.shared` is NOT
/// covered: the host app creates it before the test bundle loads and it does
/// not go through the swizzled factories, so an already-created session's
/// resolved protocol stack cannot be re-armed. Raw sockets (BSD sockets,
/// Network.framework's `NWConnection`) and other non-`URLSession` APIs are also
/// not covered by a URL loading guard. Both gaps are listed surface, to be
/// found another way.
///
/// Loopback passes through untouched, because the app's local servers and
/// fixtures use it.
///
/// WebSocket exclusion, stated explicitly: `URLSessionWebSocketTask` traffic is
/// NOT observed. URL protocol classes intercept data/upload/download tasks;
/// they do not see a WebSocket task's handshake or frames, so a `wss://`
/// endpoint reached through a WebSocket task is outside this guard's observed
/// interval even though the same URL through a data task would be claimed.
///
/// Nothing here ships: the file lives in the test target only.
enum NetworkDependencyGuard {
    private static let lock = NSLock()
    /// Recorded violations, one line per request: "<test name> <URL>".
    private static var violations: [String] = []
    /// Requests to exempt hosts, answered locally and never sent.
    private static var exemptions: [String] = []
    private static var swizzled = false

    /// Swizzles URLSession's two session factories. Idempotent.
    static func install() {
        lock.lock()
        defer { lock.unlock() }
        guard !swizzled else { return }
        let cls: AnyClass = URLSession.self
        let selA = NSSelectorFromString("ndg_sessionWithConfiguration:")
        let selB = NSSelectorFromString("ndg_sessionWithConfiguration:delegate:delegateQueue:")
        for (newSel, origSel) in [(selA, NSSelectorFromString("sessionWithConfiguration:")),
                                  (selB, NSSelectorFromString("sessionWithConfiguration:delegate:delegateQueue:"))] {
            guard let newMethod = class_getClassMethod(cls, newSel),
                  let origMethod = class_getClassMethod(cls, origSel) else {
                assertionFailure("NetworkDependencyGuard: could not find factory \(origSel)")
                return
            }
            method_exchangeImplementations(origMethod, newMethod)
        }
        swizzled = true
    }

    /// Appends the guard behind whatever stubs the configuration carries, via
    /// the normal setter (works on Apple's private configuration subclasses).
    static func arm(_ configuration: URLSessionConfiguration) {
        // Measured fact (control run, iOS 26.5 sim): appending the guard to a
        // `.default` configuration's system protocol list is SILENTLY IGNORED
        // by CFNetwork — the request bypasses the custom class entirely — while
        // an explicitly REPLACED list is honoured (the suite's URLProtocol
        // stubs have always replaced). So arm() replaces: keep the caller's
        // own custom protocol classes (its stubs) in order, drop the private
        // system placeholders, and put the guard behind them.
        let custom = (configuration.protocolClasses ?? []).filter { cls in
            String(describing: cls).hasPrefix("_NS") == false
        }
        var classes = custom.filter { $0 != GuardURLProtocol.self }
        classes.append(GuardURLProtocol.self)
        configuration.protocolClasses = classes
    }

    /// Host suffixes the guard answers itself without letting the request
    /// leave the machine. The crash reporter (Sentry, kept per the analytics
    /// inventory) ships a pending envelope to its ingest host as soon as
    /// `CrashLogging.start()` runs — production behavior, not an accidental
    /// test dependency — so a full `setupAnalytics()` in a test would otherwise
    /// send real data to the production Sentry project from CI. Instead the
    /// guard claims these hosts too, records the request in the exemption
    /// ledger (`drainExemptions()`), and answers with a canned 200: the test
    /// can still observe and assert on the traffic, but nothing is sent.
    /// Everything else — including `public-api.wordpress.com` and
    /// `gravatar.com` — is claimed and failed as a violation. Add nothing here
    /// without an inventory line that says the traffic is deliberate.
    private static let exemptHostSuffixes = [".sentry.io"]

    /// True for hosts the guard answers itself without sending (see the
    /// exemption list above).
    static func isExempt(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        return exemptHostSuffixes.contains { host.hasSuffix($0) }
    }

    /// True for hosts whose traffic never leaves the machine.
    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return true }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
            || host == "0.0.0.0" || host.hasSuffix(".localhost")
    }

    /// Records one request. Returns the violation line when the request was to a
    /// non-loopback host. When a test is running, the guard also fails THAT
    /// test immediately: a connection error alone is not enough, because code
    /// under test often swallows connection errors and the test still passes.
    @discardableResult
    static func record(_ request: URLRequest) -> String? {
        guard !isLoopback(request.url?.host) else { return nil }
        // ONE snapshot of name + case, so a violation can never carry one
        // test's name and another test's case.
        let who = RunningTestObservation.snapshot()
        let line = "\(who.name ?? "<no test running>") \(request.url?.absoluteString ?? "<no url>")"
        if isExempt(request.url?.host) {
            // Answered locally with a canned 200, never sent: ledger only.
            lock.lock()
            exemptions.append(line)
            lock.unlock()
            return nil
        }
        lock.lock()
        violations.append(line)
        lock.unlock()
        let issue = XCTIssue(type: .assertionFailure,
                             compactDescription: "test reached the real network: \(line)",
                             detailedDescription: "test reached the real network: \(line)")
        if let testCase = who.testCase {
            // Recorded directly on the captured case from the loading queue:
            // XCTest attributes record() regardless of thread (measured), and
            // this needs no main-queue round trip, so a synchronous caller on
            // main waiting for the request cannot deadlock the loader.
            testCase.record(issue)
        } else {
            // No test was running (a request between tests, or from the host
            // app). Held so it cannot be silently discarded within the observed
            // interval: delivered at the NEXT test boundary. A violation
            // recorded after the LAST test finishes is outside the observed
            // interval and is not reported by this mechanism.
            RunningTestObservation.holdUnattributed(issue)
        }
        return line
    }

    /// Snapshot of the exemption ledger (requests answered locally, never
    /// sent), and clears it.
    static func drainExemptions() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let all = exemptions
        exemptions = []
        return all
    }

    /// Snapshot of everything recorded so far, and clears it.
    static func drainViolations() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let all = violations
        violations = []
        return all
    }

    /// Asserts that a configuration carries the test's own stub, so the
    /// guarantee "nothing reached the network" holds by construction for that
    /// session: with the stub present, the guard behind it sees only what the
    /// stub declines.
    static func assertStubbed(_ configuration: URLSessionConfiguration,
                              stub: AnyClass,
                              file: StaticString = #filePath,
                              line: UInt = #line) {
        let classes = configuration.protocolClasses ?? []
        if !classes.contains(where: { $0 == stub }) {
            XCTFail("session built without \(stub); a request from it would reach the real network",
                    file: file, line: line)
        }
    }
}

extension URLSession {
    /// The swizzled factory implementations. With
    /// `method_exchangeImplementations` the two selectors point at each other's
    /// implementations, so calling the `ndg_` selector here reaches the ORIGINAL
    /// factory. The configuration is armed through its normal SETTER before the
    /// session is built, so the session's resolved protocol stack includes the
    /// guard behind the caller's stubs.
    /// Replacement for `+[NSURLSession sessionWithConfiguration:]`. With
    /// `method_exchangeImplementations` the two selectors point at each other's
    /// implementations, so calling the `ndg_` selector here reaches the ORIGINAL
    /// factory. The configuration is armed through its normal SETTER before the
    /// session is built, so the session's resolved protocol stack includes the
    /// guard behind the caller's stubs.
    @objc(ndg_sessionWithConfiguration:) class func ndg_sessionWithConfiguration(_ configuration: URLSessionConfiguration) -> URLSession {
        NetworkDependencyGuard.arm(configuration)
        return URLSession.ndg_sessionWithConfiguration(configuration)
    }

    /// Replacement for `+[NSURLSession sessionWithConfiguration:delegate:delegateQueue:]`.
    @objc(ndg_sessionWithConfiguration:delegate:delegateQueue:) class func ndg_sessionWithConfiguration(_ configuration: URLSessionConfiguration,
                                                  delegate: URLSessionTaskDelegate?,
                                                  delegateQueue: OperationQueue?) -> URLSession {
        NetworkDependencyGuard.arm(configuration)
        return URLSession.ndg_sessionWithConfiguration(configuration, delegate: delegate, delegateQueue: delegateQueue)
    }
}

/// Called by `NetworkDependencyGuardBootstrap.m`'s `+load` at bundle load —
/// before any test runs, before any test-built session exists.
@_cdecl("ndg_install_network_guard")
public func ndg_install_network_guard() {
    NetworkDependencyGuard.install()
    RunningTestObservation.install()
}

/// Tracks the running test so a violation can fail THAT test, not just be
/// logged for teardown. State is written only here (the observer), read by the
/// guard.
enum RunningTestObservation {
    private static let stateLock = NSLock()
    private static var name: String?
    private static weak var currentTestCase: XCTestCase?

    static var current: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return name
    }

    /// One atomic snapshot of the running test's name and case.
    static func snapshot() -> (name: String?, testCase: XCTestCase?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (name, currentTestCase)
    }

    private static var unattributed: [XCTIssue] = []

    /// Holds violations recorded while no test was running.
    static func holdUnattributed(_ issue: XCTIssue) {
        stateLock.lock()
        unattributed.append(issue)
        stateLock.unlock()
    }

    /// Suite-level failure path: drains violations recorded outside any test
    /// and attaches them to the nearest available context. Delivered at the
    /// next test boundary; bounded by the observed interval — after the LAST
    /// test finishes there is no boundary left, and this mechanism reports
    /// nothing further.
    static func drainUnattributed() -> [XCTIssue] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let all = unattributed
        unattributed = []
        return all
    }

    static func install() {
        XCTestObservationCenter.shared.addTestObserver(TestNameObserver.shared)
    }

    fileprivate static func set(currentTestName: String?, testCase: XCTestCase?) {
        stateLock.lock()
        name = currentTestName
        currentTestCase = testCase
        stateLock.unlock()
    }
}

private final class TestNameObserver: NSObject, XCTestObservation {
    static let shared = TestNameObserver()

    func testCaseWillStart(_ testCase: XCTestCase) {
        // Leftover host session state: a signed-in host or a stored access token
        // that a test does not clean up is the precondition for the production
        // coordinator's cold-start refresh to reach the real gateway inside a
        // LATER test. The check runs in a teardown block the test itself owns,
        // so it is the test that left it behind that fails — by name — and not
        // the innocent test that runs after it. (Recording is not allowed from
        // testCaseDidFinish: XCTest raises there.)
        let atStart = HostSessionState.read()
        testCase.addTeardownBlock { [weak testCase] in
            guard let testCase else { return }
            if let issue = HostSessionState.leakIssue(started: atStart, ended: .read()) {
                testCase.record(issue)
            }
        }
        RunningTestObservation.set(currentTestName: String(describing: type(of: testCase)),
                                   testCase: testCase)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        // Suite-level failure path for violations recorded outside any test:
        // attach them to the finishing context, clearly marked, so a request
        // made between tests or by the host app still turns the run red.
        let held = RunningTestObservation.drainUnattributed()
        for var issue in held {
            issue.compactDescription = "unattributed (no test was running): \(issue.compactDescription)"
            testCase.record(issue)
        }
        RunningTestObservation.set(currentTestName: nil, testCase: nil)
    }
}

/// The host process's signed-in state, as a test can leave it behind.
///
/// Only state that outlives a test and belongs to the host's signed-in session
/// is here: the syncing email (`SyncManager.isUserLoggedIn`), the stored session
/// access token (`ServerSettings.syncingV2Token`) and the stored account id
/// (`ServerSettings.userId`, which a later suite's refresh would commit a session
/// for). Each is read through the same accessor production reads.
struct HostSessionState: Equatable {
    let syncingEmail: String?
    let accessToken: String?
    let userId: String?

    static func read() -> HostSessionState {
        HostSessionState(syncingEmail: ServerSettings.syncingEmail(),
                         accessToken: ServerSettings.syncingV2Token,
                         userId: ServerSettings.userId)
    }

    /// The issue to record on a test that ended with host session state it
    /// changed and did not put back. `nil` when the test left the host as it found it.
    static func leakIssue(started: HostSessionState, ended: HostSessionState) -> XCTIssue? {
        var left: [String] = []
        if let email = ended.syncingEmail, !email.isEmpty, email != started.syncingEmail {
            left.append("a signed-in host account (syncingEmail=\(email))")
        }
        if let token = ended.accessToken, !token.isEmpty, token != started.accessToken {
            left.append("a stored access token (syncingV2Token)")
        }
        if let id = ended.userId, !id.isEmpty, id != started.userId {
            left.append("a stored account id (userId=\(id))")
        }
        guard !left.isEmpty else { return nil }
        let description = "left \(left.joined(separator: " and ")) behind: restore it in a teardown block"
        return XCTIssue(type: .assertionFailure, compactDescription: description,
                        detailedDescription: description)
    }
}

/// Claims every request the stub stack did not — by construction that is a
/// request bound for the internet — records it, fails the running test, and
/// answers with a connection error. Requests this class declines (loopback)
/// fall through to later protocol classes or the real loader.
final class GuardURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        !NetworkDependencyGuard.isLoopback(request.url?.host)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let refused = NSError(domain: NSURLErrorDomain,
                              code: NSURLErrorNotConnectedToInternet,
                              userInfo: [NSLocalizedDescriptionKey:
                                          "NetworkDependencyGuard: test reached a real host"])
        if NetworkDependencyGuard.record(request) != nil {
            client?.urlProtocol(self, didFailWithError: refused)
        } else if NetworkDependencyGuard.isExempt(request.url?.host) {
            // Exempt host: record (done above) and answer with a canned 200,
            // so the caller sees a completed request while nothing leaves the
            // machine.
            let response = HTTPURLResponse(url: request.url ?? URL(fileURLWithPath: "/"),
                                           statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data())
            client?.urlProtocolDidFinishLoading(self)
        } else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain,
                                                                code: NSURLErrorCancelled))
        }
    }

    override func stopLoading() {}
}

/// Base class for tests that must not reach the network. Backstop only — the
/// guard already fails the offending test at request time; this catches
/// violations recorded without a running test (e.g. from app-level code during
/// test startup, attributed to "<no test running>").
class NetworkDependencyGuardTestCase: XCTestCase {
    override func setUp() {
        super.setUp()
        // No install() here: the Obj-C +load bootstrap is the sole installer,
        // so a broken bootstrap makes the controls red instead of silently
        // re-installing from a test. Drain only clears earlier violations.
        _ = NetworkDependencyGuard.drainViolations()
    }

    override func tearDown() {
        let lines = NetworkDependencyGuard.drainViolations()
        super.tearDown()
        if !lines.isEmpty {
            XCTFail("test reached the real network: \(lines.joined(separator: "; "))")
        }
    }
}
