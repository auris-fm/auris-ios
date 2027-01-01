import XCTest

@testable import podcasts
@testable import PocketCastsServer

/// The Google button's disabled state in a build without a Google client ID:
/// the button stays visible but can't be tapped, and the agreement line still
/// leaves Google out.
final class GoogleSignInAvailabilityTests: XCTestCase {
    /// Red: with no client ID the button must be offered-but-disabled with the
    /// reason, not hidden — a hidden button looks like Auris dropped Google.
    func test_googleButtonIsOfferedButDisabledWithoutAClientID() {
        let display = SocialLoginAvailability.googleButtonDisplay(googleClientId: "")
        XCTAssertFalse(display.isEnabled)
        XCTAssertEqual(
            display.unavailableMessage,
            L10n.aurisSigninGoogleUnavailable,
            "the disabled button must say why, in the user's language"
        )
    }

    /// A configured build enables the button and needs no excuse.
    func test_googleButtonIsEnabledWithAClientID() {
        let display = SocialLoginAvailability.googleButtonDisplay(googleClientId: "client-id")
        XCTAssertTrue(display.isEnabled)
        XCTAssertNil(display.unavailableMessage)
    }

    /// Red: the agreement line must keep leaving Google out of the age/terms
    /// sentence on a build whose Google button is disabled-but-visible.
    func test_agreementLineLeavesGoogleOutWhenUnavailable() {
        let providers = SocialLoginAvailability.providers(googleClientId: "")
        XCTAssertEqual(providers, [.apple], "the disabled Google button is not a sign-in choice the line should name")
    }
}
