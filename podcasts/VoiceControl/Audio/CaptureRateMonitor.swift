import Foundation

/// Recovers the REAL capture sample rate when the buffer format label lies.
///
/// On Bluetooth HFP routes `AVAudioEngine` can deliver buffers stamped with the
/// node's format rate (e.g. 24 kHz) while the hardware actually yields a
/// different number of frames per real second (e.g. 16 kHz — measured: ~10
/// buffers/s of 1600 frames on Andrea's AirPods window). Resampling by the
/// labelled rate then compresses every utterance (24→16 shrank real 16 kHz
/// audio to two-thirds of its length), which the VAD passes on energy while the
/// ASR decodes a single syllable.
///
/// The truth lives in the buffers' own host-time cadence: frames delivered per
/// real second, read from consecutive `AVAudioTime.hostTime` stamps, which are
/// independent of the (possibly lying) format label. The monitor smooths that
/// instantaneous rate over buffers and answers the rate the resampler must
/// treat as the source. When a stamp is invalid (host time unavailable on the
/// route), the monitor answers whatever it has: the labelled rate before any
/// cadence is established, the recovered estimate after — never a fresh guess.
final class CaptureRateMonitor {
    /// The rate the format label claims. Also the answer until the first pair
    /// of host-time stamps establishes a cadence.
    private let labeledRate: Double
    /// Exponential smoothing factor for the per-buffer instantaneous rate.
    /// 0.25 keeps ~12 buffers (about a second of capture) of memory, enough to
    /// ride out single-buffer jitter without tracking a route change slowly.
    private let smoothing: Double
    private var estimate: Double
    private var previousHostSeconds: Double?

    init(labeledRate: Double, smoothing: Double = 0.25) {
        self.labeledRate = labeledRate
        self.smoothing = smoothing
        self.estimate = labeledRate
    }

    /// Mach host-time stamps converted to seconds. `AVAudioTime.hostTime` is in
    /// `mach_absolute_time` units, whose tick length comes from the timebase.
    static func hostSeconds(_ hostTime: UInt64) -> Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(hostTime) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// The rate the NEXT resample of a buffer with this frame count should use
    /// as its source rate, in Hz.
    ///
    /// - Parameters:
    ///   - frameCount: frames actually delivered in this buffer.
    ///   - labeledRate: the rate the buffer's format claims.
    ///   - hostTime: the buffer's `AVAudioTime.hostTime` capture stamp. A zero
    ///     stamp (host time invalid on the route) leaves the estimate where it
    ///     is and returns it.
    func effectiveRate(frameCount: Int, labeledRate: Double, hostTime: UInt64) -> Double {
        guard frameCount > 0 else { return estimate }
        let seconds = Self.hostSeconds(hostTime)
        guard seconds > 0 else { return estimate }
        defer { previousHostSeconds = seconds }
        guard let previous = previousHostSeconds, seconds > previous else {
            // First buffer (or a non-advancing stamp): nothing measurable yet.
            estimate = labeledRate
            return estimate
        }
        let delta = seconds - previous
        guard delta > 0.001 else { return estimate }
        let instantaneous = Double(frameCount) / delta
        estimate = estimate + smoothing * (instantaneous - estimate)
        return estimate
    }

    /// Clears the cadence memory. Call on capture restart, so a new session's
    /// stamps are never differenced against the previous session's.
    func reset() {
        previousHostSeconds = nil
        estimate = labeledRate
    }
}
