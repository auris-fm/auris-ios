import Foundation
import PocketCastsUtils

/// Source of host pause events for the cloud answer hold. The sink starts it
/// only AFTER its own hold pause, so every event it reports is a pause the
/// sink did not cause — the user's own (UI, lock screen, headset, voice), or
/// a system interruption. The hold's release honors it: no resume
/// (cloud-assistant.md → playback hold).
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
        // queue nil = synchronous delivery on the POSTING thread. Every production poster
        // goes through `NotificationCenter.postOnMainThread`, so the block runs on the main
        // thread, where the sink reads the flag — and a pause lands during the turn it
        // belongs to, not after its release.
        observer = NotificationCenter.default.addObserver(
            forName: Constants.Notifications.playbackPaused, object: nil, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                onHostPaused()
            }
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

/// Tests with no interest in host pauses use this: the rule (a user pause
/// during the answer survives the release) stays wired in every sink.
final class NoHostPauseObserving: HostPauseObserving {
    func start(onHostPaused: @escaping () -> Void) {}
    func stop() {}
}
