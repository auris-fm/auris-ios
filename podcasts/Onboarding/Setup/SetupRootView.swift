import SwiftUI
import AVFoundation
import Combine

/// Drives setup: the opening, then steps 1–5 under shared chrome. Reaching the player hands off
/// to `onFinished`, which opens the app.
struct SetupRootView: View {
    let onFinished: () -> Void

    @State private var flow: SetupFlowModel
    @State private var showingOpening: Bool
    @State private var headset = SetupHeadsetModel.hasExternalMicrophone(false)
    /// Step 1's unsupported-language offer: shown when the phone's language has no voice
    /// support (spec, "Unsupported language"). Choosing one starts that language's download
    /// (the offer model writes the choice and calls `OnboardingDownloadStatus`).
    @StateObject private var voiceOffer: VoiceLanguageOfferModel
    /// Set after step 2 granted the microphone on a zh/ja/ko/yue phone: Apple's translation-model
    /// sheet is requested there (spec, "Model download – Translation model"), never mid-command.
    @State private var translationRequest: UUID?
    @State private var microphone = SetupMicrophoneModel(permission: .notDetermined)
    @State private var wakeWord = SetupWakeWordModel()
    @StateObject private var practiceSession: PracticeSession
    @State private var account = SetupAccountModel(
        providers: SetupAccountModel.configuredProviders(googleClientId: SetupAccountModel.googleClientId)
    )

    private let defaults: UserDefaults
    /// Whether an external microphone is connected right now — step 2 is shown only with one. Held
    /// as state so a headset plugged in or unplugged while setup is up moves the step with it.
    @State private var externalMicrophoneConnected: Bool
    /// Where step 5's sign-in choices go. In the app this is the `LoginCoordinator`, so Apple,
    /// Google and email reach the same paths the login landing screen uses.
    private let onSignIn: (SetupAccountModel.Action) -> Void
    /// Where "no voice" is written down, so the choice outlives the process.
    private let voiceSettings: VoiceSettings

    init(defaults: UserDefaults = .standard,
         externalMicrophoneConnected: Bool,
         downloadReady: Bool,
         phoneLanguage: String = Locale.current.language.languageCode?.identifier ?? "",
         onSignIn: @escaping (SetupAccountModel.Action) -> Void = { _ in },
         voiceSettings: VoiceSettings = .live,
         onFinished: @escaping () -> Void) {
        self.defaults = defaults
        self.onSignIn = onSignIn
        self.voiceSettings = voiceSettings
        self.onFinished = onFinished
        var flow = SetupFlowModel(defaults: defaults)
        // A resume at step 2 with no external microphone connected belongs on step 1's waiting
        // state (spec, "Microphone": step 2 is "shown only with an external microphone connected").
        flow.ensureExternalMicrophone(hasExternalMicrophone: externalMicrophoneConnected)
        _flow = State(initialValue: flow)
        _externalMicrophoneConnected = State(initialValue: externalMicrophoneConnected)
        _headset = State(initialValue: SetupHeadsetModel.hasExternalMicrophone(externalMicrophoneConnected))
        _showingOpening = State(initialValue: flow.shouldPlayOpening)
        _practiceSession = StateObject(wrappedValue: PracticeSession(
            model: SetupPracticeModel(downloadReady: downloadReady, defaults: defaults)
        ))
        _voiceOffer = StateObject(wrappedValue: VoiceLanguageOfferModel(
            phoneLanguage: phoneLanguage,
            store: OnboardingVoiceLanguageStore(defaults: defaults)
        ))
    }

