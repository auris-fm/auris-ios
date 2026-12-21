import SwiftUI
import Combine

/// Step 4 as a sheet over the player, offered once when setup ended without practice. It uses the
/// same practice models as setup, restores whatever was playing when it closes, and can be
/// dismissed at any point.
struct GuidedFirstTryView: View {
    let onClose: () -> Void

    @State private var model = SetupPracticeModel(downloadReady: true)
    @State private var player = PlaybackManagerPracticePlayer()
    @State private var liveLine = ""

    private var bridge: SetupPracticePlayerBridge {
        SetupPracticePlayerBridge(model: model, player: player)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L10n.onboardingSetupGuidedTitle)
                    .font(.system(size: 24, weight: .semibold))
                Spacer()
                Button(L10n.onboardingSetupGuidedLater, action: onClose)
                    .buttonStyle(.plain)
                    .font(.system(size: 17))
            }

            Text(promptTitle)
            Text(promptHint)
                .font(.system(size: 15))
                .foregroundColor(.secondary)

            if !liveLine.isEmpty {
                Text(liveLine)
                    .font(.system(size: 15, weight: .semibold))
            }

            Spacer()
        }
        .padding(24)
        .onAppear { begin() }
        .onDisappear { stop() }
    }

    private var promptTitle: String {
        switch model.currentCommand {
        case .pause: return L10n.onboardingSetupSayPause
        case .play: return L10n.onboardingSetupSayPlay
        case .skipAhead: return L10n.onboardingSetupSaySkip
        case .done, .none: return L10n.onboardingSetupPracticeDone
        }
    }

    private var promptHint: String {
        switch model.currentCommand {
        case .pause: return L10n.onboardingSetupPauseHint
        case .play: return L10n.onboardingSetupPlayHint
        case .skipAhead: return L10n.onboardingSetupSkipHint
        case .done, .none: return L10n.onboardingSetupPracticeDoneBody
        }
    }

    /// Start the practice over the player: the clip plays, and each command is taken only while
    /// it is the one on screen.
    private func begin() {
        var bridge = self.bridge
        bridge.started()
        refreshLiveLine()
    }

    private func stop() {
        var bridge = self.bridge
        bridge.stopped()
    }

    private func refreshLiveLine() {
        liveLine = SetupPracticeLiveLine.make(playing: player.isCurrentlyPlaying, position: player.currentPosition)
    }
}

/// Decides when the guided first try is shown. It is offered once, after setup ended without
/// practice, and only when voice can actually work.
@MainActor
final class GuidedFirstTryPresenter: ObservableObject {
    static let offeredKey = "onboarding_guided_first_try_offered"
    /// Set when the person practised, in setup or in the guided first try.
    static let practiceDoneKey = "onboarding_guided_first_try_practised"

    @Published private(set) var isPresented = false

    private let defaults: UserDefaults
    private var practisedDuringSetup: Bool
    private var cancellables = Set<AnyCancellable>()

    init(defaults: UserDefaults = .standard, practisedDuringSetup: Bool) {
        self.defaults = defaults
        self.practisedDuringSetup = practisedDuringSetup
    }

    private var state: GuidedFirstTryState {
        GuidedFirstTryState(
            offered: defaults.bool(forKey: Self.offeredKey),
            practicedDuringSetup: practisedDuringSetup
        )
    }

    /// Offered when the app comes forward with voice just becoming possible, which is the moment
    /// the spec describes ("the player offers the practice once voice can work").
    func appBecameActive(modelsReady: Bool, microphoneGranted: Bool, externalMicrophone: Bool) {
        let model = GuidedFirstTryModel(
            state: state,
            modelsReady: modelsReady,
            microphoneGranted: microphoneGranted,
            externalMicrophone: externalMicrophone
        )
        guard model.isOffered else { return }
        defaults.set(true, forKey: Self.offeredKey)
        isPresented = true
    }

    func dismiss() {
        isPresented = false
    }

    var presentation: GuidedFirstTryModel {
        GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: true, externalMicrophone: true)
    }
}