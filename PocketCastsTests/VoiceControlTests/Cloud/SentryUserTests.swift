import XCTest
@testable import podcasts

/// The Sentry user is the Auris user ID, and nothing else (feedback-and-error-triage.md):
/// attached only while signed in to Auris, carrying no email and no name.
/// `ServerSettings.userId` is the Pocket Casts SYNC account ID, never sent to Sentry.
final class SentryUserTests: XCTestCase {
    func test_aSignedInUser_carriesOnlyTheAurisUserId() {
        let user = CrashLoggingDataProvider.sentryUserParts(signedIn: true, aurisUserId: "user_abc")
        XCTAssertEqual(user?.id, "user_abc")
        XCTAssertNil(user?.email, "no email may reach Sentry")
        XCTAssertNil(user?.username, "no name may reach Sentry")
    }

    func test_aSignedOutUser_carriesNoUserAtAll() {
        let user = CrashLoggingDataProvider.sentryUserParts(signedIn: false, aurisUserId: "user_abc")
        XCTAssertNil(user, "a signed-out report carries no Sentry user")
    }
}
