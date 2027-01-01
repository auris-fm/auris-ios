import AVFoundation

/// Whether an external microphone is available to capture from right now: an external input
/// listed, or an external output that could carry one. Step 1's own read, NOT the voice gate's —
/// the gate's output hint also counts `.airPlay` (IOSAudioRouteMonitor), so the two can disagree.
enum ExternalMicrophoneProbe {
    static var isConnected: Bool {
        let session = AVAudioSession.sharedInstance()
        if session.availableInputs?.contains(where: { isExternal($0.portType) }) == true {
            return true
        }
        return session.currentRoute.outputs.contains { isExternalOutput($0.portType) }
    }

    /// The current route's inputs, with their port names.
    static var currentRouteInputs: [AudioPort] {
        return RealAudioSession().currentInputs
    }

    /// The line step 1 shows once an external microphone is connected: the connected input's
    /// `portName` from the current route's inputs ("AirPods · Connected"), or the generic
    /// "External microphone · Connected" when the route reports no external input name (spec:
    /// the app "shows its name when one connects").
    static func connectedTitle(for inputs: [AudioPort]) -> String {
        let name = inputs
            .first { isExternal($0.portType) }
            .map { $0.portName.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return name.isEmpty ? L10n.onboardingSetupHeadsetConnected : L10n.onboardingSetupHeadsetConnectedNamed(name)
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
