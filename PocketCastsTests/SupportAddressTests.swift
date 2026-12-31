import XCTest
@testable import podcasts
@testable import PocketCastsServer

/// The launch rename: support goes to Auris, not Pocket Casts. These pin the
/// online-support page and the playback-error help links so a Pocket Casts
/// address cannot quietly come back. The app has no support email or logs
/// email of its own: a feedback report is the only way logs leave the device.
final class SupportAddressTests: XCTestCase {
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
}
