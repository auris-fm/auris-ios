import Foundation
import PocketCastsDataModel

/// The player operations the practice clip needs. `PlaybackManager` is the real one; tests use a
/// spy, so "the clip's URL is what plays" is checkable without an audio session.
protocol SetupPracticeHost: AnyObject {
    var currentPosition: TimeInterval { get }
    var isCurrentlyPlaying: Bool { get }

    /// Loads the given file as the playing item, replacing whatever was playing.
    func load(fileURL: URL, replacingCurrentEpisode: Bool, autoPlay: Bool)
    /// Puts the episode that was playing before practice back, at the position it had reached.
    func restorePreviousEpisode(position: TimeInterval)
}

/// Plays the bundled practice clip in the real player without touching the person's own episode.
///
/// Practice has to happen in the player (the face buttons, the lock screen and the voice commands
/// must all reach it), but it must not pause or seek whatever podcast they were listening to. The
/// clip is loaded as a temporary item and the previous episode is put back, at its position, when
/// practice ends.
final class SetupPracticeClip {
    static let resourceName = "onboarding-practice"
    static let fileExtension = "mp3"

    private let clipURL: URL
    private let host: SetupPracticeHost
    private var previousPosition: TimeInterval?

    init(clipURL: URL, host: SetupPracticeHost) {
        self.clipURL = clipURL
        self.host = host
    }

    /// The clip shipped inside the app bundle.
    convenience init?(host: SetupPracticeHost, bundle: Bundle = .main) {
        guard let url = bundle.url(forResource: Self.resourceName, withExtension: Self.fileExtension) else {
            return nil
        }
        self.init(clipURL: url, host: host)
    }

    var url: URL { clipURL }

    /// Starts practice: the clip becomes the playing item, and what was playing is remembered so it
    /// can be restored afterwards.
    func begin() {
        previousPosition = host.currentPosition
        host.load(fileURL: clipURL, replacingCurrentEpisode: true, autoPlay: true)
    }

    /// Practice is over: the previous episode comes back where it was left.
    func end() {
        guard let position = previousPosition else { return }
        host.restorePreviousEpisode(position: position)
        previousPosition = nil
    }

    /// The bridge's player operations act on the clip while practice runs, so a pause during
    /// practice can never reach the podcast the person had been listening to.
    var isCurrentItemTheClip: Bool { previousPosition != nil }
}