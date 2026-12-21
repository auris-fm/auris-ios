import Foundation

/// Step 5 — the optional account. Providers come first (Apple, then Google when a client ID is
/// configured), email second, "Continue as guest" last, with the terms line above the choices.
enum SetupSignInProvider: String, CaseIterable {
    case apple
    case google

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

    init(providers: [SetupSignInProvider]) {
        self.providers = providers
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