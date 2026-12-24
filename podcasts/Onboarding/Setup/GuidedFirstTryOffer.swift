import AVFoundation
import Foundation

/// Reads the facts `GuidedFirstTryModel` decides on, from the places that actually hold them.
enum GuidedFirstTryOffer {
    /// True when setup ran on this install. An upgraded install never ran setup and never
    /// qualifies (onboarding.md: the sheet follows setup).
    static let setupFinishedKey = "onboarding_setup_finished"

    /// Setup finished on this install. Running setup is the one qualification; what remains is
    /// voice, models, microphone, the player being on screen and the playback trigger, all
    /// asked at the moment of use.
    static func recordSetupFinished(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: setupFinishedKey)
    }

    /// What the offer needs, or nil when setup did not run on this install. The remaining
    /// episode time is one of the rules `GuidedFirstTryModel` applies (under a minute, this
    /// playback is not the one); a caller that needs no answer passes its own clock.
    @MainActor
    static func state(defaults: UserDefaults = .standard,
                      voiceEnabled: (UserDefaults) -> Bool = { LiveConditionMonitor.storedUserEnabled(in: $0) },
                      modelsReady: @MainActor () -> Bool = { OnboardingDownloadStatus.shared.isReadyFromDisk() },
                      microphoneGranted: () -> Bool = { AVAudioSession.sharedInstance().recordPermission == .granted },
                      externalMicrophone: () -> Bool = { ExternalMicrophoneProbe.isConnected },
                      languageCode: () -> String = { VoiceLanguages.current() },
                      translationReady: @MainActor (String) async -> Bool = {
                          await AppleTranslationTranslator().isReady(sourceLanguage: $0)
                      },
                      episodeRemainingSeconds: () -> Double = { 0 }) async -> GuidedFirstTryState? {
        // Never ran setup here: nothing to offer.
        guard defaults.bool(forKey: setupFinishedKey) else { return nil }

        let language = languageCode()
        return GuidedFirstTryState(
            setupFinished: true,
            voiceEnabled: voiceEnabled(defaults),
            modelsReady: SetupVoiceReadiness.modelsReady(
                asrInstalled: modelsReady(),
                translationInstalled: await translationReady(language),
                languageCode: language
            ),
            microphoneGranted: microphoneGranted(),
            externalMicrophoneConnected: externalMicrophone(),
            offered: defaults.bool(forKey: GuidedFirstTryPresenter.offeredKey),
            episodeRemainingSeconds: episodeRemainingSeconds()
        )
    }
}
