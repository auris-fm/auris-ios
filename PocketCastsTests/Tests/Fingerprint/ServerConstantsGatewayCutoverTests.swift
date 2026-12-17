import Foundation
import PocketCastsServer
import XCTest

/// `ServerConstants.Urls.api()` always returns the direct Pocket Casts
/// upstream, even when a gateway is configured; the gateway configuration
/// reaches only the voice/fingerprint cloud client.
final class ServerConstantsGatewayCutoverTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var previousShared: GatewayURLProvider!

    override func setUp() {
        super.setUp()
        suiteName = "server_constants_cutover_\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        previousShared = GatewayURLProvider.shared
    }

    override func tearDown() {
        GatewayURLProvider.shared = previousShared
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// Even with a gateway configured (the staging build's default), the API
    /// base stays on Pocket Casts. RED on the pre-fix code, which collapsed
    /// onto the gateway here.
    func testApiStaysDirectEvenWhenAGatewayIsConfigured() {
        defaults.set("https://api-staging.auris.fm", forKey: GatewayURLProvider.baseURLKey)
        GatewayURLProvider.shared = GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: "https://api-staging.auris.fm")

        XCTAssertTrue(ServerConstants.Urls.api().hasPrefix("https://api.pocketcasts."),
                      "api() must be the direct Pocket Casts upstream, got \(ServerConstants.Urls.api())")
    }

    /// The other Pocket Casts hosts were always direct; they stay so.
    func testOtherHostsStayDirect() {
        defaults.set("https://api-staging.auris.fm", forKey: GatewayURLProvider.baseURLKey)
        GatewayURLProvider.shared = GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: "https://api-staging.auris.fm")

        XCTAssertTrue(ServerConstants.Urls.discover().hasPrefix("https://static.pocketcasts."))
        XCTAssertTrue(ServerConstants.Urls.discover().hasSuffix("/discover/"))
        XCTAssertTrue(ServerConstants.Urls.search.hasPrefix("https://search.pocketcasts."))
        XCTAssertTrue(ServerConstants.Urls.cache().hasPrefix("https://cache.pocketcasts.")
            || ServerConstants.Urls.cache().hasPrefix("https://podcast-api.pocketcasts."))
        XCTAssertTrue(ServerConstants.Urls.main().hasPrefix("https://refresh.pocketcasts."))
        XCTAssertTrue(ServerConstants.Urls.lists().hasPrefix("https://lists.pocketcasts."))
        XCTAssertEqual(ServerConstants.Urls.files(), "https://files.pocketcasts.com/files/")
    }

    /// The kill switch is moot for api() now, but forcing direct upstream must
    /// still leave every host untouched.
    func testKillSwitchLeavesApiDirect() {
        defaults.set("https://api-staging.auris.fm", forKey: GatewayURLProvider.baseURLKey)
        defaults.set(true, forKey: GatewayURLProvider.directUpstreamKey)
        GatewayURLProvider.shared = GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: "https://api-staging.auris.fm")

        XCTAssertTrue(ServerConstants.Urls.api().hasPrefix("https://api.pocketcasts."))
        XCTAssertFalse(GatewayURLProvider.shared.isCutoverActive())
    }
}
