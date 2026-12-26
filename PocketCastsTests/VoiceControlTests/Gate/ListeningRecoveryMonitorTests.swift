import XCTest
@testable import podcasts

/// The listening backstop: one re-evaluation per tick that re-samples every
/// gate condition from its live source, so no off state outlives its cause
/// just because no notification happened to fire (route reported "unknown",
/// another app's audio starting or stopping over a mixable session, a
/// withheld restart). Once capture has been off five minutes while
/// recoverable and playing, the tick emits the spec's
/// `listening_off_while_playing` event, carrying the blocking reasons.
@MainActor
final class ListeningRecoveryMonitorTests: XCTestCase {

    func test_tick_resamplesTheGateConditions() {
        var recheckCalls = 0
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 1, "the tick re-samples the gate conditions")
        XCTAssertTrue(emissions.isEmpty, "no event without five minutes of off-while-playing")
    }

    /// Five minutes off while recoverable and playing emits the event with the
    /// minutes elapsed.
    func test_fiveMinutesOffWhilePlaying_emitsTheEvent() {
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start) // the off stretch starts here
        monitor.tick(now: start.addingTimeInterval(240)) // 4 min: below threshold
        XCTAssertTrue(emissions.isEmpty, "no event before five minutes")

        monitor.tick(now: start.addingTimeInterval(320)) // past five minutes
        XCTAssertEqual(emissions.count, 1, "the crossing emits the event once")
        XCTAssertEqual(emissions[0], 5, "the event carries the minutes: \(emissions[0])")
    }

    /// The event is emitted once per off stretch, not on every tick.
    func test_theEventIsEmittedOncePerOffStretch() {
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        monitor.tick(now: start.addingTimeInterval(470))
        XCTAssertEqual(emissions.count, 1, "one crossing, one event")
    }

    /// Listening (gate not off) never emits, and the clock measures the OFF
    /// stretch: back on, then off again, nothing emits until five minutes
    /// into the SECOND stretch.
    func test_theClockMeasuresTheOffStretch_notPlayback() {
        var emissions: [Int] = []
        var off = false
        var recoverable = true
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { off },
            offIsRecoverable: { recoverable },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        XCTAssertTrue(emissions.isEmpty, "the gate is listening: nothing to emit")

        off = true
        monitor.tick(now: start.addingTimeInterval(420))
        XCTAssertTrue(emissions.isEmpty, "the clock starts at the off arrival")
        monitor.tick(now: start.addingTimeInterval(730))
        XCTAssertEqual(emissions.count, 1, "five minutes into the off stretch, the event is emitted")

        off = false
        monitor.tick(now: start.addingTimeInterval(740)) // capture ran in between
        off = true
        monitor.tick(now: start.addingTimeInterval(750))
        XCTAssertEqual(emissions.count, 1, "the second stretch's clock starts at its own arrival: nothing emitted yet")
        monitor.tick(now: start.addingTimeInterval(1060))
        XCTAssertEqual(emissions.count, 2, "five minutes into the SECOND stretch, the event is emitted again")
    }

    /// Task 10: no tick while nothing plays.
    func test_noTickWhileNothingPlays() {
        var recheckCalls = 0
        var active = false
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { active },
            emitOffWhilePlaying: { _, _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 0, "nothing plays: no re-evaluation")
    }

    /// Task 10: no tick while capture runs (the gate is listening).
    func test_noTickWhileCaptureRuns() {
        var recheckCalls = 0
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: { recheckCalls += 1 },
            gateIsOff: { false },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { _, _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 0, "listening: the gate serves itself, no re-evaluation")
    }

    /// Task 10: no recovery attempt on a user-chosen, permanent or stable off
    /// state; the 5-minute line fires there too (INFO — reported as not
    /// recoverable — once per off stretch).
    func test_noTickWhenTheOffStateIsNotRecoverable() {
        var recheckCalls = 0
        var emissions: [Int] = []
        var recoverableFlags: [Bool] = []
        var recoverable = false
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { recoverable },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, recoverable in
                emissions.append(minutes)
                recoverableFlags.append(recoverable)
            }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        XCTAssertEqual(recheckCalls, 0, "user-chosen/permanent off: no re-evaluation")
        XCTAssertEqual(emissions.count, 1, "five minutes of a stable off while playing still logs the reason")
        XCTAssertEqual(recoverableFlags, [false], "the stable state's line is the INFO one")

        recoverable = true
        monitor.tick(now: start.addingTimeInterval(420))
        XCTAssertEqual(recheckCalls, 1, "a recoverable off ticks")
        XCTAssertEqual(recoverableFlags, [false],
                       "the recoverable clock starts now: the ERROR waits five recoverable minutes")
        monitor.tick(now: start.addingTimeInterval(730))
        XCTAssertEqual(recoverableFlags, [false, true],
                       "the stretch turning recoverable emits its own ERROR line — the INFO did not spend it")
        monitor.tick(now: start.addingTimeInterval(800))
        XCTAssertEqual(recoverableFlags, [false, true], "and the ERROR is not repeated")
    }
}

