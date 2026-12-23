import XCTest
import AVFAudio
@testable import podcasts

/// The route rule, driven from port types exactly as the spec's table states it.
///
/// Kept apart from the collector controls because this is the one decision the table
/// defines row by row, including the single row whose answer depends on the OUTPUT:
/// a USB microphone is `Isolated` only while playback is also on USB.
final class VoiceSharingRouteGateTests: XCTestCase {

    private func input(
        _ port: AVAudioSession.Port, uid: String? = "device-1", output: AVAudioSession.Port? = nil
    ) -> VoiceSharingCollector.SelectedInput {
        .init(port: port.rawValue, uid: uid, outputPort: output?.rawValue)
    }

    // MARK: - USB: the output decides

    /// A USB-C headset or adapter: microphone AND playback on USB. `Isolated`, so kept.
    func test_usbMicrophone_whoseOutputIsAlsoUsb_isKept() {
        XCTAssertTrue(
            VoiceSharingCollector.RouteGate.keeps(input(.usbAudio, output: .usbAudio)),
            "a USB mic with USB playback is a USB-C headset: Isolated")
    }

    /// A standalone USB microphone plugged into a machine playing through its speakers:
    /// the person's surroundings are audible to the mic and NOT to them. `Exposed`.
    func test_usbMicrophone_whoseOutputIsNotUsb_isDiscarded() {
        XCTAssertFalse(
            VoiceSharingCollector.RouteGate.keeps(input(.usbAudio, output: .builtInSpeaker)),
            "a USB mic with non-USB playback is Exposed")
        XCTAssertFalse(
            VoiceSharingCollector.RouteGate.keeps(input(.usbAudio, output: .headphones)),
            "wired headphone output does not make a USB mic Isolated")
        XCTAssertFalse(
            VoiceSharingCollector.RouteGate.keeps(input(.usbAudio, output: nil)),
            "no readable output fails closed rather than assuming the safe case")
    }

    // MARK: - The rows that do not depend on output

    func test_externalMicsWithoutAnOutputDependency_areKept() {
        for port: AVAudioSession.Port in [.headsetMic, .bluetoothHFP, .bluetoothLE, .carAudio] {
            XCTAssertTrue(
                VoiceSharingCollector.RouteGate.keeps(input(port)),
                "\(port.rawValue) is Isolated by port type alone")
        }
    }

    func test_deviceMicrophonesAndUnknownInputs_areDiscarded() {
        for port: AVAudioSession.Port in [.builtInMic, .builtInReceiver] {
            XCTAssertFalse(
                VoiceSharingCollector.RouteGate.keeps(input(port)), "\(port.rawValue) is Exposed")
        }
        XCTAssertFalse(VoiceSharingCollector.RouteGate.keeps(nil),
                       "an unidentifiable input fails closed")
    }

    /// The mid-speech rule compares the WHOLE identity, so an output change counts as a
    /// change: a USB mic whose playback moves off USB partway through is no longer the
    /// route the segment began on.
    func test_aUsbRouteWhoseOutputMoves_isNotEqual() {
        let usbHeadset = input(.usbAudio, output: .usbAudio)
        let usbMicOnly = input(.usbAudio, output: .builtInSpeaker)
        XCTAssertNotEqual(usbHeadset, usbMicOnly,
                          "playback moving off USB changes the route the segment began on")
    }
}
