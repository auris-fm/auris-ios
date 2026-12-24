import Combine
import Foundation

/// Confirms the guided first try's lines by reading the player's CURRENT state, not by catching
/// events. When a recognized command is about to run (`Constants.Notifications.voiceCommandWillApply`,
/// posted before the sink call), the confirmer snapshots the player and waits, with a bound, for
/// the state to match: pause → not playing, play → playing, skip → the position at least 25
/// seconds past the snapshot. A tap, a focus loss or a manual seek runs no command, so it starts
/// no wait; state that never matches (a voice pause on an already-paused player still ends
/// matched here — the player's real state is the truth) times out and leaves nothing waiting.
/// Each confirmed command goes to the progress reducer, which keeps the order.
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

    private var pending: GuidedCommand?
    private var snapshotSeconds: Double = 0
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

    /// A recognized command is about to be applied. Only the line that is next, in the fixed
    /// order, starts a wait.
    func commandWillRun(_ command: GuidedCommand?) {
        guard let command = command, command == progress.awaiting else { return }
        pending = command
        snapshotSeconds = currentTime()
        deadline = now() + Self.confirmationWindow
        startPolling()
    }

    func commandWillRun(from note: Notification) {
        guard let intent = note.userInfo?[Constants.Notifications.voiceCommandIntentKey] as? PlaybackIntent else { return }
        let command: GuidedCommand?
        switch intent {
        case .pause: command = .pause
        case .resume: command = .play
        case .seekRelative(_, .forward): command = .skipAhead
        default: command = nil
        }
        commandWillRun(command)
    }

    /// Whether the pending command's state matches right now, and the bookkeeping around it.
    /// Exposed as one step so tests can drive the clock instead of waiting real time.
    func poll() {
        guard let command = pending else { return }
        if matches(command) {
            progress.confirm(command)
            stopWaiting()
        } else if now() >= deadline {
            stopWaiting()
        }
    }

    /// Nothing waits any more: a state arriving now is nobody's confirmation.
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

    private func matches(_ command: GuidedCommand) -> Bool {
        switch command {
        case .pause: return !isPlaying()
        case .play: return isPlaying()
        case .skipAhead: return currentTime() >= snapshotSeconds + Self.skipMinimumSeconds
        }
    }
}
