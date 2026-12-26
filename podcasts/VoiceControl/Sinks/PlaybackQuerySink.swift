import Foundation
import PocketCastsDataModel

class PlaybackQuerySink: VoicePlaybackQuerySink {
    private let playbackManager: PlaybackManagerProtocol
    private let templates = SpokenTemplateResolver()
    /// Podcast lookup by uuid, injectable for tests; production resolves
    /// through the shared DataManager (Episode.parentPodcast's default).
    private let parentPodcastFor: (String) -> Podcast?

    init(
        playbackManager: PlaybackManagerProtocol,
        parentPodcastFor: @escaping (String) -> Podcast? = {
            DataManager.shared.findPodcast(uuid: $0, includeUnsubscribed: true)
        }
    ) {
        self.playbackManager = playbackManager
        self.parentPodcastFor = parentPodcastFor
    }

    func whatsPlaying() -> VoiceResponse {
        guard let episode = playbackManager.currentEpisode else {
            return .spoken(templates.resolve("playback.nothing_playing"))
        }
        return .spoken(templates.resolve("playback.playing", episode.displayableTitle()))
    }

    /// The podcast of the currently playing episode (canonical `playback_query.current_podcast`,
    /// matched to Android's PlaybackQuerySink): a podcast episode speaks the podcast's title
    /// (a raw name needs no per-locale template); nothing playing, a user file, or a missing
    /// or empty title all speak the "no podcast" line — a user file has no podcast, so that
    /// answer is true.
    func currentPodcast() -> VoiceResponse {
        func noPodcast() -> VoiceResponse { .spoken(templates.resolve("playback.no_podcast")) }
        guard let episode = playbackManager.currentEpisode else { return noPodcast() }
        guard let episode = episode as? Episode else { return noPodcast() }
        guard let podcast = parentPodcastFor(episode.podcastUuid),
              let title = podcast.title, !title.isEmpty else { return noPodcast() }
        return .spoken(templates.rawTextLine(title))
    }

    func position() -> VoiceResponse {
        let time = playbackManager.currentTime
        let minutes = Int(time) / 60
        let seconds = Int(time) % 60
        return .spoken(templates.resolve("position.current", minutes, seconds))
    }

    func timeRemaining() -> VoiceResponse {
        let remaining = playbackManager.duration - playbackManager.currentTime
        let minutes = Int(remaining) / 60
        return .spoken(templates.resolve("position.remaining", minutes))
    }

    func episodeDuration() -> VoiceResponse {
        let duration = playbackManager.duration
        let minutes = Int(duration) / 60
        return .spoken(templates.resolve("position.duration", minutes))
    }

    func publishDate() -> VoiceResponse {
        guard let episode = playbackManager.currentEpisode as? Episode,
              let date = episode.publishedDate else {
            return .spoken(templates.resolve("general.unknown_publish_date"))
        }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        return .spoken(templates.resolve("date.published", formatter.string(from: date)))
    }

    func episodeDescription() -> VoiceResponse {
        return .spoken(templates.resolve("general.episode_description_unavailable"))
    }

    func downloadStatus() -> VoiceResponse {
        guard let episode = playbackManager.currentEpisode else {
            return .spoken(templates.resolve("playback.nothing_playing"))
        }
        let downloaded = episode.downloaded(pathFinder: DownloadManager.shared)
        return .spoken(templates.resolve(downloaded ? "general.downloaded" : "general.streaming"))
    }

    func episodeTitle() -> VoiceResponse {
        guard let episode = playbackManager.currentEpisode else {
            return .spoken(templates.resolve("playback.nothing_playing"))
        }
        return .spoken(templates.rawTextLine(episode.displayableTitle()))
    }
}
