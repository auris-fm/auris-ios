import XCTest

@testable import podcasts

/// An Auris build can be archived with every API credential empty — that is what
/// `make external_contributor` writes, and it is a deliberate option for a first beta.
final class EmptyCredentialsGuardTests: XCTestCase {

    // MARK: - Google sign-in availability

    /// `GIDSignIn` raises NSInvalidArgumentException when the configured client ID is empty, and an
    /// ObjC exception through the Swift continuation crashes rather than throwing. The button must
    /// not be offered when there is no client ID.
    ///
    /// Red: without the guard `.google` is always available and tapping it crashes.
    func test_googleSignInUnavailableWhenClientIdIsEmpty() {
        XCTAssertFalse(SocialLoginAvailability.isAvailable(.google, googleClientId: ""),
                       "an empty client ID must hide the Google button")
    }

    /// With a client ID present the button stays, so the guard does not remove a working sign-in.
    ///
    /// Red: a guard that hides Google unconditionally fails here.
    func test_googleSignInAvailableWhenClientIdIsSet() {
        XCTAssertTrue(SocialLoginAvailability.isAvailable(.google, googleClientId: "abc.apps.googleusercontent.com"),
                      "a configured client ID must keep the Google button")
    }

    /// The view iterates this selection, so it — not just the predicate — must drop Google when
    /// there is no client ID. Pins the list the buttons are actually built from.
    ///
    /// Red: `providers` returning `allCases` unfiltered fails here even with the predicate intact.
    func test_providerSelectionDropsGoogleWithoutAClientId() {
        let offered = SocialLoginAvailability.enabledProviders(googleClientId: "")
        XCTAssertFalse(offered.contains(.google), "the button list must not offer Google")
        XCTAssertEqual(offered, [.apple], "Apple must remain the offered provider")
    }

    /// With a client ID the selection keeps both, in the enum's order.
    ///
    /// Red: filtering Google out unconditionally fails here.
    func test_providerSelectionKeepsBothWhenConfigured() {
        XCTAssertEqual(SocialLoginAvailability.enabledProviders(googleClientId: "abc"), [.apple, .google])
    }

    /// Apple sign-in needs none of these credentials and must never be hidden by this rule.
    ///
    /// Red: applying the empty-client-ID rule to every provider hides Apple too.
    func test_appleSignInUnaffectedByGoogleCredentials() {
        XCTAssertTrue(SocialLoginAvailability.isAvailable(.apple, googleClientId: ""),
                      "Apple sign-in does not depend on the Google client ID")
    }
}
