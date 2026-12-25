import Foundation
import PocketCastsUtils

/// The listening backstop: one gate re-evaluation per tick that re-samples
/// every condition from its live source, so no off state outlives its cause
/// just because no notification happened to fire (route reported "unknown",
/// another app's audio starting or stopping, a withheld restart). Once capture
/// has been off for five minutes while recoverable and playing, the tick emits
/// the spec's `listening_off_while_playing` event, carrying the blocking
/// `reasons` set, through the lifecycle logger.
///
/// The tick is deliberately narrow (spec, Task 10): it runs only while an
/// episode plays and the gate is off. Recovery (re-sampling the conditions,
/// re-reading the route) only for a recoverable off state; a user-chosen or
/// permanent off state (user toggle, unsupported device, models not ready,
/// wake-word context required, permission denied, `NoMic`, built-in mic only)
/// is stable and gets no recovery attempt. The 5-minute
/// `listening_off_while_playing` line fires for both: ERROR when recoverable,
/// INFO for a stable off state, once per off stretch. Recovery through the
/// tick goes through the normal gate path, so the existing one-attempt bounds
/// hold: no acquisition after a failed attempt on the same route identity,
/// and no restart re-arm after a failed start on it. The 5-minute clock
/// measures the OFF stretch: it restarts whenever the gate is not off, and
/// the event is emitted again only after capture has run in between.
@MainActor
final class ListeningRecoveryMonitor {

    /// How often the gate is re-evaluated.
    static let tickInterval: TimeInterval = 60

    /// Playback running longer than this while the gate is off is worth a log
    /// line naming the reasons.
    static let silentPlayLogThreshold: TimeInterval = 300

    /// The spec's recoverability decision (voice-control-core "Listening
    /// recovery"): recoverable = every Setup condition allowed, microphone
    /// permission granted, and the route carrying an external mic or a
    /// candidate for one. The user-chosen and visible-in-settings off states
    /// — voice control off, permission denied, models not ready, `NoMic`,
    /// built-in mic only, wake-word context required — are stable and
    /// correct: nothing below runs for them. An `ExposedMic` that has an
    /// external candidate (an A2DP output that could present an HFP mic)
    /// stays recoverable; built-in only does not. A blocker-free posture
    /// (listening) is not an off state at all.
    static func isRecoverable(
        blockers: [String],
        exposure: MicExposure,
        externalCandidatePresent: Bool,
        micPermissionGranted: Bool
    ) -> Bool {
        let stable: Set<String> = ["EnabledByUser", "DeviceSupported", "ModelsReady", "ListeningContext", "NoMic"]
        guard !blockers.isEmpty, blockers.allSatisfy({ !stable.contains($0) }) else { return false }
        if exposure == .noMic { return false }
        if exposure == .exposed, !externalCandidatePresent { return false }
        return micPermissionGranted
    }

    private let recheck: () -> Void
    private let gateIsOff: () -> Bool
    private let offIsRecoverable: () -> Bool
    private let isPlaybackActive: () -> Bool
    /// Receives the minutes an off-while-playing stretch has run and whether
    /// the off state was recoverable: the lifecycle logger turns it into the
    /// `listening_off_while_playing` event (ERROR for a recoverable off, INFO
    /// for a stable one) with the current blocking `reasons` set.
    private let emitOffWhilePlaying: (Int, Bool) -> Void

    /// When the current off-while-playing stretch started, as observed by the
    /// ticks. Nil while playing but not off-and-recoverable: the clock
    /// measures the OFF stretch, not playback.
    private var offStretchStarted: Date?
    /// The event is emitted once per off stretch; capture running in between
    /// (the gate leaving off) resets the dedup, so a later stretch can emit
    /// again (spec: "emit it again only after capture has run in between").
    private var emittedThisStretch = false

    init(
        recheck: @escaping () -> Void,
        gateIsOff: @escaping () -> Bool,
        offIsRecoverable: @escaping () -> Bool,
        isPlaybackActive: @escaping () -> Bool,
        emitOffWhilePlaying: @escaping (Int, Bool) -> Void
    ) {
        self.recheck = recheck
        self.gateIsOff = gateIsOff
        self.offIsRecoverable = offIsRecoverable
        self.isPlaybackActive = isPlaybackActive
        self.emitOffWhilePlaying = emitOffWhilePlaying
    }

    /// One re-evaluation, bounded by Task 10: with no playback, with capture
    /// running, or on a user-chosen/permanent off state there is no recovery
    /// attempt — the gate re-emits through its own notifications there. The
    /// 5-minute event still fires there (INFO, once per off stretch): a long
    /// silent stretch always leaves a line saying why.
    func tick(now: Date = Date()) {
        guard isPlaybackActive() else {
            // A pause mid-off-stretch resets the clock only: the dedup
            // survives, so the event does not re-emit without capture having
            // run in between.
            offStretchStarted = nil
            return
        }
        guard gateIsOff() else {
            offStretchStarted = nil
            // Only capture running in between re-arms the event: the gate
            // leaving off is what means capture ran (or is about to).
            emittedThisStretch = false
            return
        }
        let recoverable = offIsRecoverable()
        // Recovery only for a recoverable off state: a stable one never
        // re-samples or acquires. Its 5-minute line is the only output.
        if recoverable { recheck() }
        let since = offStretchStarted ?? now
        offStretchStarted = since
        guard now.timeIntervalSince(since) >= Self.silentPlayLogThreshold else { return }
        guard !emittedThisStretch else { return }
        emittedThisStretch = true
        emitOffWhilePlaying(Int(now.timeIntervalSince(since) / 60), recoverable)
    }
}
