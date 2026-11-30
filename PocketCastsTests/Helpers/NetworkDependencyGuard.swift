import Foundation
import ObjectiveC.runtime
import XCTest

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
/// Nothing here ships: the file lives in the test target only.
enum NetworkDependencyGuard {
    private static let lock = NSLock()
    /// Recorded violations, one line per request: "<test name> <URL>".
    private static var violations: [String] = []
    private static var swizzled = false
    /// When true, `record` only records — used by the control test, whose
    /// deliberate request cannot go through `XCTExpectFailure` (async context).
    private static var immediateFailureSuspended = false

    /// Suspends or resumes the immediate per-test failure for violations.
    static func suspendImmediateFailure(_ suspended: Bool) {
        lock.lock()
        defer { lock.unlock() }
        immediateFailureSuspended = suspended
    }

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
        let line = "\(RunningTestObservation.current ?? "<no test running>") \(request.url?.absoluteString ?? "<no url>")"
        lock.lock()
        let suspended = immediateFailureSuspended
        violations.append(line)
        lock.unlock()
        if !suspended {
            RunningTestObservation.failCurrentTest(reason: "test reached the real network: \(line)")
        }
        return line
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

    static func install() {
        XCTestObservationCenter.shared.addTestObserver(TestNameObserver.shared)
    }

    /// Fails the running test at once (issue recording is thread-safe), so a
    /// swallowed connection error cannot hide the network use.
    static func failCurrentTest(reason: String) {
        stateLock.lock()
        let testCase = currentTestCase
        stateLock.unlock()
        let issue = XCTIssue(type: .assertionFailure,
                             compactDescription: reason,
                             detailedDescription: reason)
        // XCTExpectFailure only absorbs issues recorded on the main thread
        // (measured: an issue recorded from the URL loading queue is attached
        // to the test but "none recorded" by the expectation scope), and the
        // test's main thread is free here because an async test awaiting its
        // request is suspended. Sync dispatch keeps the ordering — the issue
        // is recorded before the request's didFailWithError returns.
        if Thread.isMainThread {
            testCase?.record(issue)
        } else {
            DispatchQueue.main.sync { testCase?.record(issue) }
        }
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
        RunningTestObservation.set(currentTestName: String(describing: type(of: testCase)),
                                   testCase: testCase)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        RunningTestObservation.set(currentTestName: nil, testCase: nil)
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
        NetworkDependencyGuard.install()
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
