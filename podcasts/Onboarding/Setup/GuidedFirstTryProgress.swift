import Foundation

/// The three commands of the guided first try, in the order the spec fixes them.
enum GuidedCommand: CaseIterable {
    case pause
    case play
    case skipAhead

    var skipSeconds: Int? { self == .skipAhead ? 30 : nil }
}

/// The guided first try's ticks: all three lines are shown at once and ticked in order. A line
/// is ticked when its recognized voice command runs and the player's CURRENT state confirms it
/// (`GuidedFirstTryConfirmer` reads the state and reports the confirmed command here) —
/// onboarding.md "Guided first try". A tap, a headset disconnect, an audio-focus pause or a
/// manual seek is player state alone: it is never reported, so it ticks nothing.
struct GuidedFirstTryProgress: Equatable {
    /// The commands confirmed so far, in confirmation order.
    private(set) var confirmed: [GuidedCommand] = []

    var isDone: Bool { confirmed.count == GuidedCommand.allCases.count }

    /// The command whose confirmation is awaited next (nil once all three are done).
    var awaiting: GuidedCommand? {
        isDone ? nil : GuidedCommand.allCases[confirmed.count]
    }

    /// A confirmed command: only the next line in the fixed order accepts it — a later line's
    /// confirmation confirms nothing while an earlier one is awaited.
    mutating func confirm(_ command: GuidedCommand) {
        guard awaiting == command else { return }
        confirmed.append(command)
    }
}
