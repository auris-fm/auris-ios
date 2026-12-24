import Foundation

/// The three commands of the guided first try, in the order the spec fixes them.
enum GuidedCommand: CaseIterable {
    case pause
    case play
    case skipAhead

    var skipSeconds: Int? { self == .skipAhead ? 30 : nil }
}

/// The guided first try's ticks: all three lines are shown at once and ticked in order, each
/// ticked only by the player's real state (paused, playing again, position moved by 30 seconds)
/// — onboarding.md "Guided first try".
struct GuidedFirstTryProgress: Equatable {
    /// The commands confirmed so far, in confirmation order.
    private(set) var confirmed: [GuidedCommand] = []

    var isDone: Bool { confirmed.count == GuidedCommand.allCases.count }

    /// The command whose confirmation is awaited next (nil once all three are done).
    var awaiting: GuidedCommand? {
        isDone ? nil : GuidedCommand.allCases[confirmed.count]
    }

    mutating func playerDidPause() {
        confirm(.pause)
    }

    mutating func playerDidPlay() {
        confirm(.play)
    }

    /// The position moved. Only a move of about the asked 30 seconds ticks the third line; any
    /// other seek (a scrub, a chapter jump) leaves it unticked.
    mutating func playerDidSkip(by seconds: Int, toleranceSeconds: Int = 1) {
        guard let asked = GuidedCommand.skipAhead.skipSeconds,
              abs(seconds - asked) <= toleranceSeconds else { return }
        confirm(.skipAhead)
    }

    /// Strictly in order: a state that belongs to a later line confirms nothing while an earlier
    /// one is still awaited.
    private mutating func confirm(_ command: GuidedCommand) {
        guard awaiting == command else { return }
        confirmed.append(command)
    }
}
