import XCTest
import PocketCastsAnalytics
import PocketCastsUtils

@testable import podcasts

/// The privacy policy keeps analytics Firebase-only and opt-in, and accounts.md
/// states the account screen loads no avatar from a third party. A fresh
/// install therefore must not reach `public-api.wordpress.com` (the Automattic
/// Tracks endpoint) or `gravatar.com`, neither when the launch analytics
/// adapters are registered nor when events are tracked afterward.
///
/// The test drives the real `AppDelegate.setupAnalytics()` path and then the
/// `Analytics.track` pipeline inside the shared network guard
/// (`NetworkDependencyGuard`), which claims every `URLSession` created via the
/// session factories after bundle load. Only the crash reporter's Sentry
/// ingest host is exempt: the guard answers it with a canned 200 and records
/// the request in the exemption ledger, so the test still observes the traffic
/// while nothing leaves the machine (see the guard's exemption list).
/// `URLSession.shared` predates the test bundle and is not covered — a listed
/// gap of the guard, not of this test.
final class LaunchThirdPartyNetworkPrivacyTests: XCTestCase {
    /// Hosts the app must never touch from a fresh install.
    private static let forbiddenHosts = ["public-api.wordpress.com", "gravatar.com"]

    override func setUp() {
        super.setUp()
        // Start from a clean adapter slate so this test exercises a fresh
        // install's registration path, not whatever a previous test registered.
        Analytics.unregister()
    }

    override func tearDown() {
        Analytics.unregister()
        _ = NetworkDependencyGuard.drainViolations()
        _ = NetworkDependencyGuard.drainExemptions()
        super.tearDown()
    }

    func test_launchSetupAndEventPipelineMakeNoRequestsToTracksOrGravatar() {
        let appDelegate = AppDelegate()
        appDelegate.setupAnalytics()
        XCTAssertTrue(Analytics.shared.adaptersRegistered, "setupAnalytics must register the launch adapters")

        // Drive the pipeline the way the app does at launch and on first use.
        Analytics.track(.applicationInstalled)
        Analytics.track(.applicationOpened)
        Analytics.track(.profileShown)

        // Give every launch adapter's async work a chance to hit the URL
        // loading system. The window spans the Automattic Tracks queue-send
        // timer (15 s) so a reintroduced Tracks client cannot hide behind it.
        RunLoop.main.run(until: Date().addingTimeInterval(16.5))

        let violations = NetworkDependencyGuard.drainViolations()
        XCTAssertTrue(violations.isEmpty,
                      "a fresh install must not reach the real network; saw: \(violations)")

        // Sentry crash logging is answered locally by the guard; assert it is
        // the only third-party traffic the launch pipeline produced.
        let exemptions = NetworkDependencyGuard.drainExemptions()
        let forbidden = (violations + exemptions).filter { line in
            Self.forbiddenHosts.contains { line.contains($0) }
        }
        XCTAssertTrue(forbidden.isEmpty,
                      "a fresh install must not contact \(Self.forbiddenHosts.joined(separator: " or ")); saw: \(forbidden)")
        for line in exemptions {
            XCTAssertTrue(line.lowercased().contains(".sentry.io"),
                          "unexpected exempt third-party request from the launch pipeline: \(line)")
        }
    }
}

/// Source-level pin for the removal itself. The runtime test above guards
/// behavior, but the Automattic Tracks client queues its uploads on a timer
/// that cannot be forced from a unit test, so absence is pinned here: no
/// production source may reference the removed clients, their endpoints, or
/// Gravatar. `AutomatticRemoteLogging` (crash logging to Sentry) and
/// `AutomatticEncryptedLogs` (support log upload) are deliberate survivors —
/// their own inventory items — and their bare imports are the only allowed
/// mentions.
final class RemovedThirdPartyClientSourceGuardTests: XCTestCase {
    private static let forbidden = [
        "public-api.wordpress.com", "gravatar.com", "Gravatar", "gravatarIcon",
        "AutomatticTracks", "AutomatticExperiments", "ExPlat", "ABTest",
    ]
    /// `AutomatticTracksModel.TracksUser` appears only inside the crash
    /// logging data providers (the Sentry user type); the crash reporter is a
    /// deliberate survivor of the removal.
    private static let allowedTokens = [
        "AutomatticRemoteLogging", "AutomatticEncryptedLogs", "AutomatticTracksModel.TracksUser",
    ]
    private static let scannedDirs = [
        "Modules/Sources", "podcasts", "Pocket Casts TV App",
        "Pocket Casts Watch App", "Pocket Casts App Clip",
    ]

    func test_productionSourcesNoLongerReferenceRemovedClientsOrTheirEndpoints() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        // PocketCastsTests/Tests/Privacy/<file> → repo root
        let repoRoot = try XCTUnwrap(testFile.deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path,
            "could not locate the repo root from \(#filePath)")

        var offenders: [String] = []
        let fm = FileManager.default
        for dir in Self.scannedDirs {
            let root = repoRoot + "/" + dir
            guard fm.fileExists(atPath: root) else { continue }
            let enumerator = fm.enumerator(atPath: root)
            while let relative = enumerator?.nextObject() as? String {
                guard relative.hasSuffix(".swift") || relative.hasSuffix(".m") || relative.hasSuffix(".h") else { continue }
                let path = root + "/" + relative
                guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
                for (index, line) in contents.components(separatedBy: .newlines).enumerated() where !Self.allowed(line) {
                    if let token = Self.forbidden.first(where: line.contains) {
                        offenders.append("\(dir)/\(relative):\(index + 1): \(token)")
                    }
                }
            }
        }

        XCTAssertEqual(offenders, [],
                       "production source still references a removed third-party client: \(offenders)")
    }

    /// A line is allowed when removing the deliberate survivors' tokens leaves
    /// nothing the guard forbids (a bare import, or a comment naming them).
    private static func allowed(_ line: String) -> Bool {
        var reduced = line
        for token in allowedTokens { reduced = reduced.replacingOccurrences(of: token, with: "") }
        return forbidden.allSatisfy { !reduced.contains($0) }
    }
}
