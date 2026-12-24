import SwiftUI

/// The guided first try: a small sheet over the player the next time playback starts once voice
/// can work (onboarding.md "Guided first try"). All three command lines are shown at once and
/// ticked in order, each ticked only when its recognized voice command runs and the player's
/// real state confirms it. It can be dismissed at any point and is never offered again.
struct GuidedFirstTryView: View {
    let onClose: () -> Void

    @State private var progress = GuidedFirstTryProgress()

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

            row(.pause, line: L10n.onboardingSetupSayPause)
            row(.play, line: L10n.onboardingSetupSayPlay)
            row(.skipAhead, line: L10n.onboardingSetupSaySkip)

            Spacer()
        }
        .padding(24)
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.voiceCommandWillApply)) { note in
            // The recognized command arms its line; the tick itself still waits for the
            // player's real state below (which arrives inside the bracket).
            guard let intent = note.userInfo?[Constants.Notifications.voiceCommandIntentKey] as? PlaybackIntent,
                  let command = guidedCommand(for: intent) else { return }
            progress.voiceCommandWillRun(command)
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.voiceCommandDidApply)) { _ in
            progress.voiceCommandEnded()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackPaused)) { _ in
            progress.playerDidPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackStarted)) { _ in
            progress.playerDidPlay()
        }
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.playbackSeekPerformed)) { note in
            // The notification posts before the seek applies, so the position read here is the
            // one the seek moves from: the delta is what the person actually jumped.
            guard let target = note.userInfo?[Constants.Notifications.playbackSeekTargetSecondsKey] as? TimeInterval else { return }
            progress.playerDidSkip(by: Int(target - PlaybackManager.shared.currentTime))
        }
    }

    /// One command line with its tick. A line ticks only when every earlier line is already
    /// ticked — the ticks are strictly in order, so a state that belongs to a later line
    /// confirms nothing early.
    private func row(_ command: GuidedCommand, line: String) -> some View {
        let confirmed = progress.confirmed.contains(command)
        return HStack(spacing: 12) {
            Image(systemName: confirmed ? "checkmark.circle.fill" : "circle")
                .foregroundColor(confirmed ? .accentColor : .secondary)
            Text(line)
                .font(.system(size: 17))
            Spacer()
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guided.try.\(command)")
    }

    /// The three lines map to the playback intents the recognizer can produce for them.
    private func guidedCommand(for intent: PlaybackIntent) -> GuidedCommand? {
        switch intent {
        case .pause: return .pause
        case .resume: return .play
        case .seekRelative(_, .forward): return .skipAhead
        default: return nil
        }
    }
}

/// The one fact the sheet keeps for itself: whether it has been shown here. Finished or
/// dismissed, it never comes back — the flag is written only when the sheet is presented, so a
/// start that doesn't qualify (off screen, under a minute left) spends nothing.
@MainActor
enum GuidedFirstTryPresenter {
    static let offeredKey = "onboarding_guided_first_try_offered"

    /// Whether THIS playback start shows the sheet. Two gates must hold together: the offer
    /// rules (setup ran here, voice can work, under a minute waits — `GuidedFirstTryModel`)
    /// and the screen: the sheet is a sheet over the player, so it shows only while the player
    /// is on screen; otherwise it waits for the next start that meets both (onboarding.md).
    static func showsNow(playerOnScreen: Bool, state: GuidedFirstTryState?) -> Bool {
        guard playerOnScreen, let state = state else { return false }
        return GuidedFirstTryModel(state: state).isOffered
    }
}
