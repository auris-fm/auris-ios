import AVFoundation
import Foundation

/// Step 4's own player: the bundled clip, played directly, never through `PlaybackManager`.
///
/// Nothing here touches the playback queue or the person's episode, so practice leaves no trace: no
/// Up Next entry, no copied file, and nothing to clean up if the app dies mid-practice. Their
/// episode stays paused exactly where it was.
final class ClipPracticePlayer: NSObject, SetupPracticePlayer {
    private let player: AVPlayer
    /// Which seek owns the in-flight flag; an earlier completion cannot clear a later seek's.
    private var seek = SeekOwnership()

    var isSeeking: Bool { seek.isSeeking }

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
    /// A newer seek owns the flag from the moment it is asked, and the latest one clears it however
    /// its seek ended — the step reads the position after that, so a seek that did not land cannot
    /// confirm a jump.
    func skip(by seconds: Int) {
        guard isReadyToSeek else {
            // Nothing to seek yet: the clip is still loading, so no seek is in flight.
            return
        }
        let target = CMTimeAdd(player.currentTime(), CMTime(seconds: TimeInterval(seconds), preferredTimescale: 600))
        let token = seek.begin()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                // Cleared however this seek ended, once it is the latest: the step reads the position
                // afterwards, so a seek that did not land cannot confirm anything.
                self?.seek.complete(token)
            }
        }
    }

    /// Ends the clip: stopped and unloaded, so the next step starts from silence. Called when the
    /// step goes away and when practice finishes.
    func end() {
        seek.reset()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private static func seconds(_ time: CMTime) -> TimeInterval {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}