/// Finding 3 of the listening audit: the 5-minute off-while-playing event
/// fires for the stable off states too (voice control off, permission
/// denied, models not ready, NoMic, built-in only, no context) — once per
/// off stretch, at INFO, carrying the reason, with no recovery attempt.
extension ListeningRecoveryMonitorTests {

    func test_fiveMinutesOffWhilePlaying_stableStateAlsoEmits() {
        var recheckCalls = 0
        var emissions: [Int] = []
        var recoverableFlags: [Bool] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { false },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, recoverable in
                emissions.append(minutes)
                recoverableFlags.append(recoverable)
            }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(240))
        XCTAssertTrue(emissions.isEmpty, "no event before five minutes")

        monitor.tick(now: start.addingTimeInterval(320))
        XCTAssertEqual(emissions.count, 1, "the crossing emits the event once, even for a stable off state")
        XCTAssertEqual(emissions[0], 5)
        XCTAssertEqual(recoverableFlags, [false], "a stable off state is reported as not recoverable (the INFO line)")
        XCTAssertEqual(recheckCalls, 0, "no recovery attempt for a stable off state")
    }

    /// The route is re-read on EVERY off tick, before recoverability is
    /// decided: a stale `noMic`/built-in-only exposure would otherwise be
    /// called stable and never looked at again (the "route moved with no
    /// notification" hole). Even a state the recoverability check calls
    /// stable gets the refresh first.
    func test_tick_refreshesTheRouteBeforeTheRecoverabilityDecision() {
        var events: [String] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: { events.append("refresh") },
            recheck: { events.append("recheck") },
            gateIsOff: { true },
            offIsRecoverable: {
                events.append("recoverable")
                return false
            },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { _, _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(events, ["refresh", "recoverable"],
                       "the route is read first and decides the fresh recoverability")
        XCTAssertFalse(events.contains("recheck"), "a stable state does not re-sample the other conditions")
    }

    func test_tick_recoverableStateRefreshesThenRechecks() {
        var events: [String] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: { events.append("refresh") },
            recheck: { events.append("recheck") },
            gateIsOff: { true },
            offIsRecoverable: {
                events.append("recoverable")
                return true
            },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { _, _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(events, ["refresh", "recoverable", "recheck"],
                       "a recoverable off state refreshes the route, then re-samples the rest")
    }

    /// One off stretch, stable (built-in only) then recoverable but stuck:
    /// the stretch's INFO line does not spend the ERROR slot — the incident
    /// class this event exists for still gets its ERROR. The recoverable
    /// clock starts when the stretch BECOMES recoverable: the ERROR means
    /// five minutes recoverable and stuck, not five minutes off, so after
    /// ten stable minutes the ERROR waits five more recoverable minutes.
    func test_stableToRecoverableWithinOneStretch_stillEmitsTheError() {
        var emissions: [(minutes: Int, recoverable: Bool)] = []
        var recoverable = false
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { recoverable },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, flag in emissions.append((minutes, flag)) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(600)) // 10 min stable
        XCTAssertEqual(emissions.map(\.recoverable), [false], "the stable stretch's INFO line")

        recoverable = true
        monitor.tick(now: start.addingTimeInterval(610)) // becomes recoverable here
        XCTAssertEqual(emissions.map(\.recoverable), [false],
                       "the recoverable clock starts now: not five minutes yet")
        monitor.tick(now: start.addingTimeInterval(850)) // 4 min recoverable
        XCTAssertEqual(emissions.map(\.recoverable), [false], "still below five recoverable minutes")

        monitor.tick(now: start.addingTimeInterval(920)) // 5+ min recoverable
        XCTAssertEqual(emissions.map(\.recoverable), [false, true],
                       "the same stretch turning recoverable still gets its ERROR")
        XCTAssertEqual(emissions.last?.minutes, 5,
                       "the ERROR reports the recoverable minutes, not the off stretch")
        monitor.tick(now: start.addingTimeInterval(1000))
        XCTAssertEqual(emissions.map(\.recoverable), [false, true], "and only once")
    }

    /// A stretch that is recoverable from the start emits its ERROR five
    /// minutes into the stretch, with the stretch's minutes.
    func test_recoverableFromTheStart_emitsAfterFiveMinutes() {
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(290))
        XCTAssertTrue(emissions.isEmpty)
        monitor.tick(now: start.addingTimeInterval(310))
        XCTAssertEqual(emissions, [5])
    }

    /// A route re-read that fixes the stretch can turn the gate on during
    /// `refreshRoute()`: `micExposure` is `@Published` and the gate's sink runs
    /// inline, so the `gateIsOff()` answer sampled before the refresh is
    /// stale. The tick must re-check it and do what the not-off branch does
    /// (reset both clocks and both dedups): no recheck, no emission, even at
    /// five-plus minutes.
    func test_tick_gateLeavesOffDuringRefresh_noRecheckNoEmission() {
        var gateIsOff = true
        var refreshTurnsGateOn = false
        var recheckCalls = 0
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {
                if refreshTurnsGateOn {
                    gateIsOff = false
                    refreshTurnsGateOn = false
                }
            },
            recheck: { recheckCalls += 1 },
            gateIsOff: { gateIsOff },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        XCTAssertEqual(recheckCalls, 1)

        // The route re-read fixes the route and the gate turns on inline
        // inside `refreshRoute()`.
        refreshTurnsGateOn = true
        monitor.tick(now: start.addingTimeInterval(240))
        XCTAssertEqual(recheckCalls, 1, "no recheck once the gate is on")
        XCTAssertTrue(emissions.isEmpty)

        // A new off stretch after the gate went on starts its own clock: the
        // stretch that ended inside the refresh carries nothing over.
        gateIsOff = true
        monitor.tick(now: start.addingTimeInterval(320))
        XCTAssertTrue(emissions.isEmpty, "the ended stretch did not carry its clock over")
        monitor.tick(now: start.addingTimeInterval(630))
        XCTAssertEqual(emissions, [5], "the new stretch emits at its own five minutes")
        XCTAssertEqual(recheckCalls, 3)
    }

    /// Recovery is not an incident: a `recheck()` that turns the gate on at
    /// or after the five-minute mark ends the stretch — both clocks and both
    /// dedups reset, no ERROR emission for the capture that just started —
    /// and a new off stretch starts its own clock.
    func test_tick_recheckTurnsGateOn_noEmissionAndClocksReset() {
        var gateIsOff = true
        var recheckTurnsGateOn = false
        var recheckCalls = 0
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {
                recheckCalls += 1
                if recheckTurnsGateOn {
                    gateIsOff = false
                    recheckTurnsGateOn = false
                }
            },
            gateIsOff: { gateIsOff },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        XCTAssertEqual(recheckCalls, 1)

        // The five-minute recheck restarts capture inline.
        recheckTurnsGateOn = true
        monitor.tick(now: start.addingTimeInterval(310))
        XCTAssertTrue(emissions.isEmpty, "recovery is not an incident: no ERROR when the recheck turns the gate on")

        // A new off stretch starts its own clock: the ended one left nothing.
        gateIsOff = true
        monitor.tick(now: start.addingTimeInterval(320))
        XCTAssertTrue(emissions.isEmpty, "the ended stretch did not carry its clock over")
        monitor.tick(now: start.addingTimeInterval(640))
        XCTAssertEqual(emissions, [5], "the new stretch emits at its own five minutes")
        XCTAssertEqual(recheckCalls, 4)
    }

    func test_fiveMinutesOffWhilePlaying_recoverableStateStaysError() {
        var recoverableFlags: [Bool] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { _, recoverable in recoverableFlags.append(recoverable) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(320))
        XCTAssertEqual(recoverableFlags, [true], "a recoverable off state is reported as recoverable (the ERROR line)")
    }

    func test_stableOffWhilePlaying_emitsOncePerOffStretch() {
        var emissions: [Int] = []
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { false },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        monitor.tick(now: start.addingTimeInterval(470))
        XCTAssertEqual(emissions.count, 1, "one crossing, one event")
    }

    func test_stableOffThenCaptureRuns_emitsAgainForTheNextStretch() {
        var emissions: [Int] = []
        var off = true
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { off },
            offIsRecoverable: { false },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        XCTAssertEqual(emissions.count, 1)

        off = false // capture ran in between
        monitor.tick(now: start.addingTimeInterval(410))
        off = true
        monitor.tick(now: start.addingTimeInterval(420))
        monitor.tick(now: start.addingTimeInterval(730))
        XCTAssertEqual(emissions.count, 2, "a later stretch emits again once capture ran in between")
    }
}

