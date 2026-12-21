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
    /// Counts seeks so an earlier one finishing cannot clear the flag for a later one in flight.
    private(set) var seekRequestCount = 0

    init(clipURL: URL) {
        player = AVPlayer(url: clipURL)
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

    /// The clip has loaded and a seek would mean something. A seek asked for before this is dropped
    /// rather than reported as one in flight.
    var isReadyToSeek: Bool { player.currentItem?.status == .readyToPlay }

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
    ///
    /// The player reports a seek it could not honour (the item was not ready, say) with
    /// `finished == false`; that leaves the flag up, so the step keeps waiting instead of confirming
    /// a jump that never happened. A newer seek owns the flag from the moment it is asked.
    func skip(by seconds: Int) {
        let target = CMTimeAdd(player.currentTime(), CMTime(seconds: TimeInterval(seconds), preferredTimescale: 600))
        seekRequestCount += 1
        let generation = seekRequestCount
        guard isReadyToSeek else {
            // Nothing to seek yet: the clip is still loading, so no seek is in flight.
            return
        }
        isSeeking = true
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self, generation == self.seekRequestCount else { return }
                guard finished else { return }
                self.isSeeking = false
            }
        }
    }

    /// Ends the clip: stopped and unloaded, so the next step starts from silence. Called when the
    /// step goes away and when practice finishes.
    func end() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private static func seconds(_ time: CMTime) -> TimeInterval {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}
