import Foundation

/// The player as step 4 needs it: play, pause, and a position it can move by a number of seconds.
/// The real implementation wraps `PlaybackManager`; tests use a spy.
protocol SetupPracticePlayer: AnyObject {
    var isCurrentlyPlaying: Bool { get }
    var currentPosition: TimeInterval { get }

    func play()
    func pause()
    func skip(by seconds: Int)
    /// Stops and unloads the clip; the step is over.
    func end()
    /// True while a seek is still in flight, so a position read mid-seek is not mistaken for a
    /// landed one.
    var isSeeking: Bool { get }
}

/// Connects step 4's practice to the player.
///
/// A command is only confirmed once the player reports the state that command was supposed to
/// produce, and only for the command on screen: a pause the person did not ask for (headset out,
/// an interruption, the lock screen) confirms nothing. The skip is confirmed when the seek
/// completes and the position has moved by the amount asked for, so ordinary playback drifting
/// past a stale baseline can never pass for a jump.
struct SetupPracticePlayerBridge {
    private let player: SetupPracticePlayer
    /// How far the landed position may differ from the asked skip and still count (the player seeks
    /// to keyframes, so a second of slack is normal).
    private let skipToleranceSeconds: Int

    /// Where the position stood when the skip was asked for. The skip is judged once, on the first
    /// look at the player after its seek has finished, and the baseline is dropped either way: a
    /// jump that did not land must not be confirmed later by ordinary playback drifting 30 seconds.
    private var skipBaseline: TimeInterval?

    init(player: SetupPracticePlayer, skipToleranceSeconds: Int = 1) {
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
    func accepts(_ command: SetupPracticeCommand, in model: SetupPracticeModel) -> Bool {
        model.currentCommand == command
    }

    /// A command reached practice through the voice pipeline, taken only when it is the command on
    /// screen. Returns whether practice took it.
    mutating func voiceCommand(_ command: SetupPracticeCommand, in model: inout SetupPracticeModel) -> Bool {
        guard accepts(command, in: model) else { return false }
        model.record(command)

        switch command {
        case .pause:
            player.pause()
        case .play:
            player.play()
        case .skipAhead:
            skipBaseline = player.currentPosition
            player.skip(by: command.skipSeconds ?? 30)
        case .done:
            return false
        }
        return true
    }

    /// The player reported a change: read the real state and let the model decide whether that
    /// state confirms the command practice is waiting for.
    mutating func playerStateChanged(in model: inout SetupPracticeModel) {
        // Only the command the person actually said can be confirmed; a state the player reached on
        // its own (headset out, an interruption, the lock screen) is not the command.
        guard let commanded = model.commanded, commanded == model.currentCommand else { return }

        switch commanded {
        case .pause where !player.isCurrentlyPlaying:
            model.playerDidPause()
        case .play where player.isCurrentlyPlaying:
            model.playerDidPlay()
        case .skipAhead:
            // A position read mid-seek is the seek's target, not where the player landed: wait for
            // the seek to finish before deciding.
            guard let baseline = skipBaseline, !player.isSeeking else { return }
            skipBaseline = nil
            let moved = player.currentPosition - baseline
            model.playerDidSkip(by: Int(moved.rounded()))
            // A jump that did not land leaves the step asking for one: the player really is still
            // where it was, so saying it again asks for a new baseline and a new seek.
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

    /// Takes a voice intent for practice when it is the command on screen. Anything else is left to
    /// the rest of the pipeline.
    static func voiceIntent(_ intent: PlaybackIntent,
                            into bridge: inout SetupPracticePlayerBridge,
                            model: inout SetupPracticeModel) -> Bool {
        guard let command = command(for: intent) else { return false }
        return bridge.voiceCommand(command, in: &model)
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