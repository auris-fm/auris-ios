import Foundation
import PocketCastsServer

/// accounts.md "Sign-in": the agreement line shown directly above the sign-in
/// choices, on every path that reaches them. It names the methods shown on that
/// screen (every social button the screen changes, plus email, which is always
/// offered) — a disabled but visible Google button is still named — and carries
/// a Privacy Policy link beside it. Opening a link is not agreeing: nothing here
/// records anything.
enum SignInAgreement {
    /// The line for the given social providers (in the order the buttons appear).
    static func text(
        for providers: [SocialAuthProvider] = SocialLoginAvailability.shownProviders,
        termsURL: String = ServerConstants.Urls.termsOfUse,
        privacyURL: String = ServerConstants.Urls.privacyPolicy
    ) -> AttributedString {
        let hasApple = providers.contains(.apple)
        let hasGoogle = providers.contains(.google)
        let sentence: String
        switch (hasApple, hasGoogle) {
        case (true, true):
            sentence = L10n.aurisSigninAgreementAppleGoogleEmail(termsURL)
        case (true, false):
            sentence = L10n.aurisSigninAgreementAppleEmail(termsURL)
        case (false, true):
            sentence = L10n.aurisSigninAgreementGoogleEmail(termsURL)
        case (false, false):
            sentence = L10n.aurisSigninAgreementEmail(termsURL)
        }
        let markdown = sentence + " " + L10n.aurisSigninAgreementPrivacy(privacyURL)
        var attributed = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        attributed.runs.forEach { run in
            if run.link != nil {
                attributed[run.range].underlineStyle = .single
            }
        }
        return attributed
    }
}
