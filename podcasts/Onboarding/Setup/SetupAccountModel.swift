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

struct SetupAccountModel {
    let providers: [SetupSignInProvider]

    /// What a provider tap asked for. The screen turns it into the same sign-in call the login
    /// landing screen makes, so every provider completes a real sign-in. "Continue as guest"
    /// asks for no sign-in, so it has no Action: it finishes setup on its own.
    enum Action: Equatable {
        case signIn(SetupSignInProvider)
        case email
    }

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
    func providerTapped(_ provider: SetupSignInProvider) -> Action {
        Action.signIn(provider)
    }

    /// The email path, same rule.
    func emailTapped() -> Action {
        .email
    }

    /// A sign-in through step 5 came back: setup is finished, whatever the person does later with
    /// their account. One path for both the screen and the coordinator's success callback.
    static func markSetupDone(defaults: UserDefaults = .standard) {
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
    }

    /// "Continue as guest" opens the player signed out.
    func continueAsGuest(in flow: inout SetupFlowModel) {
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
    static func needsTranslationModel(languageCode: String) -> Bool {
        TranslationModel.isNeeded(languageCode: languageCode)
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
///
/// The page presents over the topmost controller, as `SignInSheetPresenter` does: the setup
/// screen is itself presented, so its own presenting controller cannot put a page over it (UIKit
/// refuses a second presentation).
struct SetupLegalLinks {
    static let terms = "https://auris.fm/terms"
    static let privacy = "https://auris.fm/privacy"

    /// The topmost controller to present over (SceneHelper.rootViewController()).
    private let topMost: () -> UIViewController?
    /// Builds the page for a URL (an SFSafariViewController in the app), injectable for tests.
    private let makePage: (URL) -> UIViewController

    init(topMost: @escaping () -> UIViewController? = { @MainActor in SceneHelper.rootViewController() },
         makePage: @escaping (URL) -> UIViewController = { SFSafariViewController(url: $0) }) {
        self.topMost = topMost
        self.makePage = makePage
    }

    /// The page for the setup screen's terms line: reads SceneHelper and presents over it.
    @MainActor
    func open(_ urlString: String) {
        guard let url = URL(string: urlString), let top = topMost() else { return }
        top.present(makePage(url), animated: true)
    }

    @MainActor
    static func open(_ urlString: String) {
        SetupLegalLinks().open(urlString)
    }
}
