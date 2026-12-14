import XCTest
import PocketCastsServer


/// These suites drive CLOUD questions through the real service, and since #core:#151 part 4
/// (signed-out questions) a cloud question is refused for an unsigned-in process — which is
/// exactly what a headless CI test process is. Signing the process in makes the suites
/// exercise the route they were written for; the sign-out refusal itself has its own tests in
/// CloudRouteSinkTests.
extension XCTestCase {
    /// A marker email is enough: `SyncManager.isUserLoggedIn()` reads the syncing email only.
    static func signInForCloudQuestionSuites() {
        ServerSettings.setSyncingEmail(email: "voice-suites@auris.fm")
    }

    static func signOutAfterCloudQuestionSuites() {
        ServerSettings.setSyncingEmail(email: nil)
    }
}
