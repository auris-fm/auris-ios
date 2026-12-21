import XCTest
@testable import podcasts

/// The Sentry user is the Auris ACCOUNT ID, and nothing else
/// (feedback-and-error-triage.md): no email, no name, and NO fallback to the
/// device identity (`CloudIdentity`) or the Pocket Casts sync ID
/// (`ServerSettings.userId`). iOS main stores no Auris account session yet, so
/// today every report carries NO Sentry user.
final class SentryUserTests: XCTestCase {
    func test_withNoAurisAccountSession_noUserIsSent() {
        let provider = CrashLoggingDataProvider()
        XCTAssertNil(provider.sentryUserId, "no Auris session, no Sentry user")
        XCTAssertNil(provider.currentUser)
    }

    func test_theAurisAccountIdIsTheOnlyUserField() {
        let provider = CrashLoggingDataProvider(aurisAccountId: { "acct_123" })
        XCTAssertEqual(provider.sentryUserId, "acct_123")
        let user = provider.currentUser
        XCTAssertEqual(user?.userID, "acct_123")
        XCTAssertNil(user?.email, "no email may reach Sentry")
        XCTAssertNil(user?.username, "no name may reach Sentry")
    }

    func test_theDeviceIdentityAndTheSyncIdNeverReachSentry() {
        // Even when a device ID exists (CloudIdentity always makes one) and a
        // sync account is signed in, a provider with no Auris session sends no user.
        _ = CloudIdentity.shared.userId
        XCTAssertNil(CrashLoggingDataProvider().currentUser)
    }
}
