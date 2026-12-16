import XCTest

@testable import PocketCastsDataModel
@testable import PocketCastsServer
@testable import podcasts
import PocketCastsUtils

/// Plus is granted to everyone, so no screen may present a paywall. These tests
/// walk the places that used to open one — the files settings, the file upload
/// row, and the plus features the app used to gate — and assert that nothing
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

    /// The files settings screen: it no longer offers anything that needs the
    /// Pocket Casts files path, so no locked-information card can be reached.
    func testFilesSettingsOffersNoPlusCard() throws {
        let settings = UploadedSettingsViewController()
        settings.loadViewIfNeeded()

        let sections = try Self.sectionCount(of: settings)
        XCTAssertEqual(sections, 4, "the locked-information section is never built while the cloud files path is off")

        let plusSections = (0..<sections).filter { section in
            Self.titles(of: settings, section: section).contains { $0?.localizedLowercase.contains("plus") == true }
        }
        XCTAssertTrue(plusSections.isEmpty, "no section announces Plus features on a screen that only shows what works")
    }

    /// The rows of the files settings screen are the ones that work without the
    /// Pocket Casts path; the cloud-only rows are not built at all.
    private static func sectionCount(of settings: UploadedSettingsViewController) throws -> Int {
        let table = try XCTUnwrap(settings.value(forKey: "settingsTable") as? UITableView)
        return settings.numberOfSections(in: table)
    }

    private static func titles(of settings: UploadedSettingsViewController, section: Int) -> [String?] {
        guard let table = settings.value(forKey: "settingsTable") as? UITableView,
              let view = settings.tableView(table, viewForHeaderInSection: section) as? SettingsTableHeader else {
            return []
        }
        return (view.subviews.compactMap { ($0 as? UILabel)?.text })
    }

    /// The file upload row: it is not offered, so it never opens a pitch.
    func testUploadRowDoesNotPresentAPaywall() {
        let controller = UploadedViewController()
        controller.loadViewIfNeeded()

        controller.showUpgradeRequired()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        XCTAssertNil(controller.presentedViewController, "an unavailable upload must not open a Plus pitch")
    }
}
