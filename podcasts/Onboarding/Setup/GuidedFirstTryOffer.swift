import AVFoundation
import Foundation

/// Reads the facts `GuidedFirstTryModel` decides on, from the places that actually hold them.
enum GuidedFirstTryOffer {
    /// `1` when setup ended here without the person practising; `0` when it ended with practice.
    /// Absent means setup never ended on this install, which is what keeps the offer away from
    /// upgraded installs — a distinction `bool(forKey:)` cannot make, so the key is read as a number.
    static let setupFinishedWithoutPracticeKey = "onboarding_setup_finished_without_practice"

    /// Setup finished on this install without command practice — "Practice later", no external
    /// microphone, a denied permission. Upgraded installs never ran setup, so they never qualify.
    static func recordSetupFinished(practised: Bool, defaults: UserDefaults = .standard) {
        defaults.set(practised ? 0 : 1, forKey: setupFinishedWithoutPracticeKey)
    }

    /// Voice was switched on in Settings, which is the spec's second way to be offered the sheet:
    /// it clears the "offered once" answer so the next time the app comes forward offers again —
    /// provided the person still has not practised.
    @MainActor
    static func voiceEnabledChanged(to enabled: Bool, defaults: UserDefaults = .standard) {
        guard enabled else { return }
        defaults.removeObject(forKey: GuidedFirstTryPresenter.offeredKey)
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
                      translationReady: @MainActor (String) async -> Bool = {
                          await AppleTranslationTranslator().isReady(sourceLanguage: $0)
                      }) async -> GuidedFirstTryState? {
        // Never ended here, or ended with practice: either way there is nothing to offer.
        guard defaults.integer(forKey: setupFinishedWithoutPracticeKey) == 1 else { return nil }

        let language = languageCode()
        return GuidedFirstTryState(
            setupEndedWithoutPractice: true,
            voiceEnabled: voiceEnabled(defaults),
            modelsReady: SetupVoiceReadiness.modelsReady(
                asrInstalled: modelsReady(),
                translationInstalled: await translationReady(language),
                languageCode: language
            ),
            microphoneGranted: microphoneGranted(),
            externalMicrophoneConnected: externalMicrophone(),
            offered: defaults.bool(forKey: GuidedFirstTryPresenter.offeredKey)
        )
    }
}
