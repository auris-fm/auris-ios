import XCTest

@testable import PocketCastsDataModel
@testable import PocketCastsServer
@testable import podcasts
import PocketCastsUtils

/// Plus is granted to everyone, so no screen may present a paywall. These tests
/// walk the places that used to open one — the upsell call sites, the paywall
/// route, and the plus features the app used to gate — and assert that nothing
/// presents a subscription screen.
@MainActor
final class PlusPaywallRoutingTests: XCTestCase {
    private var presenter: UIViewController!
    private var window: UIWindow!

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionPaid)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionTier)

        presenter = UIViewController()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = presenter
        window.makeKeyAndVisible()
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        presenter = nil
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionPaid)
        UserDefaults.standard.removeObject(forKey: ServerConstants.UserDefaults.subscriptionTier)
        super.tearDown()
    }

    /// The one place every upsell call site goes through.
    func testShowingAnUpsellPresentsNothing() {
        NavigationManager.shared.showUpsellView(from: presenter, source: .files)
        NavigationManager.shared.showUpsellView(from: presenter, source: .folders)
        NavigationManager.shared.showUpsellView(from: presenter, source: .generatedTranscripts)

        XCTAssertNil(presenter.presentedViewController, "Plus is granted to everyone: no paywall may be presented")
    }

    /// The same route, reached by its navigation key (deep links and older call sites).
    func testSubscriptionRequiredRoutePresentsNothing() {
        NavigationManager.shared.navigateTo(NavigationManager.subscriptionRequiredPageKey,
                                            data: [NavigationManager.subscriptionUpgradeVCKey: presenter, "source": PlusUpgradeViewSource.files])
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertNil(presenter.presentedViewController, "the paywall route must be inert now that Plus is granted")
    }
}
