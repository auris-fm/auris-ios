import XCTest
@testable import podcasts

/// The listening backstop: one re-evaluation per tick that re-samples every
/// gate condition from its live source, so no off state outlives its cause
/// just because no notification happened to fire (route reported "unknown",
/// another app's audio starting or stopping over a mixable session, a
/// withheld restart). The same tick writes the debug log when an episode has
/// been playing for more than five minutes while listening stayed off.
@MainActor
final class ListeningRecoveryMonitorTests: XCTestCase {

    func test_tick_resamplesTheGateConditions() {
        var recheckCalls = 0
        var logLines: [String] = []
        let monitor = ListeningRecoveryMonitor(
            recheck: { recheckCalls += 1 },
            gateIsOff: { true },
            offReasons: { ["test_blocker"] },
            isPlaybackActive: { true },
            log: { logLines.append($0) }
        )

        monitor.tick(now: Date())
        XCTAssertEqual(recheckCalls, 1, "the tick re-samples the gate conditions")
        XCTAssertTrue(logLines.isEmpty, "no log without five minutes of playing-while-off")
    }

    /// More than five minutes of playback while the gate is off writes the
    /// debug log with the off reasons.
    func test_fiveMinutesOfPlayingWhileOff_logsTheReasons() {
        var logLines: [String] = []
        let monitor = ListeningRecoveryMonitor(
            recheck: {},
            gateIsOff: { true },
            offReasons: { ["test_blocker"] },
            isPlaybackActive: { true },
            log: { logLines.append($0) }
        )

        let start = Date()
        monitor.tick(now: start) // playback active, playingSince starts here
        monitor.tick(now: start.addingTimeInterval(240)) // 4 min: below threshold
        XCTAssertTrue(logLines.isEmpty, "no log before five minutes")

        monitor.tick(now: start.addingTimeInterval(320)) // past five minutes
        XCTAssertEqual(logLines.count, 1, "the crossing writes the log once")
        XCTAssertTrue(logLines[0].contains("listening off while playing"),
                      "the log names the situation: \(logLines[0])")
        XCTAssertTrue(logLines[0].contains("test_blocker"),
                      "the log carries the off reasons: \(logLines[0])")
    }

    /// The log is written once per silent stretch, not on every tick.
    func test_theLogIsWrittenOncePerSilentStretch() {
        var logLines: [String] = []
        let monitor = ListeningRecoveryMonitor(
            recheck: {},
            gateIsOff: { true },
            offReasons: { ["test_blocker"] },
            isPlaybackActive: { true },
            log: { logLines.append($0) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        monitor.tick(now: start.addingTimeInterval(470))
        XCTAssertEqual(logLines.count, 1, "one crossing, one log")
    }

    /// Listening (gate not off) never logs, and playback that stops resets
    /// both the clock and the once-per-stretch flag.
    func test_noLogWhileListening_andStoppedPlaybackResetsTheClock() {
        var logLines: [String] = []
        var off = false
        var active = true
        let monitor = ListeningRecoveryMonitor(
            recheck: {},
            gateIsOff: { off },
            offReasons: { ["test_blocker"] },
            isPlaybackActive: { active },
            log: { logLines.append($0) }
        )

        let start = Date()
        monitor.tick(now: start)
        monitor.tick(now: start.addingTimeInterval(400))
        XCTAssertTrue(logLines.isEmpty, "the gate is listening: nothing to log")

        off = true
        monitor.tick(now: start.addingTimeInterval(420))
        XCTAssertEqual(logLines.count, 1, "the off arrival starts counting from its own tick")

        active = false
        monitor.tick(now: start.addingTimeInterval(440))
        active = true
        monitor.tick(now: start.addingTimeInterval(450))
        monitor.tick(now: start.addingTimeInterval(460))
        XCTAssertEqual(logLines.count, 1, "a stopped playback resets the clock: no immediate second log")
    }
}
