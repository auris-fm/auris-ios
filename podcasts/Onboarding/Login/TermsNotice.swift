import UIKit
import PocketCastsServer
import PocketCastsUtils

/// What the updated-terms notice needs from the network: one acceptance call,
/// with the session's access token (the route is exempt from the hold).
protocol TermsAccepting {
    /// The renewed session a `200` acceptance carries, or nil on a `204`.
    func acceptTerms(accessToken: String) async throws -> AccountSession?
}

extension AccountApiClient: TermsAccepting {
    func acceptTerms(accessToken: String) async throws -> AccountSession? {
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
            // The attempt is captured BEFORE the request: the current server
            // answers with a renewed session, and its commit goes through the
            // one renewal path. A sign-out between request and answer
            // supersedes the attempt, so the commit leaves the session — and
            // the hold — untouched.
            guard let attempt = ServerSettings.beginAuthentication(explicit: false) else {
                return .failed(Self.message(for: APIError.TOKEN_DEAUTH))
            }
            if let session = try await client.acceptTerms(accessToken: token) {
                guard ServerSettings.commitAuthentication(AuthenticationResponse(session: session),
                                                          for: attempt, defaults: defaults) else {
                    ServerSettings.finishAuthentication(attempt)
                    return .failed(L10n.aurisTermsNoticeNoSession)
                }
                ServerSettings.finishAuthentication(attempt)
                return .accepted
            }
            // An older server's `204`: accepted, nothing to swap.
            ServerSettings.finishAuthentication(attempt)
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
    private static var observers: [NSObjectProtocol] = []

    /// Starts listening for the fact turning false (a refresh that reports
    /// `terms_current = false`, accounts.md "after a refresh") and for the
    /// app returning to the foreground (the notice is due again then).
    /// Idempotent. The post names the domain written; only the app's own
    /// settings are this session's fact.
    static func observeFactChanges(defaults: UserDefaults = .standard) {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: .accountTermsNotCurrent, object: defaults, queue: .main
        ) { _ in
            Task { @MainActor in
                presentFromKeyWindow(defaults: defaults)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                presentFromKeyWindow(defaults: defaults)
            }
        })
    }

    /// Shows the notice if the session has not accepted the current terms.
    /// Safe to call at launch, when the main screen appears, and after
    /// sign-in; nothing happens while the notice is already up or the terms
    /// are current.
    static func presentIfNeeded(from presenter: UIViewController, client: TermsAccepting = AccountApiClient(), defaults: UserDefaults = .standard) {
        guard TermsNoticeModel.shouldPresent(defaults: defaults), !isPresenting else { return }
        guard presenter.viewIfLoaded?.window != nil else { return }
        isPresenting = true
        // accounts.md "After Not now" (core PR 488): once the user has the notice in front of
        // them the one-shot background notification is spent — the next refusal may post one.
        TermsRecoveryNotifier.clearNotified(defaults: defaults)
        let model = TermsNoticeModel(client: client, defaults: defaults)
        let alert = UIAlertController(
            title: L10n.aurisTermsNoticeTitle,
            message: L10n.aurisTermsNoticeMessage,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.aurisTermsNoticeSeeChanges, style: .default) { _ in
            seeChanges()
        })
        alert.addAction(UIAlertAction(title: L10n.aurisTermsNoticeAgree, style: .default) { _ in
            Task { @MainActor in
                await completeAgree(model: model, defaults: defaults)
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

    /// "See changes" opens the dated Terms page. The alert is gone and
    /// nothing was accepted, so the notice is due again: the foreground
    /// observer (or any later check) presents it instead of the presenter
    /// staying locked for the rest of the session.
    static func seeChanges(openURL: (URL) -> Void = { UIApplication.shared.open($0) }) {
        isPresenting = false
        openURL(TermsOfService.datedURL)
    }

    /// The Agree action's work: accepting, then closing the busy flag and
    /// reporting a failure from whatever is on screen *now* — the controller
    /// that showed the notice may have been navigated away from during the
    /// network wait, and a failure it never shows is a dead end for a held
    /// user (terms still not current, every request held).
    static func completeAgree(model: TermsNoticeModel, defaults: UserDefaults) async {
        let outcome = await model.agree()
        isPresenting = false
        if case .failed(let message) = outcome {
            presentFailure(message, defaults: defaults)
        }
    }

    /// Presents from the key window's top-most controller, if any.
    static func presentFromKeyWindow(defaults: UserDefaults = .standard) {
        guard let top = keyWindowTop() else { return }
        presentIfNeeded(from: top, defaults: defaults)
    }

    private static func keyWindowTop() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .first?.topMostPresentedOrSelf()
    }

    private static func presentFailure(_ message: String, defaults: UserDefaults) {
        guard let presenter = keyWindowTop() else { return }
        let alert = UIAlertController(title: L10n.aurisTermsNoticeFailedTitle, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L10n.ok, style: .default) { _ in
            presentFromKeyWindow(defaults: defaults)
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
