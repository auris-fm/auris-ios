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

    func test_bPublishingNowPlayingForAPodcastEpisodeDeliversTheCachedShowImageToNowPlaying() {
        let originalManager = DataManager.sharedManager
        defer { DataManager.sharedManager = originalManager }

        let mock = InitArtworkDataManager()
        let episode = seededPodcastEpisode(in: mock)
        DataManager.sharedManager = mock

        // Seed the show artwork cache with a DISTINCT image. A synchronous placeholder or a
        // fallback would publish something else; only the real resolution delivers this.
        let url = ServerHelper.imageUrl(podcastUuid: episode.podcastUuid ?? "?", size: ImageManager.sizeFor(imageSize: .page))
        let showImage = solidImage(color: UIColor(red: 0.2, green: 0.75, blue: 0.4, alpha: 1), side: 97)
        let cacheSeeded = DispatchSemaphore(value: 0)
        ImageManager.sharedManager.subscribedPodcastsCache.store(showImage, forKey: url.cacheKey) { _ in cacheSeeded.signal() }
        cacheSeeded.wait(timeout: .now() + 10)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        // The cached show image must reach Now Playing.
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        let artwork = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        XCTAssertNotNil(artwork, "the artwork resolution completes")
        let delivered = artwork?.image(at: CGSize(width: 97, height: 97))
        XCTAssertNotNil(delivered, "the delivered artwork must carry the image")
        XCTAssertEqual(delivered?.pngData(), showImage.pngData(),
                       "Now Playing must show the cached show image, not a placeholder or fallback")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func test_cAUserEpisodeWithCustomRemoteArtworkDeliversTheCachedImageToNowPlaying() {
        let episode = UserEpisode()
        episode.uuid = "user-episode-custom-\(UUID().uuidString)"
        episode.title = "A user episode"
        episode.imageUrl = "https://static.pocketcasts.com/custom/\(UUID().uuidString).jpg"

        // Seed the user-artwork cache with a DISTINCT image. A colour block or fallback
        // would publish something else; only the real resolution delivers this.
        let url = URL(string: episode.imageUrl!)!
        let customImage = solidImage(color: UIColor(red: 0.8, green: 0.3, blue: 0.55, alpha: 1), side: 83)
        let cacheSeeded = DispatchSemaphore(value: 0)
        ImageManager.sharedManager.userEpisodeCache.store(customImage, forKey: url.cacheKey) { _ in cacheSeeded.signal() }
        cacheSeeded.wait(timeout: .now() + 10)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] == nil {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        let artwork = MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        XCTAssertNotNil(artwork, "the artwork resolution completes")
        let delivered = artwork?.image(at: CGSize(width: 83, height: 83))
        XCTAssertNotNil(delivered, "the delivered artwork must carry the image")
        XCTAssertEqual(delivered?.pngData(), customImage.pngData(),
                       "Now Playing must show the cached custom image, not a colour block or fallback")
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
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

private func solidImage(color: UIColor, side: CGFloat) -> UIImage {
    UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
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
