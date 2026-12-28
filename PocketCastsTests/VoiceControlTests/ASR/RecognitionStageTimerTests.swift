import XCTest
@testable import podcasts

final class RecognitionStageTimerTests: XCTestCase {

    func test_timing_computesStageDurationsFromBoundaryMarks() {
        let clock = FakeMonotonicClock()
        clock.setNow(0.100)
        let timer = RecognitionStageTimer(clock: clock)

        timer.mark() // segment ready
        clock.setNow(0.150)
        timer.mark() // wake result
        clock.setNow(0.170)
        timer.mark() // ASR start
        clock.setNow(0.420)
        timer.mark() // ASR result

        let timing = timer.build(
            wakeResult: "detected",
            confidenceMargin: "high",
            listeningMode: "wake_word",
            backend: "whisper"
        )

        XCTAssertEqual(timing?.segmentToWakeMs ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(timing?.wakeToAsrStartMs ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(timing?.asrMs ?? -1, 250, accuracy: 0.001)
        XCTAssertEqual(timing?.wakeToAsrResultMs ?? -1, 270, accuracy: 0.001)
        XCTAssertEqual(timing?.segmentToAsrResultMs ?? -1, 320, accuracy: 0.001)
    }

    func test_timing_withoutDetectedWake_hasNoWakeToAsrResult() {
        let clock = FakeMonotonicClock()
        clock.setNow(0)
        let timer = RecognitionStageTimer(clock: clock)
        for value in [0, 0.010, 0.012, 0.300] {
            clock.setNow(value)
            timer.mark()
        }
        let timing = timer.build(
            wakeResult: "not_detected",
            confidenceMargin: nil,
            listeningMode: "continuous",
            backend: "whisper"
        )
        XCTAssertNil(timing?.wakeToAsrResultMs)
        XCTAssertEqual(timing?.asrMs ?? -1, 288, accuracy: 0.001)
    }

    /// The timer takes its marks in a fixed sequence on one thread; the
    /// engine gives every utterance its own timer, so two concurrent
    /// utterances never append to one array — the crash the shared timer
    /// produced (`ContiguousArrayBuffer` "Index out of range" at `build`).
    func test_features_buildFromTheOneTimersOwnMarks() {
        // The timer is one utterance's: marks fed in the engine's order
        // (segment, wake, ASR start, ASR result) produce exactly that
        // utterance's timings, and a second timer's marks never reach it.
        let clock = FakeMonotonicClock()
        let mine = RecognitionStageTimer(clock: clock)
        let other = RecognitionStageTimer(clock: clock)
        clock.setNow(0); mine.mark()                 // segment ready
        clock.setNow(0.010); other.mark(); other.mark()
        clock.setNow(0.020); mine.mark()             // wake result
        clock.setNow(0.030); mine.mark()             // ASR start
        clock.setNow(0.050); other.mark()
        clock.setNow(0.100); mine.mark()             // ASR result
        let timing = mine.build(wakeResult: "detected", confidenceMargin: nil,
                                listeningMode: "continuous", backend: "whisper")
        XCTAssertEqual(timing?.segmentToWakeMs ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(timing?.asrMs ?? -1, 70, accuracy: 0.001)
        XCTAssertEqual(timing?.segmentToAsrResultMs ?? -1, 100, accuracy: 0.001)
    }

    func test_timing_incompleteMarks_returnsNil() {
        let timer = RecognitionStageTimer(clock: FakeMonotonicClock())
        timer.mark()
        XCTAssertNil(timer.build(wakeResult: "detected", confidenceMargin: nil, listeningMode: "wake_word", backend: "whisper"))
    }
}
