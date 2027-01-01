import Foundation
import PocketCastsServer

/// Which social sign-in buttons a build can actually offer.
///
/// `GIDSignIn` raises `NSInvalidArgumentException` when its configured client ID is empty, and an
/// Objective-C exception crossing the Swift continuation in `GoogleSocialLogin` crashes rather than
/// throwing. A build archived with empty credentials must never reach that tap: its Google button
/// is disabled with a note instead — on every sign-in screen, not hidden, which would read as if
/// the app dropped Google sign-in.
enum SocialLoginAvailability {

    /// What the sign-in screen shows for one provider in this build.
    struct ButtonDisplay: Equatable {
        let isEnabled: Bool
        /// Why the button is disabled — shown beside it. Nil when enabled.
        let unavailableMessage: String?
    }

    /// Apple's button needs no credentials; the Google button stays visible but
    /// disabled with its reason when no client ID is configured — a hidden
    /// button reads as if the app dropped Google sign-in entirely.
    static func googleButtonDisplay(googleClientId: String) -> ButtonDisplay {
        isAvailable(.google, googleClientId: googleClientId)
            ? ButtonDisplay(isEnabled: true, unavailableMessage: nil)
            : ButtonDisplay(isEnabled: false, unavailableMessage: L10n.aurisSigninGoogleUnavailable)
    }

    static func isAvailable(_ provider: SocialAuthProvider, googleClientId: String) -> Bool {
        switch provider {
        case .apple:
            return true
        case .google:
            return !googleClientId.isEmpty
        }
    }

    /// The providers this build should show, in the enum's own order. Takes the client ID so a
    /// control can drive the same selection the view uses without real credentials.
    static func providers(googleClientId: String) -> [SocialAuthProvider] {
        SocialAuthProvider.allCases.filter { isAvailable($0, googleClientId: googleClientId) }
    }

    static var availableProviders: [SocialAuthProvider] {
        providers(googleClientId: ApiCredentials.googleSignInSecret)
    }
}
