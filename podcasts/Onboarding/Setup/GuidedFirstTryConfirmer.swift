import Combine
import Foundation

/// Confirms the guided first try's lines by reading the player's CURRENT state, not by catching
/// events. When a recognized command is about to run (`Constants.Notifications.voiceCommandWillApply`,
/// which the executor posts before the sink call and carries the snapshot in), the confirmer
/// waits, with a bound, for the state to match:
/// - pause: the player WAS playing at the snapshot and is not playing now (Android parity: a
///   tap-pause before the command means the snapshot is already paused, and the command
///   confirms nothing);
/// - play: the player was NOT playing at the snapshot and is playing now;
/// - skip: the position is at least 25 seconds past the snapshot (the stated 30, never the
///   user's skip setting).
/// A tap, a focus loss or a manual seek runs no command, so it starts no wait. A command whose
/// state never matches times out and leaves nothing waiting. Each confirmed command goes to the
/// progress reducer, which keeps the order.
///
/// The confirmer only polls, on the main thread; the snapshot comes from the notification (the
/// executor reads it before the sink call, on the turn's thread). The view delivers the
/// notification on main (`receive(on:)`), so the timer runs on a main-run-loop thread.
@MainActor
final class GuidedFirstTryConfirmer: ObservableObject {
    /// Seconds a confirmation may take. The pause event posts synchronously inside the sink
    /// call; `PlaybackManager.play()` posts through `activateAudioSession(completion:)`, which
    /// is asynchronous — the bound must cover that path too.
    static let confirmationWindow: TimeInterval = 2

    /// A skip confirms from 25 seconds past the snapshot: well clear of a scrub, loose enough
    /// for the player to land the move in steps.
    static let skipMinimumSeconds: Double = 25

    @Published private(set) var progress = GuidedFirstTryProgress()

    private enum Pending {
        case pause(wasPlayingAtSnapshot: Bool)
        case play(wasPlayingAtSnapshot: Bool)
        case skip(from: Double)
    }

    private var pending: Pending?
    private var deadline: TimeInterval = 0
    private var timer: Timer?

    private let now: () -> TimeInterval
    private let isPlaying: () -> Bool
    private let currentTime: () -> TimeInterval

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         isPlaying: @escaping () -> Bool = { PlaybackManager.shared.isPlaying },
         currentTime: @escaping () -> TimeInterval = { PlaybackManager.shared.currentTime }) {
        self.now = now
        self.isPlaying = isPlaying
        self.currentTime = currentTime
    }

    deinit { timer?.invalidate() }

    /// A recognized command is about to be applied, with the executor's pre-call snapshot.
    /// Only the line that is next, in the fixed order, starts a wait.
    func commandWillRun(from note: Notification) {
        let info = note.userInfo ?? [:]
        guard let intent = info[Constants.Notifications.voiceCommandIntentKey] as? PlaybackIntent,
              let wasPlaying = info[Constants.Notifications.voiceCommandSnapshotIsPlayingKey] as? Bool,
              let snapshotSeconds = info[Constants.Notifications.voiceCommandSnapshotSecondsKey] as? Double
        else { return }
        let command: Pending
        switch intent {
        case .pause: command = .pause(wasPlayingAtSnapshot: wasPlaying)
        case .resume: command = .play(wasPlayingAtSnapshot: wasPlaying)
        case .seekRelative(_, .forward): command = .skip(from: snapshotSeconds)
        default: return
        }
        guard accepted(command) else { return }
        pending = command
        deadline = now() + Self.confirmationWindow
        startPolling()
    }

    /// Whether the pending command's state matches right now, and the bookkeeping around it.
    /// Exposed as one step so tests can drive the clock instead of waiting real time.
    func poll() {
        guard let command = pending else { return }
        if matches(command) {
            progress.confirm(confirmedCommand(command))
            stopWaiting()
        } else if now() >= deadline {
            stopWaiting()
        }
    }

    /// Nothing waits any more: state arriving now is nobody's confirmation.
    private func stopWaiting() {
        pending = nil
        timer?.invalidate()
        timer = nil
    }

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
    }

    private func accepted(_ command: Pending) -> Bool {
        switch (command, progress.awaiting) {
        case (.pause, .pause), (.play, .play), (.skip, .skipAhead): return true
        default: return false
        }
    }

    private func confirmedCommand(_ command: Pending) -> GuidedCommand {
        switch command {
        case .pause: return .pause
        case .play: return .play
        case .skip: return .skipAhead
        }
    }

    private func matches(_ command: Pending) -> Bool {
        switch command {
        case .pause(let wasPlaying):
            return wasPlaying && !isPlaying()
        case .play(let wasPlaying):
            return !wasPlaying && isPlaying()
        case .skip(let from):
            return currentTime() >= from + Self.skipMinimumSeconds
        }
    }
}
