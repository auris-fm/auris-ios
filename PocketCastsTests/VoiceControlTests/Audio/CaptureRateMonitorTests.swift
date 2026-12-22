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
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 1.0)
        var rate = 24_000.0
        for _ in 0..<2 {
            host += Self.hostTime(seconds: 0.1)
            rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        XCTAssertEqual(rate, 16_000, "1600 frames per 0.1 s is 16 kHz; got \(rate)")
    }

    /// Once decided, the answer holds even if later stamps are noisy or
    /// invalid — no oscillation after the snap.
    func test_effectiveRate_holdsTheDecisionOnceMade() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 2.0)
        for _ in 0..<2 {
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
        let monitor = CaptureRateMonitor(labeledRate: 48_000)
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
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        let first = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: Self.hostTime(seconds: 4.0))
        XCTAssertEqual(first, 24_000)
        let invalid = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: 0)
        XCTAssertEqual(invalid, 24_000)
    }

    /// The frames between two stamps belong to the PREVIOUS buffer, so with
    /// varying buffer sizes the rate pairs the previous frame count with the
    /// stamp delta.
    func test_effectiveRate_attributesTheIntervalToThePreviousBuffersFrames() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        let t0 = Self.hostTime(seconds: 5.0)
        // Buffer 1: 1600 frames at t0 (establishes the stamp).
        _ = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: t0)
        // Buffer 2: 3200 frames, 0.1 s after t0 → its 0.1 s interval carries
        // buffer 1's 1600 frames = 16 kHz (label 24k is >10% off → snap).
        let rate = monitor.effectiveRate(frameCount: 3200, labeledRate: 24_000, hostTime: t0 + Self.hostTime(seconds: 0.1))
        XCTAssertEqual(rate, 16_000, "the interval belongs to the previous buffer's 1600 frames")
    }

    // MARK: - Conversion through the production step

    /// A 24 kHz label with a 16 kHz cadence: the decision is taken from the
    /// first stamp pair, so the first second is at most one buffer short — not
    /// a compressed second of ramp.
    func test_convertBuffer_labelLies_thenEveryBufferKeepsItsDurationIncludingTheFirstSecond() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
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
            // On the snap buffer the label still governs this one conversion
            // (the decision is made FROM its stamp); from then on 16 kHz output.
            if i > 0 {
                XCTAssertEqual(out.count, frames, "buffer \(i) already at 16 kHz: no resample")
            }
            total += out.count
        }
        // The first buffer is resampled at the wrong (label) rate at worst; the
        // remaining nine are exact. So the loss is bounded by one buffer, not a
        // compressed first second.
        XCTAssertEqual(Double(total), Double(10 * frames), accuracy: Double(frames))
    }

    /// A correctly labelled 48 kHz stream with jitter: every buffer resamples
    /// at exactly 48000→16000, so the output length is exactly frames/3.
    func test_convertBuffer_correctlyLabelled48k_resamplesAtExactlyTheLabel() {
        let capture = NativeAudioCapture()
        let monitor = CaptureRateMonitor(labeledRate: 48_000)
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
        let monitor = CaptureRateMonitor(labeledRate: 16_000)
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
        let firstMonitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 40.0)
        for _ in 0..<5 {
            host += Self.hostTime(seconds: 0.1)
            _ = capture.convertBuffer([Float](repeating: 0.25, count: 1600), labeledRate: 24_000, hostTime: host, monitor: firstMonitor)
        }
        // Second install gets its OWN monitor, as `start()` creates one per tap.
        let secondMonitor = CaptureRateMonitor(labeledRate: 24_000)
        // Its first buffer is 3200 frames labelled 24 kHz, stamped 0.1 s after
        // the previous (first-install) stamp: if the old stamp leaked in, this
        // would measure 1600/0.1 = 16 kHz and snap. A fresh monitor has no
        // previous stamp, so it answers the label.
        let leakedStamp = host + Self.hostTime(seconds: 0.1)
        XCTAssertEqual(secondMonitor.effectiveRate(frameCount: 3200, labeledRate: 24_000, hostTime: leakedStamp), 24_000)
    }

    private static func hostTime(seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nsPerTick = Double(timebase.numer) / Double(timebase.denom)
        return UInt64((seconds * 1_000_000_000) / nsPerTick)
    }
}
