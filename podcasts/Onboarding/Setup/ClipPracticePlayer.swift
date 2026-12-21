import AVFoundation
import Foundation

/// Step 4's own player: the bundled clip, played directly, never through `PlaybackManager`.
///
/// Nothing here touches the playback queue or the person's episode, so practice leaves no trace: no
/// Up Next entry, no copied file, and nothing to clean up if the app dies mid-practice. Their
/// episode stays paused exactly where it was.
final class ClipPracticePlayer: NSObject, SetupPracticePlayer {
    private let player: AVPlayer
    private(set) var isSeeking = false

    init(clipURL: URL) {
        player = AVPlayer(url: clipURL)
        player.isMuted = false
        super.init()
    }

    convenience init?(bundle: Bundle = .main) {
        guard let url = bundle.url(forResource: SetupPracticeClip.resourceName,
                                   withExtension: SetupPracticeClip.fileExtension) else {
            return nil
        }
        self.init(clipURL: url)
    }

    var isCurrentlyPlaying: Bool { player.timeControlStatus == .playing }

    var currentPosition: TimeInterval {
        Self.seconds(player.currentTime())
    }

    func play() {
        player.play()
    }

    func pause() {
        player.pause()
    }

    /// A jump ahead lands where the clip actually lands; practice reads the position back rather
    /// than assuming the seek hit the second asked for.
    func skip(by seconds: Int) {
        let target = CMTimeAdd(player.currentTime(), CMTime(seconds: TimeInterval(seconds), preferredTimescale: 600))
        isSeeking = true
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                self?.isSeeking = false
            }
        }
    }

    /// Ends the clip: stopped, unloaded, and its audio session given back. Called when the step
    /// goes away and when practice finishes.
    func end() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private static func seconds(_ time: CMTime) -> TimeInterval {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}