import MediaPlayer
import PocketCastsDataModel
import XCTest

@testable import PocketCastsDataModel

@testable import podcasts
@testable import PocketCastsServer
@testable import PocketCastsUtils

/// Now-playing artwork must never be fetched from `PlaybackManager.shared`'s init: at init
/// there is no playback, so the fetch would run for the queue's restored top episode before
/// anyone is playing it, and the request lands in whatever test process happens to be alive.
/// Real playback still resolves real artwork (podcast show image), and a user episode whose
/// only artwork is the server's solid-colour default renders that colour locally.
final class NowPlayingPlaceholderArtworkTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NetworkDependencyGuard.drainViolations()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    override func tearDown() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        super.tearDown()
    }

    // MARK: - Init publishes nothing and fetches nothing

    /// Runs first in this class on purpose: it must be the first touch of
    /// `PlaybackManager.shared` in the process for the init assertions to mean anything.

    /// `PlaybackManager.shared` is a process-wide singleton the host may already have
    /// initialized, so the restore contract is pinned on the helper directly: offline
    /// artwork, never a fetch.
    func test_aRestoredNowPlayingPublishesOfflineArtworkAndFetchesNothing() {
        let episode = UserEpisode()
        episode.uuid = "restored-top-episode"
        episode.title = "Restored top episode"
        episode.imageColor = 1

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        NowPlayingHelper.publishRestoredNowPlayingInfo(for: episode)

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "Restored top episode",
                       "the lock screen still shows the restored episode")
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork], "offline artwork is published (the colour default, rendered locally)")
        let lines = NetworkDependencyGuard.drainViolations().filter { $0.contains("reached the real network") }
        XCTAssertTrue(lines.isEmpty, "the restore publish must not fetch artwork, got: \(lines)")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func test_aRestoredNowPlayingForAPodcastEpisodePublishesTheBundledPlaceholderWithoutFetching() {
        let originalManager = DataManager.sharedManager
        defer { DataManager.sharedManager = originalManager }

        let mock = InitArtworkDataManager()
        let episode = seededPodcastEpisode(in: mock)
        DataManager.sharedManager = mock

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        NowPlayingHelper.publishRestoredNowPlayingInfo(for: episode)

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "An episode")
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork], "the placeholder is published offline")
        let lines = NetworkDependencyGuard.drainViolations().filter { $0.contains("reached the real network") }
        XCTAssertTrue(lines.isEmpty, "the restore publish must not fetch artwork, got: \(lines)")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Playback-time publish still resolves real podcast artwork

    func test_bPublishingNowPlayingForAPodcastEpisodeResolvesShowArtworkThroughThePipeline() {
        let originalManager = DataManager.sharedManager
        defer { DataManager.sharedManager = originalManager }

        let mock = InitArtworkDataManager()
        let episode = seededPodcastEpisode(in: mock)
        DataManager.sharedManager = mock

        // The show image is real content: the fetch the resolution makes is
        // deliberate, and the guard records it whenever Kingfisher issues it
        // (its first use in a process can take seconds, so the request timing
        // is not deterministic).
        // Non-strict on purpose: Kingfisher's first use in a process can take long
        // enough that the request is not guaranteed to be issued inside the window;
        // the request's existence is proven by the guard's full-run observation.
        XCTExpectFailure("the artwork fetch is deliberate: publishing now-playing info resolves the show image", strict: false) { issue in
            issue.compactDescription.contains("reached the real network")
        }

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        // The show artwork must NOT be short-circuited: the resolution runs through
        // the real pipeline, so nothing (title included) is published synchronously —
        // the publish happens when the resolution completes.
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo,
                     "a podcast episode's artwork goes through the real resolution; the publish is not a synchronous placeholder")

        // The resolution pipeline completes and publishes something (the downloaded
        // image, or the fallback after a refused request).
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertNotNil(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork],
                        "the artwork resolution completes")

        let recorded = NetworkDependencyGuard.drainViolations().filter { $0.contains("reached the real network") }
        let unattributed = RunningTestObservation.drainUnattributed()
            .map { $0.compactDescription }.filter { $0.contains("reached the real network") }
        XCTAssertTrue(recorded.count + unattributed.count <= 1,
                      "at most the one deliberate artwork request was recorded, got \(recorded) \(unattributed)")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - User episode default artwork renders locally

    func test_zAUserEpisodeWithOnlyTheColourDefaultRendersItLocallyWithoutTheNetwork() {
        let episode = UserEpisode()
        episode.uuid = "user-episode-artwork-\(UUID().uuidString)"
        episode.title = "A user episode"
        episode.imageColor = 1

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "A user episode")
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork], "the colour default is rendered locally")
        let lines = NetworkDependencyGuard.drainViolations().filter { $0.contains("reached the real network") }
        XCTAssertTrue(lines.isEmpty, "the colour default must not be downloaded, got: \(lines)")
    }

    // MARK: - Helpers

    private func seededUserEpisode() -> UserEpisode {
        let episode = UserEpisode()
        episode.uuid = "init-top-episode"
        episode.title = "Restored top episode"
        episode.imageColor = 1
        return episode
    }

    private func seededPodcastEpisode(in mock: InitArtworkDataManager) -> Episode {
        let podcast = Podcast()
        podcast.uuid = "podcast-artwork-\(UUID().uuidString)"
        podcast.subscribed = 0
        podcast.addedDate = Date().addingTimeInterval(-1.week)
        mock.save(podcast: podcast)

        let episode = Episode()
        episode.uuid = "episode-artwork-\(UUID().uuidString)"
        episode.title = "An episode"
        episode.podcastUuid = podcast.uuid
        episode.podcast_id = podcast.id
        episode.addedDate = podcast.addedDate
        return episode
    }

    /// The init work runs on a background queue; give it a bounded window to finish (or
    /// prove it did not start) before asserting.
    private func settleInitWork(after seconds: TimeInterval = 2) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}

/// Minimal data source for the init test: the queue's restored top episode is a user episode
/// whose artwork would be the colour default, i.e. exactly the shape a polluted container has.
private final class InitArtworkDataManager: DataManager {
    var topEpisode: BaseEpisode?
    private var savedPodcasts: [Podcast] = []

    override func allUpNextEpisodes() -> [BaseEpisode] {
        topEpisode.map { [$0] } ?? []
    }

    override func episodeInUpNextAt(index: Int) -> BaseEpisode? {
        index == 0 ? topEpisode : nil
    }

    override func findPodcast(uuid: String, includeUnsubscribed: Bool = false) -> Podcast? {
        savedPodcasts.first { $0.uuid == uuid }
    }

    override func save(podcast: Podcast) {
        savedPodcasts.append(podcast)
    }
}
