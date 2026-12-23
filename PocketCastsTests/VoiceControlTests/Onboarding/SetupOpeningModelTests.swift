import XCTest
@testable import podcasts

/// The opening's decision logic before it starts: plays once, honours reduce motion, and
/// ships its bundled clip.
final class SetupOpeningModelTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SetupOpeningModelTests")
        defaults.removePersistentDomain(forName: "SetupOpeningModelTests")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "SetupOpeningModelTests")
        super.tearDown()
    }

    func testFreshInstallPlaysTheOpeningAndStartsAtStepOne() {
        let model = SetupOpeningModel(defaults: defaults, reduceMotion: false)
        XCTAssertTrue(model.shouldPlayVideo)
        XCTAssertEqual(model.flow.step, .headset)
    }

    func testWithReduceMotionOnTheStillLockupShowsInsteadOfTheVideo() {
        let model = SetupOpeningModel(defaults: defaults, reduceMotion: true)
        XCTAssertFalse(model.shouldPlayVideo)
    }

    func testTheOpeningBundlesItsVideoAsset() {
        let url = Bundle.main.url(forResource: "onboarding-opening", withExtension: "mp4")
        XCTAssertNotNil(url, "auris.mp4 must ship in the app bundle as onboarding-opening.mp4")
    }
}
