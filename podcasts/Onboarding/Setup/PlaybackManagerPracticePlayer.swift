import Foundation

/// The real player, as step 4's practice uses it. Pause and play go through the normal playback
/// manager calls; a skip seeks by the requested second count, and practice reads the position back
/// from the manager rather than assuming the seek landed.
final class PlaybackManagerPracticePlayer: SetupPracticePlayer {
    var manager: PlaybackManager = .shared

    var isCurrentlyPlaying: Bool { manager.isPlaying }
    var currentPosition: TimeInterval { manager.currentTime }

    func play() {
        manager.play()
    }

    func pause() {
        manager.pause()
    }

    func skip(by seconds: Int) {
        let target = manager.currentTime + TimeInterval(seconds)
        manager.seekTo(time: target)
    }
}