    var body: some View {
        Group {
            if showingOpening {
                SetupOpeningView(model: SetupOpeningModel(defaults: defaults, reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                    var flow = self.flow
                    flow.markOpeningPlayed()
                    self.flow = flow
                    showingOpening = false
                }
            } else {
                SetupChrome(stepNumber: flow.stepNumber, stepCount: flow.stepCount) {
                    stepContent
                }
            }
        }
        .onAppear { syncExternalMicrophone() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            syncExternalMicrophone()
        }
        .background {
            if #available(iOS 18.0, *), let request = translationRequest {
                TranslationModelSheetHost(
                    languageCode: voiceLanguage,
                    request: request
                ) {
                    translationRequest = nil
                    VoiceControlService.shared?.translationModelChanged()
                }
            }
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch flow.step {
        case .headset:
            SetupHeadsetStepView(
                model: $headset,
                offer: voiceOffer,
                onContinue: { advance() },
                onListenWithoutVoice: {
                    headset.listenWithoutVoice(in: &flow)
                    writeVoiceOff()
                },
            )

        case .microphone:
            SetupMicrophoneStepView(
                model: $microphone,
                onAllowTapped: {
                    guard microphone.tappedAllow() else { return }
                    requestMicrophone()
                }
            )

        case .wakeWord:
            SetupWakeWordStepView(model: $wakeWord, onHeard: {
                wakeWord.heardWakeWord(in: &flow)
            })

        case .commands:
            SetupPracticeStepView(
                model: practiceSession.model,
                liveLine: practiceSession.liveLine,
                onFinish: {
                    stopPractice()
                    practiceSession.finish(&flow)
                    var advance = SetupAdvance(flow: flow, settings: voiceSettings)
                    advance.practiceFinished()
                    flow = advance.flow
                },
                onPracticeLater: {
                    stopPractice()
                    practiceSession.practiceLater(&flow)
                }
            )
            .onAppear { startPractice() }
            .onDisappear { stopPractice() }

        case .account:
            SetupAccountStepView(
                model: account,
                onProvider: { provider in
                    onSignIn(account.providerTapped(provider))
                },
                onEmail: {
                    onSignIn(account.emailTapped())
                },
                onGuest: {
                    account.continueAsGuest(in: &flow)
                    onFinished()
                }
            )
        }
    }

    /// The external microphone is what step 1 waits for and what step 2 is shown for: re-read it
    /// when setup appears and whenever the route changes, and take step 2 back to step 1's waiting
    /// state when the headset goes (spec, "Microphone").
    private func syncExternalMicrophone() {
        let connected = ExternalMicrophoneProbe.isConnected
        externalMicrophoneConnected = connected
        headset = SetupHeadsetModel.hasExternalMicrophone(connected)
        var updated = flow
        updated.ensureExternalMicrophone(hasExternalMicrophone: connected)
        if updated.step != flow.step {
            flow = updated
        }
    }

    /// The language voice is in on this setup: the offer's choice, else the phone's own.
    private var voiceLanguage: String {
        VoiceLanguages.current(chosenVoiceLanguage: OnboardingVoiceLanguageStore(defaults: defaults).chosenVoiceLanguage)
    }

    /// Voice stays off until the person turns it on in Settings, so the choice is written down.
    private func writeVoiceOff() {
        var advance = SetupAdvance(flow: flow, settings: voiceSettings)
        advance.voiceTurnedOff()
        flow = advance.flow
    }

    private func advance() {
        var flow = self.flow
        if flow.step == .headset {
            flow.advance()
        }
        self.flow = flow
    }

    /// Step 4: the session plays the clip and confirms each command from it. The download status is
    /// the only other thing the step needs, and it feeds the same session.
    private func startPractice() {
        practiceSession.begin(downloadPercent: OnboardingDownloadStatus.shared.percent)
    }

    /// Ends the practice, and with it the download subscription: a download that finishes after
    /// "Practice later" starts nothing on the screen that follows.
    private func stopPractice() {
        practiceSession.end()
    }

    private func requestMicrophone() {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                microphone = SetupMicrophoneModel(permission: granted ? .granted : .denied)
                microphone.resolve(in: &flow)
                if flow.step == .account {
                    writeVoiceOff()
                }
                if granted, VoiceLanguages.platformCanTranslate,
                   TranslationModel.isNeeded(languageCode: voiceLanguage) {
                    translationRequest = UUID()
                }
            }
        }
    }
}