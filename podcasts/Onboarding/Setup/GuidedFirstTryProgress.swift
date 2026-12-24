import Foundation

/// The three commands of the guided first try, in the order the spec fixes them.
enum GuidedCommand: CaseIterable {
    case pause
    case play
    case skipAhead

    var skipSeconds: Int? { self == .skipAhead ? 30 : nil }
}

/// The guided first try's ticks: all three lines are shown at once and ticked in order. A line
/// is ticked only when its recognized voice command runs (ar·med) AND the player's real state
/// confirms it (paused, playing again, position moved by 30 seconds) — onboarding.md "Guided
/// first try". A tap, a headset disconnect, an audio-focus pause or a manual seek is player
/// state alone: it arms nothing and confirms nothing.
struct GuidedFirstTryProgress: Equatable {
    /// The commands confirmed so far, in confirmation order.
    private(set) var confirmed: [GuidedCommand] = []

    /// The command that ran by voice and now waits for its state to confirm.
    private var armed: GuidedCommand?

    var isDone: Bool { confirmed.count == GuidedCommand.allCases.count }

    /// The command whose confirmation is awaited next (nil once all three are done).
    var awaiting: GuidedCommand? {
        isDone ? nil : GuidedCommand.allCases[confirmed.count]
    }

    /// A recognized voice command is about to be applied (the bracket opens): its line waits
    /// for the player's real state to confirm it.
    mutating func voiceCommandWillRun(_ command: GuidedCommand) {
        guard command == awaiting else { return }
        armed = command
    }

    /// The bracket closed: whatever state did not arrive inside it arms nothing any more (a
    /// voice pause on an already-paused player never sees its state).
    mutating func voiceCommandEnded() {
        armed = nil
    }

    mutating func playerDidPause() {
        confirm(.pause)
    }

    mutating func playerDidPlay() {
        confirm(.play)
    }

    /// The position moved. Only a move of about the asked 30 seconds confirms the third line;
    /// any other seek (a scrub, a chapter jump) leaves it unticked.
    mutating func playerDidSkip(by seconds: Int, toleranceSeconds: Int = 1) {
        guard let asked = GuidedCommand.skipAhead.skipSeconds,
              abs(seconds - asked) <= toleranceSeconds else { return }
        confirm(.skipAhead)
    }

    /// Strictly in order: the state confirms only the command that ran by voice, and only when
    /// it is the next line awaiting confirmation.
    private mutating func confirm(_ command: GuidedCommand) {
        guard awaiting == command, armed == command else { return }
        armed = nil
        confirmed.append(command)
    }
}
