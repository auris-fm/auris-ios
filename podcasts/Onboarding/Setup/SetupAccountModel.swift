import Foundation
import UIKit
import SafariServices
import PocketCastsServer

/// Step 5 — the optional account. Providers come first (Apple, then Google when a client ID is
/// configured), email second, "Continue as guest" last, with the terms line above the choices.
enum SetupSignInProvider: String, CaseIterable {
    case apple
    case google

    /// The login screen's own provider type, so a tap takes exactly the path it takes there.
    var socialProvider: SocialAuthProvider {
        switch self {
        case .apple: return .apple
        case .google: return .google
        }
    }

    static func configured(googleClientId: String?) -> [SetupSignInProvider] {
        var providers: [SetupSignInProvider] = [.apple]
        if let googleClientId, !googleClientId.isEmpty {
            providers.append(.google)
        }
        return providers
    }
}

/// The vertical order of step 5's choices; the terms line sits above all of them.
enum SetupAccountSection: CaseIterable {
    case providers
    case email
    case guest
}

struct SetupAccountModel {
    let providers: [SetupSignInProvider]
    private(set) var signedOut = false
    private(set) var stoppedPracticeClip = false

    /// What a provider tap asked for. The screen turns it into the same sign-in call the login
    /// landing screen makes, so every provider completes a real sign-in.
    enum Action: Equatable {
        case signIn(SetupSignInProvider)
        case email
        case guest
    }

    private(set) var lastAction: Action?

    init(providers: [SetupSignInProvider]) {
        self.providers = providers
    }

    /// The providers this build can really offer: Google only where a client ID is configured,
    /// because Google Sign-In raises (and crashes) with an empty one.
    static func configuredProviders(googleClientId: String) -> [SetupSignInProvider] {
        var result: [SetupSignInProvider] = [.apple]
        if !googleClientId.isEmpty {
            result.append(.google)
        }
        return result
    }

    /// Google's client ID, from the one source the login screen uses.
    static var googleClientId: String { ApiCredentials.googleSignInSecret }

    mutating func providerTapped(_ provider: SetupSignInProvider) -> Action {
        let action = Action.signIn(provider)
        lastAction = action
        return action
    }

    mutating func emailTapped() -> Action {
        let action = Action.email
        lastAction = action
        return action
    }

    var sectionOrder: [SetupAccountSection] { SetupAccountSection.allCases }

    /// Arriving on step 5 stops the practice clip before the screen is shown.
    mutating func arrive(in flow: inout SetupFlowModel) {
        stoppedPracticeClip = true
        flow.jumpTo(.account)
    }

    /// "Continue as guest" opens the player signed out; reaching the player marks setup done.
    mutating func continueAsGuest(in flow: inout SetupFlowModel) {
        signedOut = true
        lastAction = .guest
        flow.markDone()
    }
}

/// Whether the guided first try was offered, and whether setup already practiced.
struct GuidedFirstTryState {
    var offered: Bool
    var practicedDuringSetup: Bool
}

/// The guided first try: step 4 as a sheet over the player, offered once, only when voice can
/// actually work.
struct GuidedFirstTryModel {
    let state: GuidedFirstTryState
    let modelsReady: Bool
    let microphoneGranted: Bool
    let externalMicrophone: Bool

    var isOffered: Bool {
        guard !state.offered, !state.practicedDuringSetup else { return false }
        return modelsReady && microphoneGranted && externalMicrophone
    }

    /// The background notification is offered only when the models finished while the app was in
    /// the background and notification permission is already granted; without it the practice is
    /// offered the next time the app opens.
    func shouldNotify(modelsFinishedInBackground: Bool, notificationsGranted: Bool) -> Bool {
        isOffered && modelsFinishedInBackground && notificationsGranted
    }
}

/// The Terms and Privacy pages the setup terms line links to. They are the Auris pages, not the
/// inherited support articles: they go live with the accounts release.
enum SetupLegalLinks {
    static let terms = "https://auris.fm/terms"
    static let privacy = "https://auris.fm/privacy"

    static func open(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let safari = SFSafariViewController(url: url)
        let top = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }
            .first
        top?.present(safari, animated: true)
    }
}
