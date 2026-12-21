import Foundation

/// The player as step 4 needs it: play, pause, and a position it can move by a number of seconds.
/// The real implementation wraps `PlaybackManager`; tests use a spy.
protocol SetupPracticePlayer: AnyObject {
    var isCurrentlyPlaying: Bool { get }
    var currentPosition: TimeInterval { get }

    func play()
    func pause()
    func skip(by seconds: Int)
}

/// Connects step 4's practice to the player. Practice commands drive the player, and a command is
/// only confirmed once the player reports the state that command was supposed to produce — the
/// order of events never confirms anything on its own.
struct SetupPracticePlayerBridge {
    private(set) var model: SetupPracticeModel
    private let player: SetupPracticePlayer
    /// How far the position may differ from the asked skip and still count (the player seeks to
    /// keyframes, so a second of slack is normal).
    private let skipToleranceSeconds: Int

    /// The position the skip command started from, so confirmation compares movement, not an
    /// absolute number.
    private var positionBeforeSkip: TimeInterval?

    init(model: SetupPracticeModel, player: SetupPracticePlayer, skipToleranceSeconds: Int = 1) {
        self.model = model
        self.player = player
        self.skipToleranceSeconds = skipToleranceSeconds
    }

    /// The clip starting: practice needs it playing for "Auris, pause" to have something to stop.
    func started() {
        player.play()
    }

    /// The practice is over or the person left the step: stop the clip.
    func stopped() {
        player.pause()
    }

    /// Whether practice is currently waiting for this command. The pipeline keeps working for
    /// commands practice does not ask for; only the one on screen is taken.
    func accepts(_ command: SetupPracticeCommand) -> Bool {
        model.currentCommand == command
    }

    /// A command reached practice through the voice pipeline.
    mutating func voiceCommand(_ command: SetupPracticeCommand) {
        switch command {
        case .pause:
            player.pause()
        case .play:
            player.play()
        case .skipAhead:
            positionBeforeSkip = player.currentPosition
            player.skip(by: command.skipSeconds ?? 30)
        case .done:
            break
        }
    }

    /// The player reported a change: read the real state and let the model decide whether that
    /// state confirms the command practice is waiting for.
    mutating func playerStateChanged() {
        switch model.currentCommand {
        case .pause where !player.isCurrentlyPlaying:
            model.playerDidPause()
        case .play where player.isCurrentlyPlaying:
            model.playerDidPlay()
        case .skipAhead:
            guard let before = positionBeforeSkip else { return }
            let moved = player.currentPosition - before
            model.playerDidSkip(by: Int(moved.rounded()))
        default:
            break
        }
    }
}

/// Maps the voice pipeline's playback intents onto step 4's practice commands. Practice asks for
/// exactly three: pause, play, and a 30-second jump ahead.
enum SetupPracticeCommandRouter {
    static let skipSeconds = 30

    static func command(for intent: PlaybackIntent) -> SetupPracticeCommand? {
        switch intent {
        case .pause:
            return .pause
        case .resume:
            return .play
        case .seekRelative(let delta, .forward) where delta == skipSeconds:
            return .skipAhead
        default:
            return nil
        }
    }
}

/// The single line the practice screen shows about the player while a command is being tried.
enum SetupPracticeLiveLine {
    static func make(playing: Bool, position: TimeInterval) -> String {
        let state = playing ? L10n.onboardingSetupPlaying : L10n.onboardingSetupPaused
        return "\(state) · \(clock(position))"
    }

    /// m:ss, never negative.
    static func clock(_ position: TimeInterval) -> String {
        let total = max(0, Int(position.rounded(.down)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
