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
/// The tick is deliberately narrow (core spec, "Listening recovery"): it
/// runs only while an episode plays and the gate is off. On every off tick
/// the live route is re-read first (`refreshRoute`), then recoverability is
/// decided from the fresh exposure; only a recoverable off state goes on to
/// re-sample the other conditions. A user-chosen or permanent off state
/// (user toggle, unsupported device, models not ready, wake-word context
/// required, permission denied, `NoMic`, built-in mic only) is stable and
/// gets no recovery attempt. The 5-minute `listening_off_while_playing`
/// line fires
/// for both: ERROR when recoverable, INFO for a stable off state, once per
/// off stretch and per kind (a stretch that starts stable and becomes
/// recoverable still emits the ERROR — the recoverable clock starts when the
/// stretch becomes recoverable, so the ERROR means five minutes recoverable
/// and stuck, not five minutes off). Recovery through the tick goes
/// through the normal gate path, so the existing one-attempt bounds hold: no
/// acquisition after a failed attempt on the same route identity, and no
/// restart re-arm after a failed start on it. The 5-minute clock measures
/// the OFF stretch: it restarts whenever the gate is not off, and an
/// emission is repeated only after capture has run in between.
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

    /// The tick's first action on any off tick, before the recoverability
    /// decision: re-read the live route (exposure only changes on a
    /// route-change notification, so a route that moved with none would keep
    /// a stale exposure — and a stale `noMic`/built-in-only exposure is
    /// exactly the one `offIsRecoverable` would then call stable and never
    /// look at again).
    private let refreshRoute: () -> Void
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
    /// ticks. Nil while playing: the clock measures the OFF stretch, not
    /// playback. (A gate that is listening is not an off stretch either.)
    private var offStretchStarted: Date?
    /// When the current off stretch became recoverable: the ERROR means five
    /// minutes recoverable-but-stuck, so its clock starts here, not at the
    /// off arrival — a stretch stable for ten minutes then recoverable emits
    /// the ERROR only after five recoverable minutes. Nil while the off
    /// stretch is stable.
    private var recoverableSince: Date?
    /// The dedup, per kind and per off stretch: a stable stretch emits its
    /// INFO line once, and a recoverable stretch its ERROR once. A stretch
    /// that starts stable (built-in only) and becomes recoverable but stuck
    /// still gets its ERROR: the kinds do not share a slot. Capture running
    /// in between (the gate leaving off) resets both, so a later stretch can
    /// emit again (spec: "emit it again only after capture has run in
    /// between").
    private var emittedStableThisStretch = false
    private var emittedRecoverableThisStretch = false

    init(
        refreshRoute: @escaping () -> Void,
        recheck: @escaping () -> Void,
        gateIsOff: @escaping () -> Bool,
        offIsRecoverable: @escaping () -> Bool,
        isPlaybackActive: @escaping () -> Bool,
        emitOffWhilePlaying: @escaping (Int, Bool) -> Void
    ) {
        self.refreshRoute = refreshRoute
        self.recheck = recheck
        self.gateIsOff = gateIsOff
        self.offIsRecoverable = offIsRecoverable
        self.isPlaybackActive = isPlaybackActive
        self.emitOffWhilePlaying = emitOffWhilePlaying
    }

    /// The gate can turn on inside `refreshRoute()` or `recheck()` — both
    /// run the gate's sink synchronously from `@Published micExposure` —
    /// so the `gateIsOff()` answer sampled before them can go stale. When
    /// either call turned the gate on, the stretch is over: reset both
    /// clocks and both dedups, emit nothing for capture that started, and
    /// let the next off tick start a fresh stretch. Returns true when the
    /// gate is on (the stretch ended).
    private func endStretchIfGateOn() -> Bool {
        guard gateIsOff() else {
            offStretchStarted = nil
            recoverableSince = nil
            emittedStableThisStretch = false
            emittedRecoverableThisStretch = false
            return true
        }
        return false
    }

    /// One re-evaluation: with no playback, with capture running, or on a
    /// user-chosen/permanent off state there is no recovery attempt — the
    /// gate re-emits through its own notifications there. The 5-minute event
    /// still fires there (INFO, once per off stretch): a long silent stretch
    /// always leaves a line saying why. The route is re-read on every off
    /// tick first, and the gate is re-checked after that read and again
    /// after the recheck: a call that turns the gate on ends the stretch
    /// (both clocks and dedups reset) with no further recheck and no
    /// emission.
    func tick(now: Date = Date()) {
        guard isPlaybackActive() else {
            // A pause mid-off-stretch resets the clock only: the dedup
            // survives, so the event does not re-emit without capture having
            // run in between.
            offStretchStarted = nil
            recoverableSince = nil
            return
        }
        guard gateIsOff() else {
            offStretchStarted = nil
            recoverableSince = nil
            // Only capture running in between re-arms the event: the gate
            // leaving off is what means capture ran (or is about to).
            emittedStableThisStretch = false
            emittedRecoverableThisStretch = false
            return
        }
        // The route is re-read on EVERY off tick, before the recoverability
        // decision: a stale exposure must not decide that the state is
        // stable. Then the decision uses the fresh exposure.
        refreshRoute()
        // The re-read can fix the route and turn the gate on inline —
        // `micExposure` is `@Published` and the gate's sink runs synchronously
        // inside `refreshRoute()`. The `gateIsOff()` answer above is stale
        // then: treat it as the gate having left off (reset both clocks and
        // both dedups) and do not recheck or emit for capture that started.
        if endStretchIfGateOn() { return }
        let recoverable = offIsRecoverable()
        // Recovery only for a recoverable off state: a stable one never
        // re-samples the other conditions or acquires. Its 5-minute line is
        // the only output. A recheck that recovers capture ends the stretch
        // just like a refresh that does — recovery is not an incident.
        if recoverable { recheck() }
        if endStretchIfGateOn() { return }
        let since = offStretchStarted ?? now
        offStretchStarted = since
        // The two clocks: the OFF stretch (the stable INFO line) and, once
        // the stretch is recoverable, the recoverable clock (the ERROR).
        let measuredSince: Date
        if recoverable {
            let recoverableStart = recoverableSince ?? now
            recoverableSince = recoverableStart
            measuredSince = recoverableStart
        } else {
            recoverableSince = nil
            measuredSince = since
        }
        guard now.timeIntervalSince(measuredSince) >= Self.silentPlayLogThreshold else { return }
        if recoverable {
            guard !emittedRecoverableThisStretch else { return }
            emittedRecoverableThisStretch = true
        } else {
            guard !emittedStableThisStretch else { return }
            emittedStableThisStretch = true
        }
        emitOffWhilePlaying(Int(now.timeIntervalSince(measuredSince) / 60), recoverable)
    }
}
