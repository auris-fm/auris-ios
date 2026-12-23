import UIKit
import PocketCastsServer
import PocketCastsUtils

/// What the updated-terms notice needs from the network: one acceptance call,
/// with the session's access token (the route is exempt from the hold).
protocol TermsAccepting {
    func acceptTerms(accessToken: String) async throws
}

extension AccountApiClient: TermsAccepting {
    func acceptTerms(accessToken: String) async throws {
        try await acceptTerms(accessToken: Optional(accessToken))
    }
}

/// accounts.md "Terms acceptance" — the updated-terms notice. Shown when the
/// session says `terms_current = false`: what changed, the dated Terms link,
/// "Agree to updated Terms" (POST /api/v1/account/terms) and "Not now".
/// Until the user agrees the upload gate stays closed (the stored fact is
/// false); agreeing clears it, "Not now" leaves it.
struct TermsNoticeModel {
    enum Outcome: Equatable {
        case accepted
        case dismissed
        case failed(String)
    }

    let client: TermsAccepting

    /// Whether the notice is due: the session has not accepted the current terms.
    static func shouldPresent() -> Bool {
        !ServerSettings.accountTermsCurrent
    }

    func agree() async -> Outcome {
        do {
            // The session's access token: accepting happens while held, so
            // the request carries its own credential.
            guard let token = ServerSettings.syncingV2Token, !token.isEmpty else {
                return .failed("Please sign in again to accept the updated Terms.")
            }
            try await client.acceptTerms(accessToken: token)
            ServerSettings.accountTermsCurrent = true
            return .accepted
        } catch {
            return .failed(Self.message(for: error))
        }
    }

    func notNow() async -> Outcome {
        // Records nothing (accounts.md): the hold stays until a later acceptance.
        .dismissed
    }

    private static func message(for error: Error) -> String {
        if case AccountAPIError.api(409, _) = error {
            return "The Terms have been updated again. Please reopen the app to review the latest version."
        }
        return "Could not record your agreement. Please try again."
    }
}

/// Presents the notice from whatever is on screen. One presentation at a time.
@MainActor
final class TermsNoticePresenter {
    private static var isPresenting = false

    /// Shows the notice if the session has not accepted the current terms.
    /// Safe to call at launch and again after sign-in; nothing happens while
    /// the notice is already up or the terms are current.
    static func presentIfNeeded(from presenter: UIViewController, client: TermsAccepting = AccountApiClient()) {
        guard TermsNoticeModel.shouldPresent(), !isPresenting else { return }
        guard presenter.viewIfLoaded?.window != nil else { return }
        isPresenting = true
        let model = TermsNoticeModel(client: client)
        let alert = UIAlertController(
            title: "Updated Terms of Service",
            message: "We updated our Terms of Service. Please review what changed and agree to continue using Auris.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "See what changed", style: .default) { _ in
            UIApplication.shared.open(TermsOfService.datedURL)
        })
        alert.addAction(UIAlertAction(title: "Agree to updated Terms", style: .default) { _ in
            Task { @MainActor in
                let outcome = await model.agree()
                isPresenting = false
                if case .failed(let message) = outcome {
                    presentFailure(message, from: presenter)
                }
            }
        })
        alert.addAction(UIAlertAction(title: "Not now", style: .cancel) { _ in
            Task { @MainActor in
                _ = await model.notNow()
                isPresenting = false
            }
        })
        presenter.present(alert, animated: true)
    }

    private static func presentFailure(_ message: String, from presenter: UIViewController) {
        let alert = UIAlertController(title: "Could not agree to the Terms", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            presentIfNeeded(from: presenter)
        })
        presenter.present(alert, animated: true)
    }
}

extension UIViewController {
    /// The controller a modal can be presented from: whatever is already on
    /// top, or self.
    func topMostPresentedOrSelf() -> UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
