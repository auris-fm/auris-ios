import AVFoundation

/// Whether an external microphone is available to capture from right now, read the same way the
/// voice gate reads it: an external input listed, or an external output that could carry one.
enum ExternalMicrophoneProbe {
    static var isConnected: Bool {
        let session = AVAudioSession.sharedInstance()
        if session.availableInputs?.contains(where: { isExternal($0.portType) }) == true {
            return true
        }
        return session.currentRoute.outputs.contains { isExternalOutput($0.portType) }
    }

    private static func isExternal(_ type: AVAudioSession.Port) -> Bool {
        switch type {
        case .headsetMic, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio:
            return true
        default:
            return false
        }
    }

    private static func isExternalOutput(_ type: AVAudioSession.Port) -> Bool {
        switch type {
        case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio:
            return true
        default:
            return false
        }
    }
}
