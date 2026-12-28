import XCTest
@testable import PocketCastsServer

/// accounts.md "Legal links": Settings → Legal links `https://auris.fm/terms`
/// and `https://auris.fm/privacy`, signed in or not. The exact URLs are
/// pinned — which is what keeps any Pocket Casts link out — so a change is
/// a reviewable two-line change.
final class AurisLegalLinksTests: XCTestCase {
    func test_termsOfUse_isTheAurisTermsPage() {
        XCTAssertEqual(ServerConstants.Urls.termsOfUse, "https://auris.fm/terms")
    }

    func test_privacyPolicy_isTheAurisPrivacyPage() {
        XCTAssertEqual(ServerConstants.Urls.privacyPolicy, "https://auris.fm/privacy")
    }

}
