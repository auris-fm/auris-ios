import Foundation
import PocketCastsServer
import XCTest

/// The API-family cutover is OFF on main: `ServerConstants.Urls.api()` always
/// returns the direct Pocket Casts upstream. The staging gateway answers only
/// the catalogue and static/discover routes now, so a staging build whose
/// `api()` collapsed onto it lost every legacy sync path (`user/sync/update`,
/// `user/podcast/episodes`, `up_next/sync`, `history/sync`,
/// `user/named_settings/update`) to a local 404 — signed in, behaving signed
/// out. The accounts work (PR 179) reintroduces exactly the routing its
/// `/api/v1` paths need when it merges.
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

    /// The gateway URL keeps flowing for the voice/fingerprint cloud client
    /// (`CloudConfig`) — removing the API remap must not break that seam.
    func testConfiguredGatewayStillReachesCloudConfig() {
        defaults.set("https://api-staging.auris.fm", forKey: GatewayURLProvider.baseURLKey)
        GatewayURLProvider.shared = GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: "")

        XCTAssertTrue(GatewayURLProvider.shared.isCutoverActive())
        XCTAssertEqual(GatewayURLProvider.shared.configuredGatewayURL(), "https://api-staging.auris.fm")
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
