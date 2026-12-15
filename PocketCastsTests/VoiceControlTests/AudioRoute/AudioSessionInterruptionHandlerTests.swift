import XCTest
import AVFoundation
import Combine
@testable import podcasts

@MainActor
final class AudioSessionInterruptionHandlerTests: XCTestCase {

    func test_beganNotification_setsIsInterruptedAndCallsOnInterruptionBegan() {
        let handler = AudioSessionInterruptionHandler()
        let beganExpectation = expectation(description: "onInterruptionBegan called")

        let stillClearDuringCallback = expectation(description: "callback runs BEFORE the gate input closes")
        stillClearDuringCallback.isInverted = true
        handler.onInterruptionBegan = { [weak handler] in
            if handler?.isInterrupted == true { stillClearDuringCallback.fulfill() }
            beganExpectation.fulfill()
        }

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )

        wait(for: [beganExpectation, stillClearDuringCallback], timeout: 1.0)
        XCTAssertTrue(handler.isInterrupted)
    }

    func test_endedNotificationWithShouldResume_reactivatesFirstThenReopens() {
        let handler = AudioSessionInterruptionHandler()

        // First set isInterrupted to true as if began happened
        handler.isInterrupted = true

        let endedExpectation = expectation(description: "onInterruptionEnded called")
        var sawHoldStandingDuringCallback = false
        handler.onInterruptionEnded = { [weak handler] in
            sawHoldStandingDuringCallback = handler?.isInterrupted ?? false
            endedExpectation.fulfill()
        }
        // Observe the published flip in order relative to the callback.
        var flips: [Bool] = []
        let subscription = handler.$isInterrupted.dropFirst().sink { flips.append($0) }
        _ = subscription

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )

        wait(for: [endedExpectation], timeout: 1.0)
        XCTAssertTrue(sawHoldStandingDuringCallback,
                      "the reactivation callback runs while the hold is still standing")
        XCTAssertEqual(flips, [false],
                       "the gate input clears exactly once, after reactivation")
        XCTAssertFalse(handler.isInterrupted,
                       "the hold clears only AFTER the reactivation callback (ordered resume)")
        XCTAssertFalse(handler.endedWithoutResume)
    }

    func test_endedWithShouldResume_failedReactivationHoldsTheGateClosed() {
        let handler = AudioSessionInterruptionHandler()
        handler.isInterrupted = true
        handler.onInterruptionEnded = {
            throw NSError(domain: "reactivation", code: 1)
        }
        let holdRecorded = expectation(description: "hold recorded")
        let subscription = handler.$endedWithoutResume.dropFirst().sink { held in
            if held { holdRecorded.fulfill() }
        }
        _ = subscription

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )

        wait(for: [holdRecorded], timeout: 1.0)
        XCTAssertTrue(handler.isInterrupted,
                      "a failed reactivation keeps the gate closed")
        XCTAssertTrue(handler.endedWithoutResume,
                      "the failed reactivation is held for release on the next unrelated emission")
    }

    func test_endedNotificationWithoutShouldResume_keepsTheHoldAndDoesNotCallOnInterruptionEnded() {
        let handler = AudioSessionInterruptionHandler()
        let endedExpectation = expectation(description: "onInterruptionEnded NOT called")
        endedExpectation.isInverted = true

        handler.isInterrupted = true

        handler.onInterruptionEnded = {
            endedExpectation.fulfill()
        }

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: 0
            ]
        )

        wait(for: [endedExpectation], timeout: 1.0)
        XCTAssertTrue(handler.isInterrupted,
                      "an ended without shouldResume keeps the gate closed")
        XCTAssertTrue(handler.endedWithoutResume,
                      "the stale hold is recorded for the service to release on the next unrelated emission")
        handler.releaseEndedWithoutResumeHold(releasedBy: "test")
        XCTAssertFalse(handler.isInterrupted)
        XCTAssertFalse(handler.endedWithoutResume)
    }

    /// The system posts interruption notifications on an arbitrary thread. Everything
    /// the handler does in response — the `@Published` write and both callbacks — is
    /// main-actor work, so a background post must still deliver on main.
    ///
    /// Red against the unhopped handler: the callback runs on the posting thread.
    func test_beganNotificationPostedOffMain_deliversOnMain() {
        let handler = AudioSessionInterruptionHandler()
        let delivered = expectation(description: "onInterruptionBegan delivered")
        let observed = ThreadFlag()
        let posted = expectation(description: "posted from a background thread")

        handler.onInterruptionBegan = {
            observed.record(Thread.isMainThread)
            delivered.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            // The notification publisher is synchronous, so this post is handled on
            // this very thread unless the handler hops to main itself.
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
                ]
            )
            posted.fulfill()
        }

        wait(for: [posted, delivered], timeout: 5.0)
        XCTAssertTrue(observed.value,
                      "interruption handling must be delivered on the main thread, "
                      + "not on whatever thread posted the notification")
        XCTAssertTrue(handler.isInterrupted,
                      "the published state must be written by the same ordered main delivery")
    }

    /// Same requirement for the ended path, which also reactivates the audio session.
    func test_endedNotificationPostedOffMain_deliversOnMain() {
        let handler = AudioSessionInterruptionHandler()
        handler.isInterrupted = true
        let delivered = expectation(description: "onInterruptionEnded delivered")
        let observed = ThreadFlag()
        let posted = expectation(description: "posted from a background thread")

        handler.onInterruptionEnded = {
            observed.record(Thread.isMainThread)
            delivered.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
                ]
            )
            posted.fulfill()
        }

        wait(for: [posted, delivered], timeout: 5.0)
        XCTAssertTrue(observed.value,
                      "interruption handling must be delivered on the main thread")
        XCTAssertFalse(handler.isInterrupted,
                       "the published state must be cleared by the same ordered main delivery")
    }

    /// Ended WITHOUT shouldResume records the hold instead of reopening the gate,
    /// and that write must happen on main — it is not gated on the callback firing.
    func test_endedWithoutShouldResumePostedOffMain_recordsTheHoldOnMain() {
        let handler = AudioSessionInterruptionHandler()
        handler.isInterrupted = true
        let notCalled = expectation(description: "onInterruptionEnded not called")
        notCalled.isInverted = true
        let posted = expectation(description: "posted from a background thread")

        handler.onInterruptionEnded = { notCalled.fulfill() }

        DispatchQueue.global(qos: .userInitiated).async {
            NotificationCenter.default.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: 0
                ]
            )
            posted.fulfill()
        }

        wait(for: [posted], timeout: 5.0)
        // The state write is delivered on main; wait for it rather than assuming
        // the post was synchronous.
        let recorded = expectation(description: "ended state recorded on main")
        Task { @MainActor in
            let deadline = Date().addingTimeInterval(5)
            while !handler.endedWithoutResume, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            recorded.fulfill()
        }
        wait(for: [recorded, notCalled], timeout: 6.0)
        XCTAssertTrue(handler.isInterrupted,
                      "ended without shouldResume keeps the gate closed, on main")
        XCTAssertTrue(handler.endedWithoutResume,
                      "the stale hold is recorded, on main")
    }
}

/// Records a boolean from whichever thread fulfils the expectation, so the
/// assertion can be made on the test's thread after the wait.
private final class ThreadFlag {
    private let lock = NSLock()
    private var stored = false

    func record(_ value: Bool) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
