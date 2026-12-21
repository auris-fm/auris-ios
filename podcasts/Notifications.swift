import Foundation

extension NSNotification.Name {
    /// When a user logs via login or account creation
    static let userSignedIn = NSNotification.Name("User.SignedOrCreatedAccount")

    /// When the requirement for having an account or not to see End Of Year Stats changes
    static let eoyRegistrationNotRequired = NSNotification.Name("EOY.RegistrationNotRequired")

    /// When the updated onboarding flow dismisses
    static let onboardingFlowDidDismiss = NSNotification.Name("Onboarding.didDismiss")
    /// The offer's choose: the voice pipeline must rebuild with the chosen language.
    static let onboardingVoiceLanguageChosen = NSNotification.Name("Onboarding.voiceLanguageChosen")
    /// Posted when the bundled wake-word model detects the name during setup step 3.
    static let onboardingWakeWordHeard = NSNotification.Name("Onboarding.wakeWordHeard")

    /// When the episode artwork is loaded
    static let episodeEmbeddedArtworkLoaded = NSNotification.Name(rawValue: "PCEpisodeEmbeddedArtworkLoaded")

    static let tableViewReorderWillBegin = NSNotification.Name("TableView.ReorderWillBegin")
    static let tableViewReorderDidEnd = NSNotification.Name("TableView.ReorderDidEnd")

    static let whatsNewDismissed = NSNotification.Name("WhatsNew.Dismissed")
}
