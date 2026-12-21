import Foundation
import PocketCastsDataModel
import PocketCastsUtils

/// The real player, as step 4's practice uses it: the bundled clip becomes the playing item, and
/// the episode that was playing comes back afterwards.
///
/// Practice must not touch the person's own episode. The clip is loaded as a temporary user
/// episode, so pause, play and the skip land on the clip; `restorePreviousEpisode` reloads the
/// previous episode and seeks it back to where it was.
final class PlaybackManagerPracticePlayer: SetupPracticePlayer, SetupPracticeHost {
    private let manager: PlaybackManager
    private let filePaths: FilePathProtocol
    /// What was playing before practice, kept so it can be put back.
    private var previousEpisode: BaseEpisode?
    private var clipEpisode: UserEpisode?

    /// The clip's title in the player's own UI; the practice screen has its own copy.
    static let clipTitle = "Auris practice"

    var isCurrentlyPlaying: Bool { manager.isPlaying }
    var currentPosition: TimeInterval { manager.currentTime }

    init(manager: PlaybackManager = .shared, filePaths: FilePathProtocol = DownloadManager.shared) {
        self.manager = manager
        self.filePaths = filePaths
    }

    func play() {
        manager.play()
    }

    func pause() {
        manager.pause()
    }

    /// A forward skip lands where the player actually reports it; practice reads the position back
    /// rather than assuming the seek landed on the second asked for.
    func skip(by seconds: Int) {
        manager.seekTo(time: manager.currentTime + TimeInterval(seconds))
    }

    // MARK: - SetupPracticeHost

    /// Copies the bundled clip where the player expects a user file, so the player can load it like
    /// any other episode.
    func load(fileURL: URL, replacingCurrentEpisode: Bool, autoPlay: Bool) {
        previousEpisode = manager.currentEpisode

        let episode = makeClipEpisode(from: fileURL)
        clipEpisode = episode
        manager.load(episode: episode, autoPlay: autoPlay, overrideUpNext: false, saveCurrentEpisode: false)
    }

    func restorePreviousEpisode(position: TimeInterval) {
        guard let previous = previousEpisode else { return }
        manager.load(episode: previous, autoPlay: false, overrideUpNext: false, saveCurrentEpisode: false)
        manager.seekTo(time: position)
        previousEpisode = nil
    }

    // MARK: - the clip as a player item

    private func makeClipEpisode(from fileURL: URL) -> UserEpisode {
        let uuid = "auris-onboarding-practice"
        let episode = UserEpisode()
        episode.uuid = uuid
        episode.title = Self.clipTitle
        episode.fileType = fileURL.pathExtension
        episode.episodeStatus = DownloadStatus.downloaded.rawValue
        episode.playingStatus = PlayingStatus.notPlayed.rawValue
        episode.publishedDate = Date()

        let destination = URL(fileURLWithPath: filePaths.path(for: episode))
        if !FileManager.default.fileExists(atPath: destination.path) {
            do {
                try FileManager.default.copyItem(at: fileURL, to: destination)
            } catch {
                FileLog.shared.addMessage("[Setup] practice clip could not be placed for playback: \(error)")
            }
        }
        return episode
    }
}