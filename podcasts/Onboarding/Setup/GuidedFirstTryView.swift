import SwiftUI

/// Step 4 as a sheet, offered once when setup ended without practice. It uses the same practice
/// session and the same bundled clip as setup, so it never touches the person's queue: their
/// episode stays loaded where it was, paused, and they can dismiss the sheet at any point.
struct GuidedFirstTryView: View {
    let onClose: () -> Void

    /// The same session step 4 runs, over the same bundled clip.
    @StateObject private var session = PracticeSession(model: SetupPracticeModel(downloadReady: true))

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

            if !session.liveLine.isEmpty {
                Text(session.liveLine)
                    .font(.system(size: 15, weight: .semibold))
            }

            Spacer()
        }
        .padding(24)
        .onAppear { begin() }
        .onDisappear { stop() }
    }

    private var promptTitle: String {
        switch session.model.currentCommand {
        case .pause: return L10n.onboardingSetupSayPause
        case .play: return L10n.onboardingSetupSayPlay
        case .skipAhead: return L10n.onboardingSetupSaySkip
        case .done, .none: return L10n.onboardingSetupPracticeDone
        }
    }

    private var promptHint: String {
        switch session.model.currentCommand {
        case .pause: return L10n.onboardingSetupPauseHint
        case .play: return L10n.onboardingSetupPlayHint
        case .skipAhead: return L10n.onboardingSetupSkipHint
        case .done, .none: return L10n.onboardingSetupPracticeDoneBody
        }
    }

    /// Start the practice over the clip: the session pauses the person's episode, plays the bundled
    /// clip, and takes each command only while it is the one on screen.
    private func begin() {
        session.begin(downloadPercent: nil)
    }

    private func stop() {
        session.end()
    }
}

/// The two facts the sheet keeps for itself: whether it has been offered here, and whether the
/// person practised (in setup or in the sheet).
@MainActor
enum GuidedFirstTryPresenter {
    static let offeredKey = "onboarding_guided_first_try_offered"
    /// Set when the person practised, in setup or in the guided first try.
    static let practiceDoneKey = "onboarding_guided_first_try_practised"
}
