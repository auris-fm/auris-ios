import Foundation
import PocketCastsServer

/// accounts.md "After Not now": the hold stays visible and reachable.
/// While `terms_current` is false the app shows a Settings row that opens the notice,
/// the account screen opens the notice too, a held action re-offers it, a cloud turn
/// answered on the phone renders `terms_outdated`, and at most one background
/// notification is posted until the user opens the notice or agrees.
enum TermsRecovery {
    /// What a request the app holds on the phone because it already knows the account is
    /// held is reported as — the `terms_outdated` code, never `unauthorized` or generic.
    static let code = "terms_outdated"

    /// The session is held on terms: signed in and `terms_current` false. Signed out is
    /// never held (there is nothing to agree to signed out).
    static func isHeld(isSignedIn: Bool, termsCurrent: Bool) -> Bool {
        isSignedIn && !termsCurrent
    }

    /// The Settings top row is shown while the session is held.
    static func showsSettingsRow(isSignedIn: Bool, termsCurrent: Bool) -> Bool {
        isHeld(isSignedIn: isSignedIn, termsCurrent: termsCurrent)
    }

    /// The account screen offers the notice while the session is held.
    static func showsAccountRow(isSignedIn: Bool, termsCurrent: Bool) -> Bool {
        isHeld(isSignedIn: isSignedIn, termsCurrent: termsCurrent)
    }

    /// The spoken template key for a cloud turn refused because the account is held,
    /// in the app's foreground or in the background.
    static func spokenTemplateKey(appInForeground: Bool) -> String {
        appInForeground ? "cloud_error_terms_outdated" : "cloud_error_terms_outdated_background"
    }

    /// The answer a held refusal gets (accounts.md "After Not now"): in the foreground the
    /// notice opens; in the background at most one notification is posted that opens it
    /// (none with notifications off). The app state is injected so both branches are
    /// testable.
    @MainActor
    static func respondToRefusal(appIsActive: Bool,
                                 present: (() -> Void)? = nil,
                                 postNotification: (() -> Void)? = nil) {
        if appIsActive {
            (present ?? { TermsNoticePresenter.presentFromKeyWindow() })()
        } else {
            (postNotification ?? { TermsRecoveryNotifier.postIfDue() })()
        }
    }

    /// A manual sync the hold refuses brings the notice back at once, without waiting for
    /// a server answer (accounts.md "After Not now"). Both manual entry points call this:
    /// pull-to-refresh and the Profile "Refresh" button.
    @MainActor
    static func reofferIfHeld() {
        guard isHeld(isSignedIn: SyncManager.isUserLoggedIn(),
                     termsCurrent: ServerSettings.accountTermsCurrent(defaults: .standard)) else { return }
        TermsNoticePresenter.presentFromKeyWindow()
    }
}
