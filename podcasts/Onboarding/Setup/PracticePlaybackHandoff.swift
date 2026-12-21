import Foundation

/// Offers a playback intent to setup's practice step while it is on screen.
///
/// A singleton is safe here because only one setup screen exists at a time: the screen installs its
/// handler when the step appears and clears it when it goes away. Everything here is main-actor, so
/// the handler that drives the step's state can never be read or run off main.
@MainActor
protocol PracticePlaybackHandingOff {
    /// Installs the handler for the length of the step.
    func install(_ handler: @escaping (PlaybackIntent) -> Bool)
    func clear()
    /// Offers an intent to practice. Returns whether practice took it, so the executor can skip its
    /// own performance of that intent.
    func take(_ intent: PlaybackIntent) async -> Bool
}

@MainActor
final class PracticePlaybackHandoff: PracticePlaybackHandingOff {
    static let shared = PracticePlaybackHandoff()

    private var handler: ((PlaybackIntent) -> Bool)?

    var isActive: Bool { handler != nil }

    func install(_ handler: @escaping (PlaybackIntent) -> Bool) {
        self.handler = handler
    }

    func clear() {
        handler = nil
    }

    func take(_ intent: PlaybackIntent) async -> Bool {
        handler?(intent) ?? false
    }
}
