import XCTest
import PocketCastsServer
@testable import podcasts

/// accounts.md "Sign-in": directly above the sign-in choices, on every path that
/// reaches them, the agreement line names only the methods shown (the social
/// buttons this build offers, plus email) and links the Terms of Service and the
/// Privacy Policy beside it. Opening a link is not agreeing.
final class SignInAgreementTests: XCTestCase {
    private func links(in text: AttributedString) -> [(text: String, url: String)] {
        text.runs.compactMap { run in
            guard let link = run.link else { return nil }
            return (String(text[run.range].characters), link.absoluteString)
        }
    }

    func test_allMethodsShown_namesAppleGoogleAndEmail_withBothLinks() {
        let text = SignInAgreement.text(for: [.apple, .google])
        XCTAssertEqual(
            String(text.characters),
            "You must be 18 or older to sign in. If you're new, continuing with Apple, Google or email creates an account and means you agree to the Terms of Service. Privacy Policy"
        )
        XCTAssertEqual(links(in: text).map(\.text), ["Terms of Service", "Privacy Policy"])
        XCTAssertEqual(
            links(in: text).map(\.url),
            [ServerConstants.Urls.termsOfUse, ServerConstants.Urls.privacyPolicy]
        )
    }

    /// The line names the methods shown, not only the ones that can sign in: a disabled but
    /// visible Google button is still named (accounts spec, core 478).
    func test_disabledButShownGoogleIsStillNamed() {
        let shown = SocialLoginAvailability.shownProviders
        XCTAssertEqual(shown, [.apple, .google], "both buttons are shown on a build without a client ID")
        let plain = String(SignInAgreement.text(for: shown).characters)
        XCTAssertTrue(plain.contains("continuing with Apple, Google or email creates an account"), plain)
    }

    func test_withoutGoogle_theLineNamesOnlyAppleAndEmail() {
        let text = SignInAgreement.text(for: [.apple])
        let plain = String(text.characters)
        XCTAssertTrue(plain.contains("continuing with Apple or email creates an account"), plain)
        XCTAssertFalse(plain.contains("Google"), "a method this build does not show is not named")
    }

    func test_googleOnly_namesGoogleAndEmail() {
        let text = SignInAgreement.text(for: [.google])
        let plain = String(text.characters)
        XCTAssertTrue(plain.contains("continuing with Google or email creates an account"), plain)
        XCTAssertFalse(plain.contains("Apple"), "a method this build does not show is not named")
    }

    func test_emailOnly_namesOnlyEmail() {
        let text = SignInAgreement.text(for: [])
        let plain = String(text.characters)
        XCTAssertTrue(plain.contains("continuing with email creates an account"), plain)
        XCTAssertFalse(plain.contains("Apple") || plain.contains("Google"), plain)
    }

    func test_linksComeFromTheAppsLegalConstants() {
        let text = SignInAgreement.text(for: [.apple, .google])
        let urls = links(in: text).map(\.url)
        XCTAssertEqual(urls.first, ServerConstants.Urls.termsOfUse, "the Terms link is the app's one Terms URL")
        XCTAssertEqual(urls.last, ServerConstants.Urls.privacyPolicy, "the Privacy link is the app's one Privacy URL")
    }
}
