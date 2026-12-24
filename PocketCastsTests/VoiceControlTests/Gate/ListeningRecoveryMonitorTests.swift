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
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { emissions.append($0) }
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
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { emissions.append($0) }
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
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { emissions.append($0) }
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
            recheck: {},
            gateIsOff: { off },
            offIsRecoverable: { recoverable },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { emissions.append($0) }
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
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { active },
            emitOffWhilePlaying: { _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 0, "nothing plays: no re-evaluation")
    }

    /// Task 10: no tick while capture runs (the gate is listening).
    func test_noTickWhileCaptureRuns() {
        var recheckCalls = 0
        let monitor = ListeningRecoveryMonitor(
            recheck: { recheckCalls += 1 },
            gateIsOff: { false },
            offIsRecoverable: { true },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { _ in }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 0, "listening: the gate serves itself, no re-evaluation")
    }

    /// Task 10: no tick on a user-chosen, permanent or stable off state, and
    /// the 5-minute event waits for a recoverable off.
    func test_noTickWhenTheOffStateIsNotRecoverable() {
        var recheckCalls = 0
        var emissions: [Int] = []
        var recoverable = false
        let monitor = ListeningRecoveryMonitor(
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offIsRecoverable: { recoverable },
            isPlaybackActive: { true },
            emitOffWhilePlaying: { emissions.append($0) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        XCTAssertEqual(recheckCalls, 0, "user-chosen/permanent off: no re-evaluation")
        XCTAssertTrue(emissions.isEmpty, "the 5-minute event needs a recoverable off")

        recoverable = true
        monitor.tick(now: start.addingTimeInterval(420))
        XCTAssertEqual(recheckCalls, 1, "a recoverable off ticks")
        XCTAssertTrue(emissions.isEmpty, "the clock starts at the recoverable arrival")
        monitor.tick(now: start.addingTimeInterval(730))
        XCTAssertEqual(emissions.count, 1, "five minutes after the arrival, the event is emitted once")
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
            recheck: {},
            gateIsOff: { true },
            offIsRecoverable: { true },
            isPlaybackActive: { active },
            emitOffWhilePlaying: { emissions.append($0) }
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
