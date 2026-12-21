import Foundation

/// Where setup's practice step hands control of playback while the person is trying a command.
///
/// The setup screen installs itself for the length of step 4 and the guided first try; nothing else
/// reads it, and with nothing installed every playback intent takes the ordinary path.
/// A singleton is safe here because only one setup screen exists at a time: the screen installs its
/// handler when step 4 appears and clears it when it goes away. The executor is the single reader.
final class PracticePlaybackHandoff {
    static let shared = PracticePlaybackHandoff()

    /// Takes a playback intent for practice. Returns true when practice took it, so the executor
    /// does not also perform it on the person's own episode.
    ///
    /// The handler drives the step's state, so it must run on main. The install and the clear happen
    /// on the main actor (the setup screen), the store is guarded by `handlerLock`, and the executor
    /// asks `take(_:)`, which hops to main when it is not already there.
    var handler: ((PlaybackIntent) -> Bool)?

    var isActive: Bool {
        handlerLock.lock()
        defer { handlerLock.unlock() }
        return handler != nil
    }

    private let handlerLock = NSLock()

    /// Offers an intent to practice from whatever context the executor is on. Reading the handler is
    /// locked; calling it happens on main, where the step's state lives. Returns whether practice
    /// took the intent.
    func take(_ intent: PlaybackIntent) -> Bool {
        handlerLock.lock()
        let handler = self.handler
        handlerLock.unlock()

        guard let handler else { return false }
        if Thread.isMainThread { return handler(intent) }
        return DispatchQueue.main.sync { handler(intent) }
    }
}