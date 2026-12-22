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
/// 1. Trust the label. Pairs whose measured cadence stays within 10% of the
///    label are stamp jitter; three agreeing pairs hold the LABEL for good and
///    measuring stops.
/// 2. A pair whose delta is implausible for a buffer this size (a burst after
///    a hitch, a long gap after an IO stall) is skipped and breaks any streak —
///    it never decides.
/// 3. Three consecutive pairs that all sit >10% off the label and snap to the
///    same standard capture rate (8k, 16k, 22.05k, 24k, 32k, 44.1k, 48k)
///    decide: snap to it and hold it for the rest of this tap's life.
/// 4. A decision belongs to the label it was made for. A later buffer with a
///    different label starts the monitor over instead of applying a ratio
///    decided for another label.
///
/// The cadence is read from consecutive buffers' `AVAudioTime.hostTime` stamps
/// (frames per real second), independent of the possibly lying label. The
/// frames between the previous stamp and this one belong to the PREVIOUS
/// buffer, so the instantaneous rate pairs the previous buffer's frame count
/// with the stamp delta. The delay is deliberate: 3 × 0.1 s bounds the error
/// to a few buffers' worth of wrong ratio, whereas a single stray pair
/// deciding for the tap's whole life would corrupt a healthy route.
final class CaptureRateMonitor {
    /// Rates the snap may land on. The measured cadence is noise around one of
    /// these; snapping gives an exact ratio rather than an estimate.
    static let standardRates: [Double] = [8_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
    /// How far the measured cadence must be from the label before the label is
    /// distrusted. Within this, the label wins (jitter only).
    static let mismatchTolerance = 0.10
    /// Consecutive agreeing pairs needed to fix a decision (either the label
    /// or a snapped rate).
    static let requiredAgreeingPairs = 3

    private var previousStampSeconds: Double?
    private var previousFrameCount: Int = 0
    /// The label the current streak is evidence for; a label change resets
    /// the monitor so a decision never outlives its label.
    private var streakLabel: Double?
    /// Candidate rate this streak agrees on: the buffer's label for
    /// within-tolerance pairs, or the snapped standard rate for mismatches.
    private var streakDecision: Double?
    private var streakCount: Int = 0
    private var decided: (rate: Double, label: Double)?

    /// The source rate the resampler must use for this buffer.
    ///
    /// - Parameters:
    ///   - frameCount: frames delivered in THIS buffer (attributed to the
    ///     interval that ENDS at this buffer's stamp).
    ///   - labeledRate: the rate this buffer's format claims.
    ///   - hostTime: the buffer's `AVAudioTime.hostTime` capture stamp; 0 when
    ///     host time is invalid on the route.
    func effectiveRate(frameCount: Int, labeledRate: Double, hostTime: UInt64) -> Double {
        if let decided {
            if decided.label == labeledRate { return decided.rate }
            resetForLabelChange()
        }
        guard frameCount > 0, hostTime != 0 else {
            // An invalid stamp (or an empty buffer) gives us nothing to measure
            // from; it must also break the chain, or the next valid pair would
            // span two buffers while counting only one buffer's frames and
            // measure about half the real rate.
            breakChain()
            return labeledRate
        }
        let seconds = Self.hostSeconds(hostTime)
        guard seconds > 0 else {
            breakChain()
            return labeledRate
        }
        defer {
            previousStampSeconds = seconds
            previousFrameCount = frameCount
        }
        guard let previous = previousStampSeconds else {
            // First buffer: nothing to measure against yet.
            return labeledRate
        }
        let delta = seconds - previous
        // The audio between the two stamps is the PREVIOUS buffer's frames.
        let measured = Double(previousFrameCount) / delta
        guard delta > 0, measured > 0, isPlausible(measured: measured, labeledRate: labeledRate) else {
            // A burst or a stall: no evidence either way, and it breaks the
            // streak so a single wild pair never accumulates toward a snap.
            streakCount = 0
            streakDecision = nil
            streakLabel = labeledRate
            return labeledRate
        }
        let offRatio = abs(measured - labeledRate) / labeledRate
        let candidate: Double
        if offRatio <= Self.mismatchTolerance {
            candidate = labeledRate
        } else {
            candidate = Self.standardRates.min(by: { abs($0 - measured) < abs($1 - measured) }) ?? measured
        }
        if streakDecision == candidate, streakLabel == labeledRate {
            streakCount += 1
        } else {
            streakDecision = candidate
            streakLabel = labeledRate
            streakCount = 1
        }
        if streakCount >= Self.requiredAgreeingPairs {
            decided = (rate: candidate, label: labeledRate)
            return candidate
        }
        return labeledRate
    }

    /// Is this measured cadence a believable rate for a buffer delivered at
    /// `labeledRate`? A buffered burst can put two stamps milliseconds apart
    /// (measured in the hundreds of kHz) and an interrupted IO cycle can put
    /// them half a second apart (measured far below any capture rate). Such a
    /// pair says nothing about the route's rate label: the true rate can
    /// differ from the label by a factor of a few at most (24k label / 16k
    /// real is 1.5×), so anything outside a 2× band around the label is noise.
    private func isPlausible(measured: Double, labeledRate: Double) -> Bool {
        measured > labeledRate * 0.5 && measured < labeledRate * 2.0
    }

    /// Drop the previous stamp and any partial streak: the next buffer starts
    /// a fresh pair (its decision, if any, is measured from scratch).
    private func breakChain() {
        previousStampSeconds = nil
        previousFrameCount = 0
        streakCount = 0
        streakDecision = nil
    }

    private func resetForLabelChange() {
        previousStampSeconds = nil
        previousFrameCount = 0
        streakLabel = nil
        streakDecision = nil
        streakCount = 0
        decided = nil
    }

    /// Mach host-time stamps converted to seconds. `AVAudioTime.hostTime` is in
    /// `mach_absolute_time` units, whose tick length comes from the timebase,
    /// read once (it is a constant of the boot, and this runs per buffer on
    /// the audio thread).
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    static func hostSeconds(_ hostTime: UInt64) -> Double {
        Double(hostTime) * secondsPerTick
    }
}
