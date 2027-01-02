import Combine
import XCTest
@testable import podcasts

/// The mic-level mapping step 3's wave breathes with: the frame RMS normalises
/// against full scale, then eases with fast attack and slow decay; no capture
/// means 0. Mirrors Android's VoiceControlMicLevel so the two platforms' waves
/// answer the same voice the same way.
final class MicLevelSmootherTests: XCTestCase {
    func test_noCapture_isZeroWhateverTheFrameSays() {
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 0.8, rms: 0.0915, capturing: false), 0)
    }

    func test_theRmsNormalisesAgainstFullScaleAndClips() {
        // Full scale matches Android's 4000 int16 RMS over int16 max: the energy
        // gate's speech bar sits at 1500 int16, and ~2.7x that means loud speech
        // reaches full swing without normal speech pinning the wave.
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 0, rms: 0, capturing: true), 0)
        // One tick eases half the way to the normalised raw level.
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 0, rms: 1000.0 / 32768.0, capturing: true), 0.125, accuracy: 0.0001)
        // Loud input clips at full scale.
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 0, rms: 8000.0 / 32768.0, capturing: true), 0.5, accuracy: 0.0001)
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 0.5, rms: 8000.0 / 32768.0, capturing: true), 0.75, accuracy: 0.0001)
    }

    func test_decayIsSlowerThanAttack() {
        // From full level with silence: a tenth of the gap per tick, not half.
        XCTAssertEqual(MicLevelSmoother.nextLevel(previous: 1.0, rms: 0, capturing: true), 0.9, accuracy: 0.0001)
    }
}

/// The wave's amplitude share step 3 draws: a quiet floor keeps a small visible
/// wave when silent, and the level drives the rest of the swing.
final class SetupWaveAmplitudeTests: XCTestCase {
    func test_quietFloorAndLevelDriveTheSwing() {
        XCTAssertEqual(setupWaveAmplitudeFraction(level: 0), 0.2, accuracy: 0.0001)
        XCTAssertEqual(setupWaveAmplitudeFraction(level: 1), 1.0, accuracy: 0.0001)
        XCTAssertEqual(setupWaveAmplitudeFraction(level: 0.5), 0.6, accuracy: 0.0001)
        // Out-of-range levels clamp.
        XCTAssertEqual(setupWaveAmplitudeFraction(level: -1), 0.2, accuracy: 0.0001)
        XCTAssertEqual(setupWaveAmplitudeFraction(level: 2), 1.0, accuracy: 0.0001)
    }
}
