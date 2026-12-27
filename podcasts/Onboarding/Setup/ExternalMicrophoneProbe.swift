import AVFoundation

/// Whether an external microphone is available to capture from right now, read the same way the
/// voice gate reads it: an external input listed, or an external output that could carry one.
enum ExternalMicrophoneProbe {
    #if DEBUG
    /// Developer capture override: when this key is set, the probe reports a connected
    /// headset microphone under the given name instead of reading the real route, so step 2
    /// can be reached on hardware with no external microphone attached.
    static let debugConnectedNameKey = "onboarding_setup_debug_mic_name"
    #endif

    static var isConnected: Bool {
        #if DEBUG
        if debugConnectedName != nil { return true }
        #endif
        let session = AVAudioSession.sharedInstance()
        if session.availableInputs?.contains(where: { isExternal($0.portType) }) == true {
            return true
        }
        return session.currentRoute.outputs.contains { isExternalOutput($0.portType) }
    }

    /// The current route's inputs, with their port names.
    static var currentRouteInputs: [AudioPort] {
        #if DEBUG
        if let name = debugConnectedName {
            return [AudioPort(portType: .headsetMic, uid: "debug.headset", portName: name)]
        }
        #endif
        return RealAudioSession().currentInputs
    }

    #if DEBUG
    private static var debugConnectedName: String? {
        let name = UserDefaults.standard.string(forKey: debugConnectedNameKey) ?? ""
        return name.isEmpty ? nil : name
    }
    #endif

    /// The line step 1 shows once an external microphone is connected: the connected input's
    /// `portName` from the current route's inputs ("AirPods · Connected"), or the generic
    /// "External microphone · Connected" when the route reports no external input name (spec:
    /// the app "shows its name when one connects").
    static func connectedTitle(for inputs: [AudioPort]) -> String {
        let name = inputs
            .first { isExternal($0.portType) }
            .map { $0.portName.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        return name.isEmpty ? L10n.onboardingSetupHeadsetConnected : "\(name) · Connected"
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
