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

    /// The agreement line names the methods shown: a disabled-but-visible Google button is
    /// still named (accounts spec, core 478).
    func test_agreementLineNamesGoogleWhenShownEvenDisabled() {
        XCTAssertEqual(SocialLoginAvailability.shownProviders, [.apple, .google])
        let plain = String(SignInAgreement.text().characters)
        XCTAssertTrue(plain.contains("continuing with Apple, Google or email creates an account"), plain)
    }
}
