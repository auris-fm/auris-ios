import XCTest
@testable import PocketCastsServer

/// A single named check that the test run left no terms fact in the app's
/// defaults (`UserDefaults.standard`).
///
/// The fact gates every signed-in request and cloud turn through the
/// production defaults (`.standard`): while it is `false` the token helper
/// holds requests and the cloud sink refuses turns. A suite that stores it
/// there and does not put it back leaks the hold into every suite that runs
/// after it — one missing restore turned into 52 failures across seven suites
/// on the whole-branch Buildkite run. Every terms suite now writes to its own
/// `UserDefaults(suiteName:)`; this class runs last (its name sorts after
/// every other test class in the bundle) and fails alone if one ever does not.
final class ZZTermsFactLeakGuardTests: XCTestCase {
    func test_theTestRunLeftNoTermsFactInTheAppsDefaults() {
        let stored = UserDefaults.standard.object(forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        XCTAssertNil(stored, "AurisAccountTermsCurrent = \(String(describing: stored)) was left in UserDefaults.standard: a suite wrote the terms fact to the app's defaults without restoring it. Use a UserDefaults(suiteName:) and pass it as the token helper's `defaults`.")
    }
}
