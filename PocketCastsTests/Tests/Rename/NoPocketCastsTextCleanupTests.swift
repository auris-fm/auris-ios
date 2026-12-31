import XCTest
import PocketCastsServer
@testable import podcasts

/// Guard for the "no Pocket Casts name in app text" cleanup (#core:#234).
/// Most checks read the checkout's source files directly, the same way
/// AppNameRenameTests sweeps xibs and plists: the items here live outside
/// every strings table (Info.plist entries, the Siri intent definition,
/// Swift literals) or are entry-point removals best pinned structurally.
final class NoPocketCastsTextCleanupTests: XCTestCase {
    private let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // .../Tests/Rename
        .deletingLastPathComponent() // .../Tests
        .deletingLastPathComponent() // PocketCastsTests
        .deletingLastPathComponent() // repo root

    private func read(_ relativePath: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    // MARK: - User agent (three destinations)

    /// Third parties (podcast hosts, exporters) see "Auris".
    func test_thirdPartyUserAgent_saysAuris() {
        XCTAssertEqual(ServerConstants.Values.appUserAgent, "Auris")
    }

    /// Auris's own server reads the platform from the header, so it must be
    /// `Auris/iOS/<version>`, never a bare "Auris".
    func test_aurisServerUserAgent_hasPlatformAndVersion() throws {
        let agent = ServerSyncManager().privateUserAgent()
        let pattern = "^Auris/iOS/[0-9]+(\\.[0-9]+)*$"
        XCTAssertNotNil(agent.range(of: pattern, options: .regularExpression),
                        "the Auris-server user agent must match \(pattern), got \"\(agent)\"")
    }

    /// Every request carries the Auris header: the sync delegate's is the
    /// Auris form, and the shared helper has no host branch left to give a
    /// destination the upstream name.
    func test_userAgent_isAurisForEveryHost() throws {
        let agent = ServerSyncManager().privateUserAgent()
        let pattern = "^Auris/iOS/[0-9]+(\\.[0-9]+)*$"
        XCTAssertNotNil(agent.range(of: pattern, options: .regularExpression),
                        "the agent must match \(pattern), got \(agent)")
        XCTAssertFalse(agent.contains("Pocket Casts"), "the agent still names Pocket Casts: \(agent)")
        XCTAssertEqual(ServerConstants.Values.userAgent(platform: "iOS", version: "1.0"), "Auris/iOS/1.0")

        // The request builders take no host argument any more: none of them
        // can pick an upstream header by destination.
        for path in [
            "Modules/Sources/PocketCastsServer/Public/ServerHelper.swift",
            "Modules/Sources/PocketCastsServer/Private/API Tasks/ApiBaseTask.swift",
            "Modules/Sources/PocketCastsServer/Private/TokenHelper.swift",
            "Modules/Sources/PocketCastsServer/Public/Sync/ServerSyncDelegateProtocol.swift"
        ] {
            let text = try read(path)
            XCTAssertNil(text.range(of: "userAgent(forHost"),
                         "\(path) still chooses a user agent by host")
            XCTAssertNil(text.range(of: "userAgent()"),
                         "\(path) still asks for a second header beyond privateUserAgent()")
        }
    }

    /// The Watch settings Up Next section header is shown unconditionally,
    /// so it may not carry the Plus product name.
    func test_watchSettingsPlusHeader_noPlusName() throws {
        let dict = try XCTUnwrap(NSDictionary(contentsOfFile: repoRoot.appendingPathComponent("podcasts/en.lproj/Localizable.strings").path) as? [String: String])
        let value = try XCTUnwrap(dict["watch_settings_up_next"], "the watch_settings_up_next key went missing from en.lproj")
        XCTAssertNil(value.range(of: "plus", options: .caseInsensitive),
                     "the Watch settings header still names Plus: \(value)")
        XCTAssertNil(dict["plus_features"], "the old plus_features key is still in en.lproj")

        let generated = try read("podcasts/Strings+Generated.swift")
        XCTAssertNil(generated.range(of: "\"plus_features\""), "the generated accessor still looks up plus_features")
        let settings = try read("podcasts/WatchSettingsViewController.swift")
        XCTAssertNotNil(settings.range(of: "L10n.watchSettingsUpNext"), "the Watch settings header no longer uses the renamed accessor")
    }

    // MARK: - Referral entry points (no Plus to give)

    /// The Profile navigation-bar referral button was shown whenever
    /// `areReferralsAvailableToSend` was true, which is always. Its entry
    /// point is removed.
    func test_profile_hasNoReferralSendButton() throws {
        let text = try read("podcasts/ProfileViewController.swift")
        XCTAssertNil(text.range(of: "referralsButton"),
                     "ProfileViewController still wires a referral send entry point")
    }

    /// The claim flow opened from referral deep links is the other entry
    /// point into the guest-pass UI.
    func test_mainTabBar_hasNoClaimFlowEntry() throws {
        let text = try read("podcasts/Main/MainTabBarController.swift")
        XCTAssertNil(text.range(of: "startClaimFlow"),
                     "MainTabBarController still opens the referral claim flow")
    }

    // MARK: - Links that open Pocket Casts pages

    /// About → Share with Friends shared a pocketcasts.com URL; it must
    /// share the Auris site.
    func test_shareLinkToApp_sharesAurisSite() throws {
        let text = try read("podcasts/SharingHelper.swift")
        XCTAssertTrue(text.contains("auris.fm"), "SharingHelper must share an auris.fm link")
        XCTAssertNil(text.range(of: "pocketcasts"), "SharingHelper still links pocketcasts.com")
    }

    /// The Creator Picks "learn more" row opened a Pocket Casts support
    /// page; the row is dropped.
    func test_creatorPicks_dropsLearnMoreRow() throws {
        let text = try read("podcasts/Podcasts/Podcast Page/CreatorPickModalView.swift")
        XCTAssertNil(text.range(of: "learnMoreURL|podrollLearnMore", options: .regularExpression),
                     "CreatorPickModalView still links the Pocket Casts podroll page")
    }

    /// The About screen's Automattic-family strings (the "Automattic Family",
    /// "Work With Us", "Join From Anywhere" block) are gone from every locale
    /// and from the generated accessors.
    func test_aboutScreen_noAutomatticFamilyStrings() throws {
        for lproj in try FileManager.default.subpathsOfDirectory(atPath: repoRoot.appendingPathComponent("podcasts").path)
            where lproj.hasSuffix("Localizable.strings") {
            let text = try String(contentsOf: repoRoot.appendingPathComponent("podcasts").appendingPathComponent(lproj), encoding: .utf8)
            XCTAssertNil(text.range(of: "about_a8c_family"), "\(lproj) still carries about_a8c_family")
            XCTAssertNil(text.range(of: "about_work_with_us"), "\(lproj) still carries about_work_with_us")
            XCTAssertNil(text.range(of: "about_join_from_anywhere"), "\(lproj) still carries about_join_from_anywhere")
        }
        let generated = try read("podcasts/Strings+Generated.swift")
        XCTAssertNil(generated.range(of: "aboutA8cFamily"), "Strings+Generated still exposes aboutA8cFamily")
        XCTAssertNil(generated.range(of: "aboutWorkWithUs"), "Strings+Generated still exposes aboutWorkWithUs")
        XCTAssertNil(generated.range(of: "aboutJoinFromAnywhere"), "Strings+Generated still exposes aboutJoinFromAnywhere")

        let frozen = try read("fastlane/Frozen.strings")
        for key in ["about_a8c_family", "about_work_with_us", "about_join_from_anywhere"] {
            XCTAssertNil(frozen.range(of: key), "fastlane/Frozen.strings still carries \(key)")
        }

        let viewModel = try read("podcasts/AboutViewModel.swift")
        XCTAssertNil(viewModel.range(of: "automatticFamily"), "AboutViewModel still has the Automattic Family action")
        XCTAssertNil(viewModel.range(of: "workWithUs"), "AboutViewModel still has the Work With Us action")

        let events = try read("Modules/Sources/PocketCastsAnalytics/AnalyticsEvent.swift")
        XCTAssertNil(events.range(of: "settingsAboutAutomatticFamilyTapped"), "AnalyticsEvent still declares the Automattic Family tap")
        XCTAssertNil(events.range(of: "settingsAboutWorkWithUsTapped"), "AnalyticsEvent still declares the Work With Us tap")
    }

    /// Rate Us and the App Clip's full-app link all open the Auris listing
    /// (`id6837015061` via the shared `ServerConstants.Urls.aurisAppStore`), never
    /// the upstream app's page.
    func test_storeLinks_openTheAurisListing() throws {
        let about = try read("podcasts/AboutView.swift")
        XCTAssertNotNil(about.range(of: "aboutRateUs"), "AboutView lost its Rate Us row")
        XCTAssertNotNil(about.range(of: "Urls.aurisAppStore"), "AboutView Rate Us does not open the Auris listing")
        XCTAssertNil(about.range(of: "appStoreReview"), "AboutView still uses the removed appStoreReview URL")
        XCTAssertNil(about.range(of: "414834813"), "AboutView still points at the Pocket Casts listing")

        let champion = try read("podcasts/Profile - SwiftUI/Account/ChampionView.swift")
        XCTAssertNotNil(champion.range(of: "Urls.aurisAppStore"), "Champion rate button does not open the Auris listing")
        XCTAssertNil(champion.range(of: "414834813"), "Champion rate button still points at the Pocket Casts listing")

        let clip = try read("Pocket Casts App Clip/AppClipAppDelegate.swift")
        XCTAssertNil(clip.range(of: "414834813"), "App Clip still links to the Pocket Casts listing")
        XCTAssertNotNil(clip.range(of: "aurisAppStore"), "App Clip does not use the shared Auris listing constant")
        let enumerator = FileManager.default.enumerator(at: repoRoot.appendingPathComponent("podcasts"),
                                                        includingPropertiesForKeys: nil)
        while let file = enumerator?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertNil(text.range(of: "414834813"),
                         "\(file.lastPathComponent) still names the Pocket Casts App Store listing")
        }
        let constants = try read("Modules/Sources/PocketCastsServer/Public/Sharing/Structs/ServerConstants.swift")
        XCTAssertNil(constants.range(of: "414834813"),
                     "ServerConstants still carries the Pocket Casts App Store URL")
    }

}