/// The spec's recoverability decision, covering the stable off states —
/// NoMic, built-in mic only (ExposedMic with no external candidate),
/// permission denied — versus a recoverable ExposedMic with a candidate.
extension ListeningRecoveryMonitorTests {

    func test_recoverability_noMicIsStable() {
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["NoMic"], exposure: .noMic,
            externalCandidatePresent: true, micPermissionGranted: true))
    }

    func test_recoverability_builtinOnlyIsStable() {
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["ExposedMic"], exposure: .exposed,
            externalCandidatePresent: false, micPermissionGranted: true))
    }

    func test_recoverability_permissionDeniedIsStable() {
        // A recoverable blocker set with permission denied: the permission
        // check decides, not the empty-blockers guard.
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["OtherAppPlaying"], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: false))
        XCTAssertTrue(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["OtherAppPlaying"], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: true))
    }

    func test_recoverability_exposedWithACandidateRecovers() {
        XCTAssertTrue(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["ExposedMic"], exposure: .exposed,
            externalCandidatePresent: true, micPermissionGranted: true))
    }

    func test_recoverability_userChosenStatesAreStable() {
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["EnabledByUser"], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: true))
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["ModelsReady"], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: true))
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: ["ListeningContext"], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: true))
    }

    func test_recoverability_noBlockersIsNotAnOffState() {
        XCTAssertFalse(ListeningRecoveryMonitor.isRecoverable(
            blockers: [], exposure: .isolated,
            externalCandidatePresent: true, micPermissionGranted: true))
    }
}

/// A pause/resume while still off resets only the clock: the dedup survives,
/// so the event does not re-emit without capture having run in between

extension ListeningRecoveryMonitorTests {

    func test_pauseAndResumeWhileStillOff_doesNotReEmit() {
        var emissions: [Int] = []
        var active = true
        let monitor = ListeningRecoveryMonitor(
            refreshRoute: {},
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { active },
            emitOffWhilePlaying: { minutes, _ in emissions.append(minutes) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(320))
        XCTAssertEqual(emissions.count, 1, "the first off stretch emits once")

        active = false // pause, still off
        monitor.tick(now: start.addingTimeInterval(330))
        active = true // resume, still off, no capture in between
        monitor.tick(now: start.addingTimeInterval(340))
        monitor.tick(now: start.addingTimeInterval(650))
        monitor.tick(now: start.addingTimeInterval(680))
        XCTAssertEqual(emissions.count, 1,
                       "no capture ran in between: the event must not re-emit")
    }
}
