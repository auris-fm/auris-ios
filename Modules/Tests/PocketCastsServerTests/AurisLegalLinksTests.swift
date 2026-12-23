import XCTest
@testable import PocketCastsServer

/// accounts.md "Legal links": Settings → Legal links `https://auris.fm/terms`
/// and `https://auris.fm/privacy`, signed in or not, and NO link points at
/// Pocket Casts' terms or privacy pages. The exact URLs are pinned so any
/// change to them is a reviewable two-line change.
final class AurisLegalLinksTests: XCTestCase {
    func test_termsOfUse_isTheAurisTermsPage() {
        XCTAssertEqual(ServerConstants.Urls.termsOfUse, "https://auris.fm/terms")
    }

    func test_privacyPolicy_isTheAurisPrivacyPage() {
        XCTAssertEqual(ServerConstants.Urls.privacyPolicy, "https://auris.fm/privacy")
    }

    func test_noLegalLink_pointsAtPocketCasts() {
        for url in [ServerConstants.Urls.termsOfUse, ServerConstants.Urls.privacyPolicy] {
            XCTAssertFalse(
                url.lowercased().contains("pocketcasts.com"),
                "\(url) must not point at Pocket Casts"
            )
        }
    }
}
