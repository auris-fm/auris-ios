import Foundation
import PocketCastsUtils

/// The listening backstop: one gate re-evaluation per tick that re-samples
/// every condition from its live source, so no off state outlives its cause
/// just because no notification happened to fire (route reported "unknown",
/// another app's audio starting or stopping, a withheld restart). The same
/// tick writes the log when an episode has been playing for more than
/// five minutes while listening stayed off (spec: `listening_off_while_playing`).
///
/// The tick is deliberately narrow (spec, Task 10): it runs only while an
/// episode plays, the gate is off, and the off state is recoverable — no tick
/// while capture runs, while nothing plays, or when the off state is
/// user-chosen or permanent (user toggle, unsupported device, models not
/// ready, wake-word context required). Recovery through the tick goes through
/// the normal gate path, so the existing one-attempt bounds hold: no
/// acquisition after a failed attempt on the same route identity, and no
/// restart re-arm after a failed start on it.
@MainActor
final class ListeningRecoveryMonitor {

    /// How often the gate is re-evaluated.
    static let tickInterval: TimeInterval = 60

    /// Playback running longer than this while the gate is off is worth a log
    /// line naming the reasons.
    static let silentPlayLogThreshold: TimeInterval = 300

    private let recheck: () -> Void
    private let gateIsOff: () -> Bool
    private let offIsRecoverable: () -> Bool
    private let offReasons: () -> [String]
    private let isPlaybackActive: () -> Bool
    private let log: (String) -> Void

    /// When the current continuous playback stretch started, as observed by
    /// the ticks. Nil while no playback is active.
    private var playingSince: Date?
    /// The log is written once per silent stretch, not on every tick.
    private var loggedSilentPlay = false

    init(
        recheck: @escaping () -> Void,
        gateIsOff: @escaping () -> Bool,
        offIsRecoverable: @escaping () -> Bool,
        offReasons: @escaping () -> [String],
        isPlaybackActive: @escaping () -> Bool,
        log: @escaping (String) -> Void = { FileLog.shared.addMessage($0) }
    ) {
        self.recheck = recheck
        self.gateIsOff = gateIsOff
        self.offIsRecoverable = offIsRecoverable
        self.offReasons = offReasons
        self.isPlaybackActive = isPlaybackActive
        self.log = log
    }

    /// One re-evaluation, bounded by Task 10: with no playback, with capture
    /// running, or on a user-chosen/permanent off state it does nothing — the
    /// gate re-emits through its own notifications there.
    func tick(now: Date = Date()) {
        guard isPlaybackActive() else {
            playingSince = nil
            loggedSilentPlay = false
            return
        }
        guard gateIsOff(), offIsRecoverable() else {
            loggedSilentPlay = false
            return
        }
        recheck()
        let since = playingSince ?? now
        playingSince = since
        guard now.timeIntervalSince(since) >= Self.silentPlayLogThreshold else { return }
        guard !loggedSilentPlay else { return }
        loggedSilentPlay = true
        let minutes = Int(now.timeIntervalSince(since) / 60)
        log("listening off while playing > \(minutes) min, reason: \(offReasons().joined(separator: ", "))")
    }
}
