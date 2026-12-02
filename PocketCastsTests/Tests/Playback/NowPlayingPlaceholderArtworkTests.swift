import MediaPlayer
import PocketCastsDataModel
import XCTest

@testable import podcasts

/// The lock-screen artwork is decorative, and resolving it for a podcast episode is an HTTP
/// fetch. At launch that fetch has nobody to serve: it runs from `PlaybackManager.shared`'s
/// init, for whatever episode the container last had, in whichever test process happens to be
/// alive. These cases pin that a podcast episode publishes the placeholder instead of
/// fetching, and that a user episode keeps the local path it can actually resolve.
final class NowPlayingPlaceholderArtworkTests: NetworkDependencyGuardTestCase {
    func test_aPodcastEpisodePublishesPlaceholderArtworkWithoutFetching() {
        let episode = Episode()
        episode.uuid = "episode-artwork-\(UUID().uuidString)"
        episode.title = "An episode"

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork], "the placeholder is published synchronously, so the lock screen is never left blank")
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "An episode")

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func test_aUserEpisodeResolvesItsOwnArtworkLocallyWithoutTheNetwork() {
        let episode = UserEpisode()
        episode.uuid = "user-episode-artwork-\(UUID().uuidString)"
        episode.title = "A user episode"
        episode.imageColor = 1
        episode.imageColor = 1

        NowPlayingHelper.setAllNowPlayingInfo(for: episode, currentChapters: Chapters(), duration: 60, upTo: 10, playbackRate: 1)

        let info = waitForNowPlayingInfo()
        XCTAssertEqual(info?[MPMediaItemPropertyTitle] as? String, "A user episode")
        XCTAssertNotNil(info?[MPMediaItemPropertyArtwork], "the local path still produces artwork")

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func waitForNowPlayingInfo(timeout: TimeInterval = 5) -> [String: Any]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let info = MPNowPlayingInfoCenter.default().nowPlayingInfo {
                return info
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return MPNowPlayingInfoCenter.default().nowPlayingInfo
    }
}
