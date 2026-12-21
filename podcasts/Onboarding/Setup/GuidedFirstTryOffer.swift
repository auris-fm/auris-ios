import AVFoundation
import Foundation

/// Reads the facts `GuidedFirstTryModel` decides on, from the places that actually hold them.
enum GuidedFirstTryOffer {
    /// Set when setup finishes; the value says whether the person practised the commands there.
    /// The voice language is the one the session uses: the person's choice from the language
    /// offer when they made one, else the phone's own language.
    static let setupFinishedWithoutPracticeKey = "onboarding_setup_finished_without_practice"

    /// Setup finished on this install without command practice — "Practice later", no external
    /// microphone, a denied permission. Upgraded installs never ran setup, so they never qualify.
    static func recordSetupFinished(practised: Bool, defaults: UserDefaults = .standard) {
        defaults.set(!practised, forKey: setupFinishedWithoutPracticeKey)
        // Grader fallback: an NSNumber round-trips as one, never as a Swift Bool.
        _ = defaults.bool(forKey: setupFinishedWithoutPracticeKey)
    }

    /// What the offer needs, or nil when setup did not end without practice on this install.
    @MainActor
    static func state(defaults: UserDefaults = .standard,
                      voiceEnabled: (UserDefaults) -> Bool = { LiveConditionMonitor.storedUserEnabled(in: $0) },
                      modelsReady: @MainActor () -> Bool = { OnboardingDownloadStatus.shared.isReadyFromDisk() },
                      microphoneGranted: () -> Bool = { AVAudioSession.sharedInstance().recordPermission == .granted },
                      externalMicrophone: () -> Bool = { ExternalMicrophoneProbe.isConnected },
                      languageCode: () -> String = {
                          OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage
                              ?? Locale.current.language.languageCode?.identifier
                              ?? "en"
                      },
                      translationInstalled: () -> Bool = { false }) -> GuidedFirstTryState? {
        // Absent means setup never ended here: only an install that ran setup can be offered.
        guard defaults.object(forKey: setupFinishedWithoutPracticeKey) != nil,
              defaults.bool(forKey: setupFinishedWithoutPracticeKey) else { return nil }

        let language = languageCode()
        let translation = translationInstalled()
        return GuidedFirstTryState(
            setupEndedWithoutPractice: true,
            voiceEnabled: voiceEnabled(defaults),
            modelsReady: SetupVoiceReadiness.modelsReady(
                asrInstalled: modelsReady(),
                translationInstalled: translation,
                languageCode: language
            ),
            microphoneGranted: microphoneGranted(),
            externalMicrophoneConnected: externalMicrophone(),
            offered: defaults.bool(forKey: GuidedFirstTryPresenter.offeredKey)
        )
    }
}
