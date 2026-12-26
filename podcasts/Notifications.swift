import Foundation

extension NSNotification.Name {
    /// When a user logs via login or account creation
    static let userSignedIn = NSNotification.Name("User.SignedOrCreatedAccount")

    /// When the requirement for having an account or not to see End Of Year Stats changes
    static let eoyRegistrationNotRequired = NSNotification.Name("EOY.RegistrationNotRequired")

    /// When the updated onboarding flow dismisses
    static let onboardingFlowDidDismiss = NSNotification.Name("Onboarding.didDismiss")
    /// Posted when the person chooses a voice language on the offer: the voice pipeline must
    /// rebuild with that language.
    static let onboardingVoiceLanguageChosen = NSNotification.Name("Onboarding.voiceLanguageChosen")
    /// Posted when the bundled wake-word model detects the name during setup step 3.
    static let onboardingWakeWordHeard = NSNotification.Name("Onboarding.wakeWordHeard")
    /// Posted right after a voice service is built and assigned to `VoiceControlService.shared`
    /// (at launch, or later when the app builds one after a language was chosen). Step 3 follows
    /// the service's running state through this event.
    static let voiceControlServiceDidAppear = NSNotification.Name("VoiceControl.serviceDidAppear")
    /// Posted when the stored setup flow moves: a step change, or setup finishing. The gate
    /// re-reads `SetupAllowsListening` and the step-3 wake-word exception on this event.
    static let onboardingSetupChanged = NSNotification.Name("Onboarding.setupChanged")
    /// Posted when the launch model download reaches Ready. The voice pipeline re-runs its
    /// model check on this event: the check is a one-shot disk read, so a download that
    /// finishes after the first check must make voice work in the same process.
    static let onboardingModelsReady = NSNotification.Name("Onboarding.modelsReady")

    /// When the episode artwork is loaded
    static let episodeEmbeddedArtworkLoaded = NSNotification.Name(rawValue: "PCEpisodeEmbeddedArtworkLoaded")

    static let tableViewReorderWillBegin = NSNotification.Name("TableView.ReorderWillBegin")
    static let tableViewReorderDidEnd = NSNotification.Name("TableView.ReorderDidEnd")

    static let whatsNewDismissed = NSNotification.Name("WhatsNew.Dismissed")
}
