import Foundation

/// The level mapping step 3's wave breathes with: the frame RMS normalises against full scale,
/// then eases with fast attack and slow decay. Mirrors Android's `VoiceControlMicLevel` so both
/// platforms' waves answer the same voice the same way.
enum MicLevelSmoother {
    /// The float-domain RMS that maps to a full-scale level. Android's full scale is 4000 int16
    /// RMS (the energy gate's speech bar sits at 1500 int16; about 2.7x that means loud speech
    /// reaches full swing without normal speech pinning the wave) over the 32768 int16 maximum,
    /// which is this value in the 16 kHz Float capture domain.
    static let fullScaleRMS: Float = 4000.0 / 32768.0

    /// Attack: half the remaining gap per tick — the wave rises in ~2 ticks.
    static let attack = 0.5

    /// Decay: a tenth of the gap per tick — the wave falls over ~0.3–0.5 s.
    static let decay = 0.1

    /// The next smoothed level: normalise the frame RMS against full scale, then ease towards it
    /// (fast up, slow down). No capture means 0, whatever the frame said.
    static func nextLevel(previous: Double, rms: Float, capturing: Bool) -> Double {
        guard capturing else { return 0 }
        let raw = Double(min(max(rms / fullScaleRMS, 0), 1))
        let alpha = raw > previous ? attack : decay
        return min(max(previous + (raw - previous) * alpha, 0), 1)
    }
}

/// The share of the wave's swing a level drives: a quiet floor keeps a small visible wave when
/// silent, and the level drives the rest (Android's `SETUP_WAVE_QUIET_FLOOR`).
func setupWaveAmplitudeFraction(level: Double) -> Double {
    let quietFloor = 0.2
    return quietFloor + min(max(level, 0), 1) * (1 - quietFloor)
}
