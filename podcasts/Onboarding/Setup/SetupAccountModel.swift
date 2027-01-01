import Foundation
import PocketCastsServer

/// Step 4 — the optional account. Providers come first (Apple, then Google — always shown,
/// disabled with its note when no client ID is configured), email second, "Continue as guest"
/// last, with the agreement line above the choices.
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

    /// Whether this build's button is enabled. Apple always is; Google follows the one rule in
    /// `SocialLoginAvailability` — the same rule that disables the login landing screen's button.
    func isEnabled(googleClientId: String) -> Bool {
        SocialLoginAvailability.isAvailable(socialProvider, googleClientId: googleClientId)
    }

    /// The disabled button's reason, mirroring the login landing screen. Nil when the button is
    /// enabled, and always nil for Apple — only Google has an unavailable state.
    func unavailableMessage(googleClientId: String) -> String? {
        guard self == .google else { return nil }
        return SocialLoginAvailability.googleButtonDisplay(googleClientId: googleClientId).unavailableMessage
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

    /// The providers step 4 shows: both buttons always, since a build without a Google client ID
    /// disables its Google button (with the note) rather than hiding it, like the login screen.
    static var configuredProviders: [SetupSignInProvider] { SetupSignInProvider.allCases }

    /// Google's client ID, from the one source the login screen uses.
    static var googleClientId: String { ApiCredentials.googleSignInSecret }

    /// A provider tap only hands the sign-in off. Setup is finished when the sign-in actually
    /// succeeds: a sheet the person cancels must leave them on step 4, not past it.
    func providerTapped(_ provider: SetupSignInProvider) -> Action {
        Action.signIn(provider)
    }

    /// The email path, same rule.
    func emailTapped() -> Action {
        .email
    }

    /// A sign-in through step 4 came back: setup is finished, whatever the person does later with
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
/// It exists for the install that ran setup: once voice can work, the next playback start while
/// the player is on screen — with at least a minute of episode left — shows it. Once only:
/// finished or dismissed is an answer, and it never comes back.
struct GuidedFirstTryState {
    /// Setup ran on this install, recorded when setup finished. An upgrade that never ran setup
    /// fails this, which is what keeps the sheet away from existing listeners.
    var setupFinished: Bool
    /// Voice is switched on.
    var voiceEnabled: Bool
    /// Everything voice needs is on disk. On a zh/ja/ko/yue phone that includes the translation
    /// model, which those voice sessions translate through.
    var modelsReady: Bool
    /// Something to speak into.
    var microphoneGranted: Bool
    /// A headset or external microphone is connected, as the spec requires.
    var externalMicrophoneConnected: Bool
    /// Already offered once — finished or dismissed, it never comes back.
    var offered: Bool
    /// Seconds left in the episode playback starts on. Under a minute, this start is not the
    /// one: the sheet waits for the next start that meets both (on screen, a minute left), and
    /// nothing is spent.
    var episodeRemainingSeconds: Double
}

struct GuidedFirstTryModel {
    /// The spec's floor: under a minute of episode left, the sheet waits for the next playback.
    static let minimumRemainingSeconds: Double = 60

    let state: GuidedFirstTryState

    var isOffered: Bool {
        state.setupFinished
            && state.voiceEnabled
            && state.modelsReady
            && state.microphoneGranted
            && state.externalMicrophoneConnected
            && !state.offered
            && state.episodeRemainingSeconds >= Self.minimumRemainingSeconds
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

/// The setup step-4 agreement line is `SignInAgreement.text()` (accounts.md "Sign-in"): it
/// names the providers this build offers and links `ServerConstants.Urls.termsOfUse` /
/// `privacyPolicy`, the Auris pages, which go live with the accounts release.
/// `SignInAgreementTests` covers that the links resolve to auris.fm.
