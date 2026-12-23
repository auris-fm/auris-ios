import Foundation
import PocketCastsServer
import XCTest

final class GatewayURLProviderTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "gateway_url_\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func provider(buildDefault: String = "") -> GatewayURLProvider {
        GatewayURLProvider(defaults: defaults, buildDefaultGatewayURL: buildDefault)
    }

    func testDefaultsToDirectUpstreamWhenGatewayURLEmpty() {
        let gateway = provider(buildDefault: "")
        XCTAssertFalse(gateway.isCutoverActive())
    }

    /// The gateway configuration keeps flowing for the voice/fingerprint cloud
    /// client (`CloudConfig`); the API remap itself is gone from
    /// `ServerConstants.Urls.api()`, which is pinned in
    /// `ServerConstantsGatewayCutoverTests`.
    func testUsesBuildTimeGatewayDefaultWhenCutoverActive() {
        let gateway = provider(buildDefault: "https://gateway.staging.example.com")
        XCTAssertTrue(gateway.isCutoverActive())
        XCTAssertEqual(gateway.configuredGatewayURL(), "https://gateway.staging.example.com")
    }

    func testUserDefaultsOverrideWinsOverBuildDefault() {
        defaults.set("https://override.example.com", forKey: GatewayURLProvider.baseURLKey)
        let gateway = provider(buildDefault: "https://gateway.staging.example.com")
        XCTAssertEqual(gateway.configuredGatewayURL(), "https://override.example.com")
        XCTAssertTrue(gateway.isCutoverActive())
    }

    func testExplicitEmptyOverrideDisablesCutover() {
        defaults.set("", forKey: GatewayURLProvider.baseURLKey)
        let gateway = provider(buildDefault: "https://gateway.staging.example.com")
        XCTAssertFalse(gateway.isCutoverActive())
    }

    func testKillSwitchDisablesCutover() {
        defaults.set("https://gateway.staging.example.com", forKey: GatewayURLProvider.baseURLKey)
        defaults.set(true, forKey: GatewayURLProvider.directUpstreamKey)
        let gateway = provider(buildDefault: "https://gateway.staging.example.com")
        XCTAssertTrue(gateway.isDirectUpstreamForced())
        XCTAssertFalse(gateway.isCutoverActive())
    }

    func testKillSwitchWithEmptyGatewayStaysDirect() {
        defaults.set(true, forKey: GatewayURLProvider.directUpstreamKey)
        let gateway = provider(buildDefault: "")
        XCTAssertFalse(gateway.isCutoverActive())
    }
}
