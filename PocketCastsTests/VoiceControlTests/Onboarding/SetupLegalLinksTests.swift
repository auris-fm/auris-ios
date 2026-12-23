import UIKit
import XCTest
@testable import podcasts

/// The Terms and Privacy links on step 5. Setup is itself presented (`LoginCoordinator.make`
/// returns a controller presented over the main tab bar), so the page must be presented from the
/// topmost controller: presenting from the window root is refused by UIKit.
///
/// Real UIKit presentation in a key window, like `SignInSheetPresenterTests`.
@MainActor
final class SetupLegalLinksTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    /// A window whose root presents the setup screen, settled so the next presentation is allowed.
    private func makePresentedSetup() async -> (root: UIViewController, setup: UIViewController) {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window

        // Setup is an already-presented screen, as it is in the app.
        let setup = UIViewController()
        let presented = expectation(description: "setup is presented over the root")
        root.present(setup, animated: false) { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 5)
        return (root, setup)
    }

    func testThePagePresentsFromTheTopmostController() async {
        let (root, setup) = await makePresentedSetup()
        XCTAssertTrue(root.presentedViewController === setup, "test premise: setup is presented over the root")

        var presentedURL: URL?
        let links = SetupLegalLinks(
            topMost: { setup },
            makePage: { url in
                presentedURL = url
                return UIViewController()
            }
        )
        links.open(SetupLegalLinks.terms)

        XCTAssertEqual(presentedURL, URL(string: "https://auris.fm/terms"))
        XCTAssertNotNil(setup.presentedViewController, "the page is presented over the setup screen")
        XCTAssertTrue(root.presentedViewController === setup,
                      "the setup screen is still the root's presented controller, not replaced")
        XCTAssertTrue(setup.presentedViewController?.presentingViewController === setup,
                      "the topmost controller is the one presenting")
    }

    func testAnUnreadableURLPresentsNothing() async {
        let (root, setup) = await makePresentedSetup()
        var built = 0
        let links = SetupLegalLinks(
            topMost: { setup },
            makePage: { _ in
                built += 1
                return UIViewController()
            }
        )
        links.open("")

        XCTAssertEqual(built, 0)
        XCTAssertNil(setup.presentedViewController)
        XCTAssertTrue(root.presentedViewController === setup)
    }
}
