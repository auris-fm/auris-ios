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

    /// A provider tap only hands the sign-in off. Setup is finished when the sign-in actually
    /// succeeds: a sheet the person cancels must leave them on step 5, not past it.
    mutating func providerTapped(_ provider: SetupSignInProvider) -> Action {
        let action = Action.signIn(provider)
        lastAction = action
        return action
    }

    /// The email path, same rule.
    mutating func emailTapped() -> Action {
        let action = Action.email
        lastAction = action
        return action
    }

    /// A sign-in through step 5 came back: the flow is finished, whatever the person does later
    /// with their account.
    mutating func signInSucceeded(in flow: inout SetupFlowModel) {
        flow.markDone()
    }

    var sectionOrder: [SetupAccountSection] { SetupAccountSection.allCases }

    /// Arriving on step 5 stops the practice clip before the screen is shown.
    mutating func arrive(in flow: inout SetupFlowModel) {
        stoppedPracticeClip = true
        flow.jumpTo(.account)
    }

    /// "Continue as guest" opens the player signed out.
    mutating func continueAsGuest(in flow: inout SetupFlowModel) {
        signedOut = true
        lastAction = .guest
        flow.markDone()
    }

    /// Apple or Google: the sign-in is handed off, and the flow is finished the moment the person
    /// leaves step 5 this way. Signing in later is not required to finish setup, so setup is done
    /// either way — otherwise a later sign-out would drop them back on step 5.
    mutating func providerChosen(_ provider: SetupSignInProvider, in flow: inout SetupFlowModel) {
        lastAction = .signIn(provider)
        flow.markDone()
    }

    /// The email path, same rule.
    mutating func emailChosen(in flow: inout SetupFlowModel) {
        lastAction = .email
        flow.markDone()
    }
}

/// What the guided first try is allowed to offer, and what it needs to know to decide.
///
/// It exists for the person who left setup without practising — "Practice later", no external
/// microphone, a denied permission — and is offered over whatever is on screen once voice can work.
/// It does not need an episode: the sheet carries its own clip, so it never touches what the person
/// was listening to. Once only: being turned down is an answer, and turning voice on later in
/// Settings offers it again.
struct GuidedFirstTryState {
    /// Setup ended without practice on this install, recorded when setup finished. An upgrade that
    /// never ran setup fails this, which is what keeps it away from existing listeners.
    var setupEndedWithoutPractice: Bool
    /// Voice is switched on.
    var voiceEnabled: Bool
    /// Everything voice needs is on disk. On a zh/ja/ko/yue phone that includes the translation
    /// model, which those voice sessions translate through.
    var modelsReady: Bool
    /// Something to speak into.
    var microphoneGranted: Bool
    /// A headset or external microphone is connected, as the spec requires.
    var externalMicrophoneConnected: Bool
    /// Already offered once and dismissed here.
    var offered: Bool
}

struct GuidedFirstTryModel {
    let state: GuidedFirstTryState

    var isOffered: Bool {
        state.setupEndedWithoutPractice
            && state.voiceEnabled
            && state.modelsReady
            && state.microphoneGranted
            && state.externalMicrophoneConnected
            && !state.offered
    }
}

/// "The models are ready" means different things by phone language: a phone whose voice sessions
/// translate (Chinese, Japanese, Korean, Cantonese) needs the translation model too, because
/// without it the session has nothing to translate through.
enum SetupVoiceReadiness {
    static let translatingLanguages: Set<String> = ["zh", "ja", "ko", "yue"]

    static func needsTranslationModel(languageCode: String) -> Bool {
        translatingLanguages.contains(languageCode)
    }

    /// `translationInstalled` is only consulted where it is needed, so a phone that never
    /// translates is never held back by a model it will not use.
    static func modelsReady(asrInstalled: Bool, translationInstalled: Bool, languageCode: String) -> Bool {
        guard asrInstalled else { return false }
        guard needsTranslationModel(languageCode: languageCode) else { return true }
        return translationInstalled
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
