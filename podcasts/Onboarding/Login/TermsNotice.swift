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
/// Until the user agrees the upload gate stays closed and signed-in requests
/// are held (the stored fact is false); agreeing clears it, "Not now" leaves it.
struct TermsNoticeModel {
    enum Outcome: Equatable {
        case accepted
        case dismissed
        case failed(String)
    }

    let client: TermsAccepting
    var freshToken: () async throws -> String = { try await AurisAccountSession.freshAccessToken() }
    /// The defaults domain the terms fact lives in: production reads the app's
    /// settings (`.standard`); a test passes its own suite so no test writes
    /// the terms fact into the test host's defaults.
    var defaults: UserDefaults = .standard

    /// Whether the notice is due: the session has not accepted the current terms.
    static func shouldPresent(defaults: UserDefaults = .standard) -> Bool {
        !ServerSettings.accountTermsCurrent(defaults: defaults)
    }

    func agree() async -> Outcome {
        do {
            // The session's access token: accepting happens while held, so
            // the request carries its own credential, and while held nothing
            // refreshes an expired token — freshAccessToken() refreshes it.
            let token = try await freshToken()
            try await client.acceptTerms(accessToken: token)
            ServerSettings.setAccountTermsCurrent(true, defaults: defaults)
            return .accepted
        } catch let error as APIError where error == .TOKEN_DEAUTH {
            return .failed(L10n.aurisTermsNoticeNoSession)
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
            return L10n.aurisTermsNoticeOutdatedAgain
        }
        return L10n.aurisTermsNoticeFailedMessage
    }
}

/// Presents the notice from whatever is on screen. One presentation at a time.
@MainActor
final class TermsNoticePresenter {
    private static var isPresenting = false
    private static var observer: NSObjectProtocol?

    /// Starts listening for the fact turning false (a refresh that reports
    /// `terms_current = false`, accounts.md "after a refresh"). Idempotent.
    /// The post names the domain written; only the app's own settings are
    /// this session's fact.
    static func observeFactChanges() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .accountTermsNotCurrent, object: UserDefaults.standard, queue: .main
        ) { _ in
            Task { @MainActor in
                presentFromKeyWindow()
            }
        }
    }

    /// Shows the notice if the session has not accepted the current terms.
    /// Safe to call at launch, when the main screen appears, and after
    /// sign-in; nothing happens while the notice is already up or the terms
    /// are current.
    static func presentIfNeeded(from presenter: UIViewController, client: TermsAccepting = AccountApiClient()) {
        guard TermsNoticeModel.shouldPresent(), !isPresenting else { return }
        guard presenter.viewIfLoaded?.window != nil else { return }
        isPresenting = true
        let model = TermsNoticeModel(client: client)
        let alert = UIAlertController(
            title: L10n.aurisTermsNoticeTitle,
            message: L10n.aurisTermsNoticeMessage,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.aurisTermsNoticeSeeChanges, style: .default) { _ in
            UIApplication.shared.open(TermsOfService.datedURL)
        })
        alert.addAction(UIAlertAction(title: L10n.aurisTermsNoticeAgree, style: .default) { _ in
            Task { @MainActor in
                let outcome = await model.agree()
                isPresenting = false
                if case .failed(let message) = outcome {
                    presentFailure(message, from: presenter)
                }
            }
        })
        alert.addAction(UIAlertAction(title: L10n.aurisTermsNoticeNotNow, style: .cancel) { _ in
            Task { @MainActor in
                _ = await model.notNow()
                isPresenting = false
            }
        })
        presenter.present(alert, animated: true)
    }

    /// Presents from the key window's top-most controller, if any.
    static func presentFromKeyWindow() {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController })
            .first else { return }
        presentIfNeeded(from: root.topMostPresentedOrSelf())
    }

    private static func presentFailure(_ message: String, from presenter: UIViewController) {
        let alert = UIAlertController(title: L10n.aurisTermsNoticeFailedTitle, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.ok, style: .default) { _ in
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
