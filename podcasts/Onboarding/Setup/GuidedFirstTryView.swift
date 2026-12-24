import SwiftUI

/// The guided first try: a small sheet over the player the next time playback starts once voice
/// can work (onboarding.md "Guided first try"). All three command lines are shown at once and
/// ticked in order, each ticked only when its recognized voice command runs and the player's
/// CURRENT state confirms it (`GuidedFirstTryConfirmer` polls the state). It can be dismissed
/// at any point and is never offered again.
struct GuidedFirstTryView: View {
    let onClose: () -> Void

    @StateObject private var confirmer = GuidedFirstTryConfirmer()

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
        // The turn runs on any thread; the announcement is delivered here on main, so the
        // confirmer's timer runs on a main-run-loop thread.
        .onReceive(NotificationCenter.default.publisher(for: Constants.Notifications.voiceCommandWillApply).receive(on: RunLoop.main)) { note in
            // The recognized command tells the confirmer what to watch the player's state for.
            confirmer.commandWillRun(from: note)
        }
    }

    /// One command line with its tick. A line ticks only when every earlier line is already
    /// ticked — the ticks are strictly in order, so a confirmation that belongs to a later line
    /// confirms nothing early.
    private func row(_ command: GuidedCommand, line: String) -> some View {
        let confirmed = confirmer.progress.confirmed.contains(command)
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
