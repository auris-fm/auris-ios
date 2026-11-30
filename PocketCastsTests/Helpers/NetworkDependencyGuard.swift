import Foundation
import XCTest

/// A test-bundle-only guard against unit tests reaching the real network.
///
/// Stub `URLProtocol`s stay in front; this guard sits LAST in every default or
/// ephemeral session's `protocolClasses`, so it sees only requests no stub
/// claimed — exactly the requests that would have gone to the internet. It
/// records the URL and the running test's name, fails that test at teardown,
/// and answers the request with a connection error so the code under test sees
/// a plain failure rather than a hang. Loopback requests are passed through
/// untouched, because the app's local servers and fixtures use them.
///
/// Sessions that build their own `protocolClasses` bypass configuration
/// injection, so helpers that do so must run the configuration through
/// `NetworkDependencyGuard.guarded(_:)` (stub stays in front, guard appends)
/// and can assert the stub's presence with `assertStubbed(_:stub:)`.
///
/// Nothing here ships: the file lives in the test target only.
enum NetworkDependencyGuard {
    private static let lock = NSLock()
    /// Recorded violations, one line per request: "<test name> <URL>".
    private static var violations: [String] = []

    /// Appends the guard to the default-session configuration classes. Called
    /// once at bundle load (the test bundle's principal class) and again from
    /// the guard test case's `setUp`, so the unit plan enforces it whichever
    /// runner entry point ran first.
    static func install() {
        for cls in [URLSessionConfiguration.default, URLSessionConfiguration.ephemeral] {
            appendGuard(to: cls)
        }
    }

    /// A configuration with the guard appended behind whatever stubs it carries.
    static func guarded(_ configuration: URLSessionConfiguration) -> URLSessionConfiguration {
        appendGuard(to: configuration)
        return configuration
    }

    private static func appendGuard(to configuration: URLSessionConfiguration) {
        var classes = configuration.protocolClasses ?? []
        if !classes.contains(where: { $0 == GuardURLProtocol.self }) {
            classes.append(GuardURLProtocol.self)
        }
        configuration.protocolClasses = classes
    }

    /// Asserts that a configuration carries the test's own stub. Call it from
    /// the helper that builds such a session: with the stub present, the guard
    /// behind it can never see that session's handled requests.
    static func assertStubbed(_ configuration: URLSessionConfiguration,
                              stub: AnyClass,
                              file: StaticString = #filePath,
                              line: UInt = #line) {
        let classes = configuration.protocolClasses ?? []
        guard classes.contains(where: { $0 == stub }) else {
            XCTFail("session built without \(stub); a request from it would reach the real network",
                    file: file, line: line)
        }
    }

    /// True for hosts whose traffic never leaves the machine.
    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return true }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
            || host == "0.0.0.0" || host.hasSuffix(".localhost")
    }

    /// Records one request. Returns the violation line when the request was to a
    /// non-loopback host. When a test is running, the guard also fails THAT test
    /// immediately: a connection error alone is not enough, because code under
    /// test often swallows connection errors and the test still passes.
    @discardableResult
    static func record(_ request: URLRequest) -> String? {
        guard !isLoopback(request.url?.host) else { return nil }
        let line = "\(RunningTestObservation.current ?? "<no test running>") \(request.url?.absoluteString ?? "<no url>")"
        lock.lock()
        violations.append(line)
        lock.unlock()
        RunningTestObservation.failCurrentTest(reason: "test reached the real network: \(line)")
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
}

/// Installs the guard when the test bundle loads — `+load` runs before any
/// test, so every session created afterwards carries the guard. (A principal
/// class would also work, but the target has none configured; `+load` needs
/// none.)
final class NetworkDependencyGuardInstaller: NSObject {
    override static func load() {
        NetworkDependencyGuard.install()
        RunningTestObservation.install()
    }
}

/// Tracks the running test so a violation can fail THAT test, not just be
/// logged for teardown.
enum RunningTestObservation {
    private(set) static var current: String?
    private static weak var currentTestCase: XCTestCase?

    static func install() {
        XCTestObservationCenter.shared.add(TestNameObserver.shared)
    }

    /// Fails the running test at once (thread-safe issue recording), so a
    /// swallowed connection error cannot hide the network use.
    static func failCurrentTest(reason: String) {
        currentTestCase?.record(XCTIssue(typeIdentifier: .init("NetworkDependencyGuard"),
                                         compactDescription: reason,
                                         detailedDescription: reason))
    }
}

private final class TestNameObserver: NSObject, XCTestObservation {
    static let shared = TestNameObserver()

    func testCase(_ testCase: XCTestCase, didStart test: XCTest) {
        RunningTestObservation.current = "\(String(describing: type(of: testCase)))/\(test.name)"
        RunningTestObservation.currentTestCase = testCase
    }

    func testCase(_ testCase: XCTestCase, didFinish test: XCTest) {
        RunningTestObservation.current = nil
    }
}

/// Claims every request the stub stack did not — by construction that is a
/// request bound for the internet — records it, and answers with a connection
/// error. Requests this class declines (loopback) fall through to later
/// protocol classes or the real loader.
final class GuardURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        // Loopback must reach its real handler: decline it here so the chain
        // continues instead of this guard answering local traffic.
        !NetworkDependencyGuard.isLoopback(request.url?.host)
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let refused = NSError(domain: NSURLErrorDomain,
                              code: NSURLErrorNotConnectedToInternet,
                              userInfo: [NSLocalizedDescriptionKey:
                                          "NetworkDependencyGuard: test reached a real host"])
        if NetworkDependencyGuard.record(request) != nil {
            // The refusal is the observable half of the failure: a test
            // asserting on its own expectations cannot mask the network use.
            client?.urlProtocol(self, didFailWithError: refused)
        } else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain,
                                                                code: NSURLErrorCancelled))
        }
    }

    override func stopLoading() {}
}

/// Base class for tests that must not reach the network. Fails at teardown if
/// anything recorded a violation during the test, which catches requests whose
/// error the test never checked.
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
