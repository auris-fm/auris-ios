import XCTest
@testable import podcasts
@testable import PocketCastsServer

/// The launch rename: support goes to Auris, not Pocket Casts. These pin the
/// three surfaces a user can reach support through — the support/feedback
/// email, the logs email, and the online-support page — so a Pocket Casts
/// address cannot quietly come back.
final class SupportAddressTests: XCTestCase {
    func testSupportAddressIsAuris() {
        XCTAssertEqual(SupportConfig.supportAddress, "info@auris.fm")
    }

    func testOnlineSupportURLOpensAurisSupport() {
        XCTAssertEqual(ServerConstants.Urls.support, "https://auris.fm/support")
    }

    func testPlaybackErrorHelpLinksPointAtAurisSupport() {
        for url in [ServerConstants.Urls.supportPlaybackDownloadErrors,
                    ServerConstants.Urls.supportEpisodeAccessIssues,
                    ServerConstants.Urls.supportEpisodeNotFound,
                    ServerConstants.Urls.supportEpisodeServerProblem] {
            XCTAssertEqual(URL(string: url)?.host, "auris.fm", "\(url) must not be a Pocket Casts knowledge-base link")
        }
    }

    func testSupportEmailTagsAreAuris() {
        // Plus is centrally granted for everyone (accounts task 1), so "plus" is in the list.
        XCTAssertEqual(SupportConfig(type: .support).tags,
                       ["platform_ios", "app_version_\(Settings.appVersion())", "auris", "plus"])
    }
}
