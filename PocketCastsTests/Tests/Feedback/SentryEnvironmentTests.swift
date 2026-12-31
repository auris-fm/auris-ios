import XCTest
@testable import podcasts

/// The Sentry environment a build reports (feedback-and-error-triage.md, "What the apps
/// send"): the triage gate lists `environment:production` only, so store, TestFlight and App
/// Store builds must say `production` — no longer `appStore` — staging builds `staging`, and
/// debug builds `development`.
final class SentryEnvironmentTests: XCTestCase {
    func testStoreBuildReportsProduction() {
        XCTAssertEqual(CrashLoggingDataProvider.sentryEnvironment(staging: false, debug: false), "production",
                       "store, TestFlight and App Store builds report production")
    }

    func testStagingBuildReportsStaging() {
        // The staging configuration defines DEBUG too; staging wins.
        XCTAssertEqual(CrashLoggingDataProvider.sentryEnvironment(staging: true, debug: true), "staging")
    }

    func testDebugBuildReportsDevelopment() {
        XCTAssertEqual(CrashLoggingDataProvider.sentryEnvironment(staging: false, debug: true), "development")
    }

    /// The app-compiled value: this test host is the staging (Debug) configuration.
    func testThisBuildReportsItsOwnConfiguration() {
        XCTAssertEqual(CrashLoggingDataProvider().buildType, "staging")
    }
}
