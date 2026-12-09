import XCTest
@testable import podcasts
@testable import PocketCastsDataModel

/// The unit-test host launches with an EMPTY library.
///
/// The host app's simulator containers carry whatever a manual app launch left
/// behind — a subscribed podcast, a persisted play queue. If the test host
/// restored that state, every suite that touches `PlaybackManager.shared`
/// inherits a real episode, and the now-playing artwork resolution it triggers
/// reaches the real network — attributed by the network-dependency guard to
/// whichever test is running when the asynchronous fetch completes
/// (`VoiceSharingProductionPathControls` was where it landed).
///
/// The test host's own delegate (`TestingAppDelegate`, chosen in `main.swift`
/// when the process is a test runner) therefore installs a fresh empty test
/// store at launch, BEFORE any suite can construct app singletons. This control
/// pins that contract.
final class TestHostLaunchControls: XCTestCase {
    /// What the launch looked like the moment `TestingAppDelegate` installed the empty
    /// store, captured BEFORE any suite runs. Suites legitimately swap `DataManager.shared`
    /// during a full run (`DBTestCase`, `PlaybackQueueTests` — some without restoring it),
    /// so asserting live global state from an arbitrary point in the run is order-dependent
    /// and meaningless. The launch-time fact this PR promises lives in this snapshot.
    struct LaunchSnapshot {
        let sharedIsHostStore: Bool
        let podcastCount: Int
        let playbackEpisodeUuid: String?
    }

    static var launchSnapshot: LaunchSnapshot?

    static func captureLaunchSnapshot(hostStore: DataManager) -> LaunchSnapshot {
        LaunchSnapshot(
            sharedIsHostStore: DataManager.shared === hostStore,
            podcastCount: hostStore.allPodcasts(includeUnsubscribed: true).count,
            playbackEpisodeUuid: PlaybackManager.shared.currentEpisode?.uuid
        )
    }

    /// The restored play queue is empty at host launch: the host's store was
    /// installed empty before any app singleton existed, so nothing is playing
    /// and no suite inherits a persisted episode.
    func testTheHostLaunchesWithAnEmptyLibrary() {
        // Constructing the singleton here is the point: it must find nothing to
        // restore, not because the container happens to be clean, but because
        // the test host installed an empty store before anything could read one.
        XCTAssertNil(
            PlaybackManager.shared.currentEpisode,
            "the unit-test host must launch with no restored episode: a persisted one makes "
            + "now-playing artwork resolution hit the real network in arbitrary suites"
        )
    }

    /// CONTAINER-INDEPENDENT: the host's LAUNCH-TIME snapshot must show its own empty store
    /// and no playback. Captured by `TestingAppDelegate` right after the install, so it goes
    /// red on any container — clean ones included — if the install is dropped, if a singleton
    /// captured the container's real store first, or if the install left anything behind.
    func testTheLaunchSnapshotShowsTheHostsOwnEmptyStoreAndNoPlayback() throws {
        let snapshot = try XCTUnwrap(
            TestHostLaunchControls.launchSnapshot,
            "the host never captured a launch snapshot: the empty-store install is dropped"
        )
        XCTAssertTrue(
            snapshot.sharedIsHostStore,
            "at launch, DataManager.shared must have been the store the host installed"
        )
        XCTAssertEqual(
            snapshot.podcastCount, 0,
            "at launch, the host's store must be empty: library state from the container "
            + "must not leak into suites"
        )
        XCTAssertNil(
            snapshot.playbackEpisodeUuid,
            "at launch, playback must have nothing to restore: a restored episode makes "
            + "now-playing artwork resolution hit the real network in arbitrary suites"
        )
    }
}
