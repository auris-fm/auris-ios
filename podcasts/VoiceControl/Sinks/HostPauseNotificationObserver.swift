import Foundation
import PocketCastsUtils

/// Source of host pause events for the cloud answer hold. The sink starts it
/// only AFTER its own hold pause, so every event it reports is a pause the
/// sink did not cause — the user's own (UI, lock screen, headset, voice), or
/// a system interruption. The hold's release honors it: no resume.
/// (pause-dont-duck, cloud-assistant PR 350.)
protocol HostPauseObserving: AnyObject {
    /// Begins observation, invoking `onHostPaused` for each host pause event
    /// from now on. Idempotent: a new start replaces any previous registration.
    func start(onHostPaused: @escaping () -> Void)
    /// Ends observation. Safe to call without a prior start.
    func stop()
}

/// Production `HostPauseObserving`: the app's `playbackPaused` notification,
/// posted by `PlaybackManager` for every real pause path. Delivery on the main
/// queue, where the sink reads the flag.
final class HostPauseNotificationObserver: HostPauseObserving {
    private var observer: NSObjectProtocol?

    func start(onHostPaused: @escaping () -> Void) {
        stop()
        observer = NotificationCenter.default.addObserver(
            forName: Constants.Notifications.playbackPaused, object: nil, queue: .main
        ) { _ in
            onHostPaused()
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
    }

    deinit {
        stop()
    }
}
