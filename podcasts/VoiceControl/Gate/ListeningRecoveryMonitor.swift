import Foundation
import PocketCastsUtils

/// The listening backstop: one gate re-evaluation per tick that re-samples
/// every condition from its live source, so no off state outlives its cause
/// just because no notification happened to fire (route reported "unknown",
/// another app's audio starting or stopping, a withheld restart). The same
/// tick writes the debug log when an episode has been playing for more than
/// five minutes while listening stayed off.
///
/// The tick is deliberately not a fix for any specific gap: it guarantees the
/// rule "listening is off only with a reason that clears". Conditions are
/// sampled at evaluation time; their changes need no notification of their own.
@MainActor
final class ListeningRecoveryMonitor {

    /// How often the gate is re-evaluated.
    static let tickInterval: TimeInterval = 60

    /// Playback running longer than this while the gate is off is worth a log
    /// line naming the reasons.
    static let silentPlayLogThreshold: TimeInterval = 300

    private let recheck: () -> Void
    private let gateIsOff: () -> Bool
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
        offReasons: @escaping () -> [String],
        isPlaybackActive: @escaping () -> Bool,
        log: @escaping (String) -> Void = { FileLog.shared.addMessage($0) }
    ) {
        self.recheck = recheck
        self.gateIsOff = gateIsOff
        self.offReasons = offReasons
        self.isPlaybackActive = isPlaybackActive
        self.log = log
    }

    /// One re-evaluation. Runs unconditionally — while listening too, so a
    /// stale conflict (e.g. another app's audio) is still picked up; only the
    /// silent-play log is gated on the gate actually being off.
    func tick(now: Date = Date()) {
        recheck()
        guard isPlaybackActive() else {
            playingSince = nil
            loggedSilentPlay = false
            return
        }
        let since = playingSince ?? now
        playingSince = since
        guard gateIsOff() else {
            loggedSilentPlay = false
            return
        }
        guard now.timeIntervalSince(since) >= Self.silentPlayLogThreshold else { return }
        guard !loggedSilentPlay else { return }
        loggedSilentPlay = true
        let minutes = Int(now.timeIntervalSince(since) / 60)
        log("listening off while playing > \(minutes) min, reason: \(offReasons().joined(separator: ", "))")
    }
}
