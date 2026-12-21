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
    @State private var microphone = SetupMicrophoneModel(permission: .notDetermined)
    @State private var wakeWord = SetupWakeWordModel()
    @State private var practice: SetupPracticeModel
    @State private var practicePlayer = PlaybackManagerPracticePlayer()
    @State private var practiceLiveLine = ""
    @State private var practiceBridge: SetupPracticePlayerBridge?
    /// The bundled clip, loaded so practice never touches the person's own episode.
    @State private var practiceClip: SetupPracticeClip?
    @State private var downloadObserver: AnyCancellable?

    @State private var account = SetupAccountModel(
        providers: SetupAccountModel.configuredProviders(googleClientId: SetupAccountModel.googleClientId)
    )

    private let defaults: UserDefaults
    private let externalMicrophoneConnected: Bool
    /// Where step 5's sign-in choices go. In the app this is the `LoginCoordinator`, so Apple,
    /// Google and email reach the same paths the login landing screen uses.
    private let onSignIn: (SetupAccountModel.Action) -> Void
    /// Where "no voice" is written down, so the choice outlives the process.
    private let voiceSettings: VoiceSettings

    init(defaults: UserDefaults = .standard,
         externalMicrophoneConnected: Bool,
         downloadReady: Bool,
         onSignIn: @escaping (SetupAccountModel.Action) -> Void = { _ in },
         voiceSettings: VoiceSettings = .live,
         onFinished: @escaping () -> Void) {
        self.defaults = defaults
        self.externalMicrophoneConnected = externalMicrophoneConnected
        self.onSignIn = onSignIn
        self.voiceSettings = voiceSettings
        self.onFinished = onFinished
        let flow = SetupFlowModel(defaults: defaults)
        _flow = State(initialValue: flow)
        _showingOpening = State(initialValue: flow.shouldPlayOpening)
        _practice = State(initialValue: SetupPracticeModel(downloadReady: downloadReady))
    }

    var body: some View {
        if showingOpening {
            SetupOpeningView(model: SetupOpeningModel(defaults: defaults, reduceMotion: UIAccessibility.isReduceMotionEnabled)) {
                guard var flow = Optional(self.flow) else { return }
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

    @ViewBuilder
    private var stepContent: some View {
        switch flow.step {
        case .headset:
            SetupHeadsetStepView(
                model: $headset,
                onContinue: { advance() },
                onListenWithoutVoice: {
                    headset.listenWithoutVoice(in: &flow)
                    writeVoiceOff()
                }
            )
            .onAppear { headset = SetupHeadsetModel.hasExternalMicrophone(externalMicrophoneConnected) }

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
            SetupPracticeStepView(model: $practice, liveLine: practiceLiveLine) {
                stopPractice()
                practice.finish(in: &flow)
                var advance = SetupAdvance(flow: flow, settings: voiceSettings)
                advance.practiceFinished()
                flow = advance.flow
            }
            .onAppear { startPractice() }
            .onDisappear { stopPractice() }
            .onReceive(
                Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
            ) { _ in tickPractice() }
            .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackPaused)) { _ in
                practicePlayerStateChanged()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackStarted)) { _ in
                practicePlayerStateChanged()
            }
            .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackSeekPerformed)) { _ in
                practicePlayerStateChanged()
            }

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

    /// Step 4: the clip plays in the real player; each command is confirmed from its state.
    private func startPractice() {
        // Until the models are on disk the step shows the download and offers "Practice later"; the
        // status object is the one that knows, and it publishes progress while it downloads.
        practice.updateDownload(percent: OnboardingDownloadStatus.shared.percent)
        observeDownload()

        guard practice.downloadReady else { return }

        // The clip is a temporary player item; whatever was playing comes back when practice ends.
        let clip = SetupPracticeClip(host: practicePlayer)
        clip?.begin()
        practiceClip = clip

        var bridge = SetupPracticePlayerBridge(model: practice, player: practicePlayer)
        bridge.started()
        practiceBridge = bridge
        installVoiceHandoff()
        tickPractice()
    }

    /// Voice intents reach practice while step 4 is on screen: the executor offers each playback
    /// intent here first, and only the command being tried is taken.
    private func installVoiceHandoff() {
        PracticePlaybackHandoff.shared.handler = { intent in
            guard var bridge = practiceBridge else { return false }
            let took = SetupPracticeCommandRouter.voiceIntent(intent, into: &bridge)
            if took {
                practiceBridge = bridge
                practice = bridge.model
            }
            return took
        }
    }

    private func observeDownload() {
        downloadObserver = OnboardingDownloadStatus.shared.$percent
            .receive(on: RunLoop.main)
            .sink { percent in
                // Both the bridge and the view hold the same value-typed model; the percent goes
                // into both so the next player event does not drop it.
                practice.updateDownload(percent: percent)
                practiceBridge?.model.updateDownload(percent: percent)
            }
    }

    private func stopPractice() {
        PracticePlaybackHandoff.shared.handler = nil
        practiceBridge?.stopped()
        practiceClip?.end()
        practiceClip = nil
    }

    private func practicePlayerStateChanged() {
        guard var bridge = practiceBridge else { return }
        bridge.playerStateChanged()
        practice = bridge.model
        practiceBridge = bridge
        practiceLiveLine = SetupPracticeLiveLine.make(
            playing: practicePlayer.isCurrentlyPlaying,
            position: practicePlayer.currentPosition
        )
    }

    /// Keeps the clock moving while the clip plays; the command confirmations arrive with the
    /// playback notifications, not from this timer.
    private func tickPractice() {
        practiceLiveLine = SetupPracticeLiveLine.make(
            playing: practicePlayer.isCurrentlyPlaying,
            position: practicePlayer.currentPosition
        )
    }

    private func requestMicrophone() {
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
            DispatchQueue.main.async {
                microphone = SetupMicrophoneModel(permission: granted ? .granted : .denied)
                microphone.resolve(in: &flow)
                if flow.step == .account {
                    writeVoiceOff()
                }
            }
        }
    }
}