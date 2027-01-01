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

    /// The providers a sign-in screen shows, in the enum's own order: every provider has a
    /// button — a build without a Google client ID still shows Google, disabled with its note.
    /// This is what the agreement line names (accounts spec: the line names the methods shown).
    static var shownProviders: [SocialAuthProvider] {
        SocialAuthProvider.allCases
    }

    /// The providers this build should show, in the enum's own order. Takes the client ID so a
    /// control can drive the same selection the view uses without real credentials.
    /// The providers that can actually sign in on this build, in the enum's order — the same
    /// selection the buttons' enabled state uses. Takes the client ID so a control can drive
    /// it without real credentials.
    static func enabledProviders(googleClientId: String) -> [SocialAuthProvider] {
        SocialAuthProvider.allCases.filter { isAvailable($0, googleClientId: googleClientId) }
    }
}
