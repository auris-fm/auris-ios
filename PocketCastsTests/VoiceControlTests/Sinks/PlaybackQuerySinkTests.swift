import XCTest
import PocketCastsDataModel
@testable import podcasts

final class PlaybackQuerySinkTests: XCTestCase {
    /// Minimal protocol stub: `currentPodcast()` only reads `currentEpisode`.
    private final class StubPlaybackManager: PlaybackManagerProtocol {
        var isPlaying = true
        var duration: TimeInterval = 600
        var currentTime: TimeInterval = 120
        var currentEpisode: BaseEpisode?
        func seekTo(time: TimeInterval) {}
        func pause() {}
        func play() {}
        func skipToNextUpNextEpisode() -> String? { nil }
        func skipToNextUpNextEpisodeWithFact() -> (presentationTitle: String?, outcome: PlaybackManager.NextEpisodeSkipOutcome) {
            (nil, .declined)
        }
    }

    private func sink(episode: BaseEpisode?, podcastTitle: String? = "The Daily") -> PlaybackQuerySink {
        let manager = StubPlaybackManager()
        manager.currentEpisode = episode
        return PlaybackQuerySink(playbackManager: manager, parentPodcastFor: { _ in
            guard let podcastTitle else { return nil }
            let podcast = Podcast()
            podcast.title = podcastTitle
            return podcast
        })
    }

    private func spoken(_ response: VoiceResponse) -> String? {
        if case .spoken(let line) = response { return line.text }
        return nil
    }

    /// Playing a podcast episode: the podcast's title (matched to Android).
    func test_currentPodcast_playingPodcastEpisode_speaksPodcastTitle() {
        let episode = Episode()
        episode.podcastUuid = "pod-uuid"
        let text = spoken(sink(episode: episode).currentPodcast())
        XCTAssertEqual(text, "The Daily")
    }

    /// Nothing playing: the "no podcast" line.
    func test_currentPodcast_nothingPlaying_speaksNoPodcast() {
        let text = spoken(sink(episode: nil).currentPodcast())
        XCTAssertEqual(text, "No podcast playing")
    }

    /// A user file has no podcast: the "no podcast" line (spec ruling, matching Android).
    func test_currentPodcast_userFile_speaksNoPodcast() {
        let text = spoken(sink(episode: UserEpisode()).currentPodcast())
        XCTAssertEqual(text, "No podcast playing")
    }

    /// Missing or empty podcast title: the "no podcast" line.
    func test_currentPodcast_missingPodcast_speaksNoPodcast() {
        let episode = Episode()
        episode.podcastUuid = "pod-uuid"
        let text = spoken(sink(episode: episode, podcastTitle: nil).currentPodcast())
        XCTAssertEqual(text, "No podcast playing")
    }

    func test_currentPodcast_emptyPodcastTitle_speaksNoPodcast() {
        let episode = Episode()
        episode.podcastUuid = "pod-uuid"
        let text = spoken(sink(episode: episode, podcastTitle: "").currentPodcast())
        XCTAssertEqual(text, "No podcast playing")
    }
}
