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

    /// About → Rate Us still opened the Pocket Casts App Store listing. No
    /// screen a user can reach may send them to the upstream app's page:
    /// the Rate Us row leaves About, and the lifetime "Plus Champion" sheet's
    /// rate button (the same listing) leaves with it.
    func test_noReachableScreen_opensPocketCastsAppStoreListing() throws {
        let about = try read("podcasts/AboutView.swift")
        XCTAssertNil(about.range(of: "aboutRateUs"), "AboutView still shows the Rate Us row")
        XCTAssertNil(about.range(of: "appStoreReview"), "AboutView still opens the review page")
        XCTAssertNil(about.range(of: "414834813"), "AboutView still points at the Pocket Casts listing")

        // No shipping source may name the Pocket Casts App Store id.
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

    /// The leftover `.listRowBackground(Color.clear)` from the deleted logo
    /// section had attached itself to the Legal section.
    func test_aboutView_hasNoStrayListRowBackground() throws {
        let text = try read("podcasts/AboutView.swift")
        XCTAssertNil(text.range(of: "\n.listRowBackground(Color.clear)"),
                     "AboutView still carries the stray top-level listRowBackground")
    }

    /// The header is the phone app's, every request it makes; the watch app
    /// is out of scope and keeps its own.
    func test_userAgentDoc_saysPhoneAppRequests() throws {
        let text = try read("Modules/Sources/PocketCastsServer/Public/Sharing/Structs/ServerConstants.swift")
        XCTAssertTrue(text.contains("every phone-app request"),
                      "the userAgent comment must say the phone app's requests")
    }

    // MARK: - Help

    private func plistValue(in text: String, key: String) throws -> String {
        let lines = text.split(separator: "\n").map(String.init)
        guard let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "<key>\(key)</key>" }),
              index + 1 < lines.count else {
            throw NSError(domain: "NoPocketCastsTextCleanup", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "key \(key) not found"])
        }
        var value = lines[index + 1].trimmingCharacters(in: .whitespaces)
        guard value.hasPrefix("<string>"), value.hasSuffix("</string>") else {
            throw NSError(domain: "NoPocketCastsTextCleanup", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "key \(key) is not a <string>"])
        }
        value.removeFirst("<string>".count)
        value.removeLast("</string>".count)
        return value
    }
}
