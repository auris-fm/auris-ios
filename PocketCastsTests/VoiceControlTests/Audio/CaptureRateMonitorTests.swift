import AVFoundation
import XCTest
@testable import podcasts

/// The Bluetooth HFP capture-rate defect: the engine labels buffers with the
/// node's format rate (24 kHz measured on an iPhone with AirPods) while the
/// hardware delivers 16 kHz frames per real second. Resampling by the label
/// compresses every utterance to two-thirds of its length — the VAD still
/// passes on energy and the ASR decodes a single syllable.
///
/// The rule: trust the label unless the measured cadence is more than 10% off,
/// then snap to the nearest standard rate and hold. Routes with a correct
/// label stay bit-for-bit as before. Every conversion test goes through
/// `NativeAudioCapture.convertBuffer` — the function the tap calls.
final class CaptureRateMonitorTests: XCTestCase {

    // MARK: - Rate decision

    /// 1600-frame buffers every 0.1 s of host time are 16 kHz audio, whatever
    /// the label says. After the first stamp pair the monitor answers exactly
    /// 16 kHz (the snapped standard rate), not an estimate.
    func test_effectiveRate_snapsToTheStandardRateWhenTheLabelLies() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 1.0)
        var rate = 24_000.0
        // Buffer 1 only establishes the first stamp; the decision needs 3
        // agreeing pairs, so buffers 2-3 stay on the label and buffer 4 snaps.
        for i in 0..<4 {
            host += Self.hostTime(seconds: 0.1)
            rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
            if i < 3 { XCTAssertEqual(rate, 24_000, "label until the third agreeing pair; buffer \(i)") }
        }
        XCTAssertEqual(rate, 16_000, "1600 frames per 0.1 s is 16 kHz; got \(rate)")
    }

    /// Once decided, the answer holds even if later stamps are noisy or
    /// invalid — no oscillation after the snap.
    func test_effectiveRate_holdsTheDecisionOnceMade() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 2.0)
        for _ in 0..<4 {
            host += Self.hostTime(seconds: 0.1)
            _ = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        // A later pair with a wild delta and an invalid stamp must not move it.
        let noisy = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host + Self.hostTime(seconds: 0.003))
        let invalid = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: 0)
        XCTAssertEqual(noisy, 16_000)
        XCTAssertEqual(invalid, 16_000)
    }

    /// A correctly labelled stream with realistic stamp jitter never snaps: the
    /// label wins, so the working routes are untouched.
    func test_effectiveRate_keepsTheLabelUnderRealisticJitter() {
        let monitor = CaptureRateMonitor()
        let jitter: [Double] = [0.1004, 0.0992, 0.1008, 0.0997, 0.1001, 0.0994, 0.1006, 0.0999]
        var host = Self.hostTime(seconds: 3.0)
        for i in 0..<40 {
            let interval = 0.1 + (jitter[i % jitter.count] - 0.1) * 5 // up to ~±0.5% per buffer
            host += Self.hostTime(seconds: interval)
            let rate = monitor.effectiveRate(frameCount: 4800, labeledRate: 48_000, hostTime: host)
            XCTAssertEqual(rate, 48_000, "jitter around a correct label must keep the label; got \(rate) at buffer \(i)")
        }
    }

    /// With no cadence yet (first buffer) or an invalid stamp, the label is
    /// the answer — the pre-fix behaviour.
    func test_effectiveRate_answersTheLabelUntilACadenceExists() {
        let monitor = CaptureRateMonitor()
        let first = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: Self.hostTime(seconds: 4.0))
        XCTAssertEqual(first, 24_000)
        let invalid = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: 0)
        XCTAssertEqual(invalid, 24_000)
    }

    /// The frames between two stamps belong to the PREVIOUS buffer, so the
    /// rate pairs the previous frame count with the stamp delta.
    ///
    /// Part 1: alternating 1600/3200 buffers 0.1 s apart under a 24 kHz label
    /// measure 16k / 32k alternately and never collect three agreeing pairs —
    /// no decision, the label stands. (Own-frame pairing would measure the
    /// opposite and still not decide, so this pins the alternation itself.)
    ///
    /// Part 2: one size change — three 1600-frame buffers followed by 3200-
    /// frame buffers at 0.1 s. The pair ending at the FIRST 3200-frame buffer
    /// carries the previous 1600 frames over 0.1 s = 16 kHz (own-frame pairing
    /// would give 32 kHz), and the decision then holds 16 kHz.
    func test_effectiveRate_attributesTheIntervalToThePreviousBuffersFrames() {
        let alternating = CaptureRateMonitor()
        let step = Self.hostTime(seconds: 0.1)
        var stamp = Self.hostTime(seconds: 5.0)
        let sizes = [1600, 3200, 1600, 3200, 1600, 3200]
        _ = alternating.effectiveRate(frameCount: sizes[0], labeledRate: 24_000, hostTime: stamp)
        var last = 24_000.0
        for i in 1..<sizes.count {
            stamp += step
            last = alternating.effectiveRate(frameCount: sizes[i], labeledRate: 24_000, hostTime: stamp)
        }
        XCTAssertEqual(last, 24_000, "alternating sizes never agree on a snapped rate")

        let sized = CaptureRateMonitor()
        var t = Self.hostTime(seconds: 6.0)
        var rate = 24_000.0
        for _ in 0..<3 { // 1600-frame buffers: 16 kHz cadence (1600 / 0.1 s)
            t += step
            rate = sized.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: t)
        }
        XCTAssertEqual(rate, 24_000, "two agreeing pairs so far, not yet three")
        // The size change. The pair ending here carries the previous 1600
        // frames over 0.1 s = 16 kHz — the third agreeing pair, so it decides
        // 16 kHz. Own-frame pairing would read 3200 / 0.1 = 32 kHz instead.
        t += step
        rate = sized.effectiveRate(frameCount: 3200, labeledRate: 24_000, hostTime: t)
        XCTAssertEqual(rate, 16_000, "the pair ending at the first 3200-frame buffer measures the previous 1600 frames = 16 kHz")
    }

    // MARK: - Conversion through the production step

    /// A 24 kHz label with a 16 kHz cadence: the decision is taken from the
    /// third agreeing pair, so at most 2-3 buffers of the first second are
    /// resampled at the wrong ratio — never a whole compressed second.
    func test_convertBuffer_labelLies_thenEveryBufferKeepsItsDurationIncludingTheFirstSecond() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor()
        let frames = 1600 // 0.1 s at the real 16 kHz
        var host = Self.hostTime(seconds: 10.0)
        var total = 0
        for i in 0..<10 {
            host += Self.hostTime(seconds: 0.1) // 20 buffers/s of 1600 = 16 kHz real
            let out = capture.convertBuffer(
                [Float](repeating: 0.25, count: frames),
                labeledRate: 24_000,
                hostTime: host,
                monitor: monitor
            )
            // The first three buffers are still resampled at the label (the
            // decision needs 3 agreeing pairs); from buffer 4 on the output is
            // at 16 kHz and needs no resample.
            if i >= 3 {
                XCTAssertEqual(out.count, frames, "buffer \(i) already at 16 kHz: no resample")
            } else {
                XCTAssertEqual(out.count, Int(Double(frames) * 16.0 / 24.0), "buffer \(i) still at the label rate")
            }
            total += out.count
        }
        // The loss is bounded by the three pre-decision buffers, never a
        // compressed second.
        XCTAssertEqual(Double(total), Double(10 * frames), accuracy: Double(3 * frames))
    }

    /// A correctly labelled 48 kHz stream with jitter: every buffer resamples
    /// at exactly 48000→16000, so the output length is exactly frames/3.
    func test_convertBuffer_correctlyLabelled48k_resamplesAtExactlyTheLabel() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor()
        let frames = 4800 // 0.1 s at 48 kHz
        let jitter: [Double] = [0.1003, 0.0996, 0.1007, 0.0994]
        var host = Self.hostTime(seconds: 20.0)
        for i in 0..<20 {
            host += Self.hostTime(seconds: 0.1 + (jitter[i % jitter.count] - 0.1) * 4)
            let out = capture.convertBuffer(
                [Float](repeating: 0.25, count: frames),
                labeledRate: 48_000,
                hostTime: host,
                monitor: monitor
            )
            XCTAssertEqual(out.count, frames / 3, "48 kHz → 16 kHz is exactly one third at buffer \(i); got \(out.count)")
        }
    }

    /// A correctly labelled 16 kHz stream passes through untouched: output
    /// identical to the input.
    func test_convertBuffer_correctlyLabelled16k_passesThroughIdentical() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 30.0)
        let input: [Float] = (0..<1600).map { Float($0) / 1600 }
        host += Self.hostTime(seconds: 0.1)
        let first = capture.convertBuffer(input, labeledRate: 16_000, hostTime: host, monitor: monitor)
        host += Self.hostTime(seconds: 0.1)
        let second = capture.convertBuffer(input, labeledRate: 16_000, hostTime: host, monitor: monitor)
        XCTAssertEqual(first, input)
        XCTAssertEqual(second, input)
    }

    /// Two installs in a row: the second tap's first buffers must never see the
    /// first tap's stamps — a fresh monitor per install holds by construction.
    func test_freshMonitorPerInstall_secondTapsFirstBuffersNeverSeeTheFirstTapsStamps() {
        let capture = NativeAudioCapture()
        // First install: a mislabelled HFP stream decides 16 kHz.
        let firstMonitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 40.0)
        for _ in 0..<6 {
            host += Self.hostTime(seconds: 0.1)
            _ = capture.convertBuffer([Float](repeating: 0.25, count: 1600), labeledRate: 24_000, hostTime: host, monitor: firstMonitor)
        }
        // Second install gets its OWN monitor, as `start()` creates one per tap.
        let secondMonitor = CaptureRateMonitor()
        // Its first buffer is 3200 frames labelled 24 kHz, stamped 0.1 s after
        // the previous (first-install) stamp: if the old stamp leaked in, this
        // would measure 1600/0.1 = 16 kHz and snap. A fresh monitor has no
        // previous stamp, so it answers the label.
        let leakedStamp = host + Self.hostTime(seconds: 0.1)
        XCTAssertEqual(secondMonitor.effectiveRate(frameCount: 3200, labeledRate: 24_000, hostTime: leakedStamp), 24_000)
    }

    // MARK: - Round 2: K agreeing pairs, implausible pairs skipped, label resets

    /// One burst pair (buffers delivered back to back, ~3 ms delta) on a
    /// correctly labelled stream must not decide anything: a 1600-frame
    /// buffer over 3 ms measures ~533 kHz, which would snap a correct route
    /// to 48 kHz and hold it. The label keeps winning on every buffer.
    func test_burstPairOnACorrectRoute_doesNotSnap() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 11.0)
        // Steady correct cadence first.
        for _ in 0..<5 {
            host += Self.hostTime(seconds: 0.1)
            _ = capture.convertBuffer([Float](repeating: 0.25, count: 4800), labeledRate: 48_000, hostTime: host, monitor: monitor)
        }
        // The burst: next buffer only 3 ms later.
        host += Self.hostTime(seconds: 0.003)
        let afterBurst = capture.convertBuffer([Float](repeating: 0.25, count: 4800), labeledRate: 48_000, hostTime: host, monitor: monitor)
        XCTAssertEqual(afterBurst.count, 1600, "burst pair must not snap a correct 48 kHz route; got \(afterBurst.count) (1600 expected)")
        // Back to steady: still the label, still exact.
        host += Self.hostTime(seconds: 0.1)
        let after = capture.convertBuffer([Float](repeating: 0.25, count: 4800), labeledRate: 48_000, hostTime: host, monitor: monitor)
        XCTAssertEqual(after.count, 1600)
    }

    /// One gap pair (an IO stall, ~0.5 s delta) on a correctly labelled 16 kHz
    /// stream must not snap it to 8 kHz.
    func test_gapPairOnACorrectRoute_doesNotSnap() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 12.0)
        for _ in 0..<5 {
            host += Self.hostTime(seconds: 0.1)
            _ = capture.convertBuffer([Float](repeating: 0.25, count: 1600), labeledRate: 16_000, hostTime: host, monitor: monitor)
        }
        host += Self.hostTime(seconds: 0.5) // the stall
        let during = capture.convertBuffer([Float](repeating: 0.25, count: 1600), labeledRate: 16_000, hostTime: host, monitor: monitor)
        XCTAssertEqual(during, [Float](repeating: 0.25, count: 1600), "gap pair must keep the correct 16 kHz label")
        host += Self.hostTime(seconds: 0.1)
        let after = capture.convertBuffer([Float](repeating: 0.25, count: 1600), labeledRate: 16_000, hostTime: host, monitor: monitor)
        XCTAssertEqual(after, [Float](repeating: 0.25, count: 1600))
    }

    /// A mislabelled stream needs K=3 AGREEING pairs (all >10% off and
    /// snapping to the same standard rate) before the snap holds. One stray
    /// pair — or pairs that disagree — does not decide.
    func test_mislabelledStream_needsThreeAgreeingPairs_beforeTheSnapHolds() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 13.0)
        // Pair 1: mismatching (16 kHz cadence).
        host += Self.hostTime(seconds: 0.1)
        var rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        XCTAssertEqual(rate, 24_000, "one pair must not decide")
        // Pair 2: a stray burst (implausible delta) — must be skipped, and it
        // must reset the streak.
        host += Self.hostTime(seconds: 0.003)
        rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        XCTAssertEqual(rate, 24_000, "an implausible pair must not count toward the decision")
        // Pairs 2-4: three consecutive agreeing mismatches — the third decides.
        for i in 0..<3 {
            host += Self.hostTime(seconds: 0.1)
            rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
            if i < 2 {
                XCTAssertEqual(rate, 24_000, "only the third agreeing pair decides; buffer \(i)")
            } else {
                XCTAssertEqual(rate, 16_000, "three agreeing pairs decide the snap")
            }
        }
    }

    /// Three consecutive pairs within tolerance hold the LABEL, so measuring
    /// stops on correct routes.
    func test_threeAgreeingLabelPairs_holdTheLabel() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 14.0)
        for _ in 0..<3 {
            host += Self.hostTime(seconds: 0.1)
            let rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 16_000, hostTime: host)
            XCTAssertEqual(rate, 16_000)
        }
        // Held: even a later wild stamp cannot move a held decision.
        host += Self.hostTime(seconds: 0.003)
        XCTAssertEqual(monitor.effectiveRate(frameCount: 1600, labeledRate: 16_000, hostTime: host), 16_000)
    }

    /// A decision belongs to the label it was made for: a later buffer with a
    /// DIFFERENT label starts the monitor over rather than applying a ratio
    /// decided for another label.
    func test_labelChange_startsOver() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 15.0)
        for _ in 0..<3 {
            host += Self.hostTime(seconds: 0.1)
            _ = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        // Decided (16 kHz, for the 24 kHz label). Now the format changes to a
        // correct 48 kHz label with a real 48 kHz cadence.
        for i in 0..<4 {
            host += Self.hostTime(seconds: 0.1)
            let rate = monitor.effectiveRate(frameCount: 4800, labeledRate: 48_000, hostTime: host)
            XCTAssertEqual(rate, 48_000, "the old 16 kHz decision must not govern a 48 kHz label (buffer \(i))")
        }
    }

    /// An invalid stamp breaks the chain: with every other stamp invalid, the
    /// next valid pair spans two buffers but carries one buffer's frames, which
    /// measures half the real rate — 0.5x the label, just inside the old
    /// non-strict band. A correct 48 kHz stream must keep 48k throughout.
    func test_alternatingInvalidStampsOnACorrectRoute_keepTheLabel() {
        let monitor = CaptureRateMonitor()
        var host = Self.hostTime(seconds: 16.0)
        var rate = 48_000.0
        for i in 0..<12 {
            host += Self.hostTime(seconds: 0.1)
            let stamp: UInt64 = i % 2 == 1 ? 0 : host
            rate = monitor.effectiveRate(frameCount: 4800, labeledRate: 48_000, hostTime: stamp)
            XCTAssertEqual(rate, 48_000, "alternating invalid stamps must keep the label (buffer \(i)); got \(rate)")
        }
    }

    private static func hostTime(seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nsPerTick = Double(timebase.numer) / Double(timebase.denom)
        return UInt64((seconds * 1_000_000_000) / nsPerTick)
    }
}
