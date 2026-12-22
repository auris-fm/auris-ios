import Foundation

/// Recovers the REAL capture sample rate when the buffer format label lies.
///
/// On a Bluetooth HFP route `AVAudioEngine` can stamp buffers with the node
/// format's rate (24 kHz measured on an iPhone with AirPods) while the
/// hardware actually yields a different number of frames per real second (16
/// kHz there). Resampling by the label then compressed every utterance
/// (24→16 shrank real 16 kHz audio to two-thirds of its length), which the VAD
/// passed on energy while the ASR decoded a single syllable.
///
/// The rule is deliberately conservative, so routes whose label is correct are
/// left bit-for-bit alone:
///
/// 1. Trust the label. A measured cadence that stays within 10% of the label
///    is stamp jitter, not a mismatch: the answer is the label.
/// 2. When the measured cadence is more than 10% off the label, snap to the
///    nearest standard capture rate (8k, 16k, 22.05k, 24k, 32k, 44.1k, 48k).
/// 3. Once decided, hold that answer for the rest of this tap's life.
///
/// The cadence is read from consecutive buffers' `AVAudioTime.hostTime` stamps
/// (frames per real second), independent of the possibly lying label. The
/// frames between the previous stamp and this one belong to the PREVIOUS
/// buffer, so the instantaneous rate pairs the previous buffer's frame count
/// with the stamp delta. The decision is taken from one stamp pair and held:
/// waiting for more buffers would leave the start of capture — where a wake
/// word sits — resampled at the wrong rate.
final class CaptureRateMonitor {
    /// Rates the snap may land on. The measured cadence is noise around one of
    /// these; snapping gives an exact ratio rather than an estimate.
    static let standardRates: [Double] = [8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
    /// How far the measured cadence must be from the label before the label is
    /// distrusted. Within this, the label wins (jitter only).
    static let mismatchTolerance = 0.10

    private let labeledRate: Double
    private var previousStampSeconds: Double?
    private var previousFrameCount: Int = 0
    private var decided: Double?

    init(labeledRate: Double) {
        self.labeledRate = labeledRate
    }

    /// The source rate the resampler must use for this buffer.
    ///
    /// - Parameters:
    ///   - frameCount: frames delivered in THIS buffer (attributed to the
    ///     interval that ENDS at this buffer's stamp).
    ///   - labeledRate: the rate this buffer's format claims.
    ///   - hostTime: the buffer's `AVAudioTime.hostTime` capture stamp; 0 when
    ///     host time is invalid on the route.
    func effectiveRate(frameCount: Int, labeledRate: Double, hostTime: UInt64) -> Double {
        if let decided { return decided }
        guard frameCount > 0, hostTime != 0 else { return labeledRate }
        let seconds = Self.hostSeconds(hostTime)
        guard seconds > 0 else { return labeledRate }
        defer {
            previousStampSeconds = seconds
            previousFrameCount = frameCount
        }
        guard let previous = previousStampSeconds else {
            // First buffer: nothing to measure against yet.
            return labeledRate
        }
        let delta = seconds - previous
        guard delta > 0.001 else { return labeledRate }
        // The audio between the two stamps is the PREVIOUS buffer's frames.
        let measured = Double(previousFrameCount) / delta
        guard measured > 0 else { return labeledRate }
        let offRatio = abs(measured - labeledRate) / labeledRate
        if offRatio <= Self.mismatchTolerance {
            // Jitter around a correct label: keep trusting the label.
            return labeledRate
        }
        let snapped = Self.standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }) ?? measured
        decided = snapped
        return snapped
    }

    /// Mach host-time stamps converted to seconds. `AVAudioTime.hostTime` is in
    /// `mach_absolute_time` units, whose tick length comes from the timebase.
    static func hostSeconds(_ hostTime: UInt64) -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(hostTime) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }
}
