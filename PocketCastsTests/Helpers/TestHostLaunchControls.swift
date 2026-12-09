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
}
