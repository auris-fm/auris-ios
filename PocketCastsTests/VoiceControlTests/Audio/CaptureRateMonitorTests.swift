import AVFoundation
import XCTest
@testable import podcasts

/// The Bluetooth HFP capture-rate defect: the engine labels buffers with the
/// node's format rate (24 kHz measured on Andrea's AirPods window) while the
/// hardware delivers 16 kHz frames per real second. Resampling by the label
/// compresses every utterance to two-thirds of its length — the VAD still
/// passes on energy and the ASR decodes a single syllable.
///
/// The recovery reads the real rate from the buffers' own host-time cadence
/// (`AVAudioTime.hostTime`, independent of the label) and feeds THAT to the
/// resampler.
final class CaptureRateMonitorTests: XCTestCase {
    private let nanosecondsPerSecond = 1_000_000_000.0

    /// Twenty 1600-frame buffers arriving every 0.1 s of host time are 16 kHz
    /// audio, whatever the label says. After the settle window the monitor must
    /// answer ≈16 kHz; the pass-through (label) behaviour answers 24 kHz and is
    /// what the red run fails on.
    func test_effectiveRate_recoversTheRealRateWhenTheFormatLabelLies() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        let frameCount = 1600
        let realIntervalSeconds = 0.1 // 1600 frames per 0.1 s = 16 kHz real
        var host = Self.hostTime(seconds: 1.0)
        var rate = 24_000.0
        for _ in 0..<20 {
            host += Self.hostTime(seconds: realIntervalSeconds)
            rate = monitor.effectiveRate(frameCount: frameCount, labeledRate: 24_000, hostTime: host)
        }
        XCTAssertEqual(rate, 16_000, accuracy: 800,
                       "buffers of \(frameCount) frames every \(realIntervalSeconds)s are 16 kHz; got \(rate)")
    }

    /// The recovered rate must be stable against single-buffer timing jitter:
    /// one buffer arriving late must not drag the estimate materially away
    /// from the steady cadence.
    func test_effectiveRate_absorbsSingleBufferJitter() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 2.0)
        var rate = 24_000.0
        for i in 0..<30 {
            let interval = i == 15 ? 0.5 : 0.1 // one late buffer
            host += Self.hostTime(seconds: interval)
            rate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        XCTAssertEqual(rate, 16_000, accuracy: 1_500,
                       "a single late buffer must not derail the estimate; got \(rate)")
    }

    /// A route change (capture restart) clears the cadence memory: stamps from
    /// the new session must never be differenced against the old session's.
    func test_reset_clearsTheCadenceMemory() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 3.0)
        for _ in 0..<20 {
            host += Self.hostTime(seconds: 0.1)
            _ = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        monitor.reset()
        let afterReset = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host + Self.hostTime(seconds: 0.1))
        XCTAssertEqual(afterReset, 24_000, accuracy: 0.5,
                       "after reset, with no pair of stamps yet, the answer is the label")
    }

    /// When host time is unavailable on the route (zero stamp), the monitor
    /// must not guess: with no cadence established it answers the labelled
    /// rate (the pre-fix behaviour); once a cadence IS established it keeps
    /// the recovered estimate rather than regressing to the label.
    func test_effectiveRate_fallsBackToTheLabelWhenHostTimeIsUnavailable() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        // No stamps yet: an invalid stamp answers the label.
        let before = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: 0)
        XCTAssertEqual(before, 24_000, accuracy: 0.5)
        var host = Self.hostTime(seconds: 4.0)
        for _ in 0..<10 {
            host += Self.hostTime(seconds: 0.1)
            _ = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        // Cadence established: an invalid stamp keeps the recovered estimate.
        let after = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: 0)
        XCTAssertEqual(after, 16_000, accuracy: 800,
                       "an invalid stamp must keep the recovered estimate, not regress to the label; got \(after)")
    }

    /// Duration is the observable that matters: a second of real speech
    /// resampled from the RECOVERED rate comes out as a second at 16 kHz. The
    /// label-rate path (the defect) emits only two-thirds of it. Uses the
    /// production resampler via a capture instance, exactly as the tap does.
    func test_resamplingFromTheRecoveredRatePreservesUtteranceDuration() {
        let monitor = CaptureRateMonitor(labeledRate: 24_000)
        var host = Self.hostTime(seconds: 5.0)
        var sourceRate = 24_000.0
        for _ in 0..<30 {
            host += Self.hostTime(seconds: 0.1)
            sourceRate = monitor.effectiveRate(frameCount: 1600, labeledRate: 24_000, hostTime: host)
        }
        let capture = NativeAudioCapture()
        // Two real seconds of audio: 20 buffers of 1600 frames at a 0.1 s cadence.
        var resampled: [Float] = []
        for _ in 0..<20 {
            let buffer = [Float](repeating: 0.25, count: 1600)
            if abs(sourceRate - 16_000) < 1 {
                resampled.append(contentsOf: buffer)
            } else {
                resampled.append(contentsOf: capture.resampleForTesting(buffer, from: sourceRate, to: 16_000))
            }
        }
        XCTAssertEqual(Double(resampled.count), 32_000, accuracy: 1_600,
                       "2 s of speech must resample to ≈2 s at 16 kHz; got \(resampled.count) samples (\(Double(resampled.count)/16_000.0)s)")
    }

    private static func hostTime(seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nsPerTick = Double(timebase.numer) / Double(timebase.denom)
        return UInt64((seconds * 1_000_000_000) / nsPerTick)
    }
}
