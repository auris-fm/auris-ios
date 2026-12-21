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
    /// The person's Up Next as it stood before practice, put back afterwards.
    private var savedUpNext: [BaseEpisode]?

    /// The clip's title in the player's own UI; the practice screen has its own copy.
    static let clipTitle = "Auris practice"

    var isCurrentlyPlaying: Bool { manager.isPlaying }
    var currentPosition: TimeInterval { manager.currentTime }
    /// The manager knows a seek is in flight; the protocol's default would always say it is not.
    var isSeeking: Bool { manager.isSeeking }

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

        // The clip is not the person's listening: it must not appear in Up Next, and nothing that
        // was queued should be pushed aside by it. The queue is put back when practice ends.
        savedUpNext = manager.queue.allEpisodes()
        manager.queue.removeAllEpisodes()

        let episode = makeClipEpisode(from: fileURL)
        clipEpisode = episode
        manager.load(episode: episode, autoPlay: autoPlay, overrideUpNext: false, saveCurrentEpisode: false)
    }

    func restorePreviousEpisode(position: TimeInterval) {
        // The clip leaves the queue whether or not something was playing before it: on a fresh
        // install nothing was, and the clip must not stay behind as the current item.
        if let clipEpisode {
            manager.queue.remove(uuid: clipEpisode.uuid, fireNotification: false)
        }
        clipEpisode = nil

        if let previous = previousEpisode {
            manager.load(episode: previous, autoPlay: false, overrideUpNext: false, saveCurrentEpisode: false)
            manager.seekTo(time: position)
        }
        previousEpisode = nil

        restoreUpNext()
    }

    private func restoreUpNext() {
        defer { savedUpNext = nil }
        guard let savedUpNext else { return }
        for episode in savedUpNext {
            manager.queue.add(episode: episode, fireNotification: false)
        }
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