import XCTest
@testable import podcasts

/// How the onboarding (the four setup steps) and the login landing are presented.
///
/// The setup steps are a phone-shaped flow the design draws full screen: on iPad they must not
/// collapse into a centered form sheet, which clips step 4's "Continue as guest" at the bottom.
/// The login landing keeps its iPad form sheet.
final class SetupPresentationStyleTests: XCTestCase {
    private let ipadTraits = UITraitCollection(traitsFrom: [
        UITraitCollection(horizontalSizeClass: .regular),
        UITraitCollection(verticalSizeClass: .regular),
    ])

    private let phoneTraits = UITraitCollection(traitsFrom: [
        UITraitCollection(horizontalSizeClass: .compact),
        UITraitCollection(verticalSizeClass: .regular),
    ])

    func testOnboardingIsFullScreenOnIpad() {
        XCTAssertEqual(LoginCoordinator.presentationStyle(isOnboarding: true, traitCollection: ipadTraits), .fullScreen)
    }

    func testOnboardingIsFullScreenOnPhone() {
        XCTAssertEqual(LoginCoordinator.presentationStyle(isOnboarding: true, traitCollection: phoneTraits), .fullScreen)
    }

    func testMakePresentsOnboardingFullScreenOnIpad() {
        // Guards the call site: make must apply the helper's choice to the presented controller,
        // so nothing breaks if the wiring drifts.
        let controller = LoginCoordinator.make(isOnboarding: true, traitCollection: ipadTraits)
        XCTAssertEqual(controller.modalPresentationStyle, .fullScreen)
    }

    func testMakeKeepsLoginLandingFormSheetOnIpad() {
        let controller = LoginCoordinator.make(isOnboarding: false, traitCollection: ipadTraits)
        XCTAssertEqual(controller.modalPresentationStyle, .formSheet)
    }

    func testLoginLandingKeepsItsIpadFormSheet() {
        XCTAssertEqual(LoginCoordinator.presentationStyle(isOnboarding: false, traitCollection: ipadTraits), .formSheet)
    }

    func testLoginLandingIsFullScreenOnPhone() {
        XCTAssertEqual(LoginCoordinator.presentationStyle(isOnboarding: false, traitCollection: phoneTraits), .fullScreen)
    }
}
