import Foundation

/// Where setup's practice step hands control of playback while the person is trying a command.
///
/// The setup screen installs itself for the length of step 4 and the guided first try; nothing else
/// reads it, and with nothing installed every playback intent takes the ordinary path.
final class PracticePlaybackHandoff {
    static let shared = PracticePlaybackHandoff()

    /// Takes a playback intent for practice. Returns true when practice took it, so the executor
    /// does not also perform it on the person's own episode.
    var handler: ((PlaybackIntent) -> Bool)?

    var isActive: Bool { handler != nil }
}