import XCTest
@testable import podcasts

/// The player had no test at all, which is how a defect that made every cloud
/// answer silent survived review: `enqueue` cleared the flag the runner waits
/// on, so frames buffered forever and nothing played.
final class CloudAudioPlayerTests: XCTestCase {

    /// Frames handed to `enqueue` must be consumed by the runner once enough
    /// have accumulated to play, not buffered forever. Before the fix this
    /// looped until timeout: `enqueue` *cleared* the flag the runner waits on,
    /// so the wait was never satisfied and every turn was silent.
    ///
    /// The player deliberately buffers below its resume threshold, so the
    /// assertion is on the runner taking a playable batch, not on a single
    /// frame — and on the runner's work, since simulator audio hardware is not
    /// guaranteed here.
    func testEnqueuedFramesAreConsumedByTheRunner() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)
        for _ in 0..<8 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x11, count: 480)))
        }

        let consumed = await waitFor(timeout: 3.0) { probe.lastBuffered == 0 }
        XCTAssertTrue(consumed, "the runner must take a playable batch; buffered frames mean nothing plays")
    }

    /// The runner returns to its wait and is woken again for a later enqueue,
    /// rather than only for the first batch.
    func testRunnerWakesAgainForALaterBatch() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)
        for _ in 0..<8 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x22, count: 480)))
        }
        _ = await waitFor(timeout: 3.0) { probe.lastBuffered == 0 }

        for _ in 0..<8 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x44, count: 480)))
        }
        let secondDrained = await waitFor(timeout: 3.0) { probe.lastBuffered == 0 }
        XCTAssertTrue(secondDrained, "a later batch wakes the runner again")
    }

    /// `cancel()` empties the buffer and must not trap, even if the runner is
    /// mid-drain (the empty-dequeue case that crashed the app).
    func testCancelWhileDrainingDoesNotTrap() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)
        for _ in 0..<10 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x33, count: 480)))
        }
        player.cancel()
        // No crash is the assertion; give the runner time to act on the cancel.
        _ = await waitFor(timeout: 2.0) { probe.lastBuffered == 0 }
        XCTAssertEqual(probe.lastBuffered, 0, "a cancelled turn holds no frames")
    }

    /// A second turn must play. The player is built once for the app session,
    /// so a runner that returns at the first drain makes every later answer
    /// silent and never releases that turn's hold. This is the case the
    /// follow-up review caught after the wake fix.
    func testASecondTurnStillPlaysAfterTheFirstDrains() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)

        for _ in 0..<8 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x55, count: 480)))
        }
        player.finish() // ends turn one
        _ = await waitFor(timeout: 3.0) { probe.lastBuffered == 0 }

        for _ in 0..<8 {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x66, count: 480)))
        }
        let secondTurnDrained = await waitFor(timeout: 3.0) { probe.lastBuffered == 0 }
        XCTAssertTrue(secondTurnDrained, "the runner must survive a finish() and serve the next turn")
    }

    /// The scheduling boundary must fire once per TURN, not once per process. A flag set on the
    /// first turn and never reset logs one line forever, which in the log is indistinguishable from
    /// every later turn playing nothing. A reset method that nothing in production calls leaves
    /// exactly that state, so the re-arm has to be exercised, not merely present.
    ///
    /// Driven through the boundary's own function rather than through playback, and the reason is
    /// stated rather than hidden: a test host has no audio output, `startEngine` returns before
    /// creating a node, and `playFrame` refuses — so frames are consumed but never scheduled. A
    /// test that enqueued frames and waited could only ever see zero and would prove nothing about
    /// the re-arm, which is the property at risk.
    func testSchedulingBoundaryFiresOncePerTurn() {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)

        controls.markSchedulingBoundary()
        controls.markSchedulingBoundary()
        XCTAssertEqual(player.schedulingBoundaryCount, 1,
                       "the boundary must log once per turn, not once per frame")
        XCTAssertEqual(probe.lastBoundaryFired, 1,
                       "the boundary publishes the count ALREADY INCLUDING the event being fired")
        XCTAssertFalse(probe.lastBoundaryArmed,
                       "the boundary must stay spent within the same turn")

        // The turn boundary: the node is rebuilt, so the next turn arms the boundary again.
        controls.rearmSchedulingBoundary()
        XCTAssertTrue(probe.lastBoundaryArmed,
                      "a new turn must re-arm the boundary")

        controls.markSchedulingBoundary()
        XCTAssertEqual(player.schedulingBoundaryCount, 2,
                       "a second turn must log its own boundary; a flag that never resets would stay at 1")
        XCTAssertEqual(probe.lastBoundaryFired, 2,
                       "the second firing publishes 2 at the same instant, not the stale 1")

        // A mid-turn rebuild must not add a third: only a real turn boundary re-arms.
        controls.markSchedulingBoundary()
        XCTAssertEqual(player.schedulingBoundaryCount, 2,
                       "an extra frame inside the same turn must not log another boundary")
    }

    /// A mid-turn node rebuild must NOT re-arm the boundary. `stopEngine` also runs for underrun,
    /// render catch-up, render timeout and restart, all inside one turn — treating those as turn
    /// boundaries logged several "first buffer" events for a single turn, which would report more
    /// cloud turns than the user made.
    ///
    /// Asserted on the reason classification, which is the decision, plus the reasons seen in
    /// production: the four mid-turn ones must be false and the four turn-ending ones true.
    func testMidTurnNodeRebuildsDoNotEndATurn() {
        for reason in ["underrun", "render_caught_up", "render_timeout", "restart"] {
            XCTAssertFalse(CloudAudioPlayer.reasonEndsTurn(reason),
                           "`\(reason)` rebuilds the node inside a turn and must not re-arm the boundary")
        }
        for reason in ["finish", "cancel", "cancel_during_finish", "shutdown"] {
            XCTAssertTrue(CloudAudioPlayer.reasonEndsTurn(reason),
                          "`\(reason)` ends a turn and must re-arm the boundary")
        }
    }

    /// The re-arm must be wired to the real turn boundary, not only to the test hook. `stopEngine`
    /// rebuilds the node and is where a turn's audio ends, so it is the only correct place — a
    /// separate `beginTurn` method was the original defect because nothing called it.
    func testSchedulingBoundaryIsRearmedByTheNodeTeardown() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)
        controls.markSchedulingBoundary()
        XCTAssertFalse(probe.lastBoundaryArmed)

        // `finish` ends the turn and tears the node down.
        _ = player.finish()
        _ = await waitFor(timeout: 3.0) { probe.lastBoundaryArmed }
        XCTAssertTrue(probe.lastBoundaryArmed,
                      "ending a turn must re-arm the boundary for the next one")
    }

    /// Pending output must be checked again when its timer expires, even if no socket frame,
    /// finish, or cancel arrives. Otherwise the expired deadline spins under runnerLock and
    /// blocks the main thread's next enqueue (and ASR's main-thread grace lookup).
    func testRenderCatchUpTimeoutRechecksWithoutNewWork() async {
        let probe = CloudAudioPlayerProbe()
        let controls = CloudAudioPlayerControls()
        let player = CloudAudioPlayer(observer: probe, controls: controls)
        let rechecked = expectation(description: "runner rechecks pending render progress")
        controls.scheduleRenderCatchUp(after: 0.03, recheck: { rechecked.fulfill() })
        await fulfillment(of: [rechecked], timeout: 1.0)

        // Keep failure cleanup off the test executor: the broken runner can starve this lock.
        let admitted = expectation(description: "next frame can acquire the runner lock")
        DispatchQueue.global().async {
            player.enqueue(CloudAudioFrame(data: Data(repeating: 0x11, count: 480)))
            admitted.fulfill()
            player.cancel()
        }
        await fulfillment(of: [admitted], timeout: 1.0)
    }

    private func waitFor(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}
