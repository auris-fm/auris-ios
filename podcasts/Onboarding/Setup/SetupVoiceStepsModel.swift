import Foundation

/// The user's voice setting, written through here so "no voice" in setup reaches the same key the
/// settings switch and the gate read.
struct VoiceSettings {
    let defaults: UserDefaults

    static let enabledKey = LiveConditionMonitor.userEnabledDefaultsKey

    /// Off means off until the person turns it back on in Settings; the gate reads this on launch.
    func setVoiceEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
    }

    func isVoiceEnabled() -> Bool {
        LiveConditionMonitor.storedUserEnabled(in: defaults)
    }

    static var live: VoiceSettings { VoiceSettings(defaults: .standard) }
}

/// Step 1 — the headset check. Setup asks for an external microphone so that the person hears
/// themselves clearly; without one the truth is stated plainly and "Listen without voice" is the
/// only way forward.
struct SetupHeadsetModel {
    let hasExternalMicrophone: Bool
    private(set) var didChooseNoVoice = false

    static func hasExternalMicrophone(_ available: Bool) -> SetupHeadsetModel {
        SetupHeadsetModel(hasExternalMicrophone: available)
    }

    var canContinue: Bool { hasExternalMicrophone }

    /// The hint states what setup still needs. It is not an error and does not offer a skip.
    var showsListenWithoutVoiceHint: Bool { !hasExternalMicrophone }

    /// "Listen without voice" turns voice off and goes straight to the account step; voice stays
    /// off until the person turns it on in Settings.
    mutating func listenWithoutVoice(in flow: inout SetupFlowModel) {
        didChooseNoVoice = true
        flow.jumpTo(.account)
    }
}

/// Step 2 — microphone access. The system sheet appears only when the person taps Allow, never on
/// the screen's appearance, and never twice for one install.
struct SetupMicrophoneModel {
    let permission: MicrophonePermission
    private(set) var didRequest = false
    private(set) var voiceTurnedOff = false

    init(permission: MicrophonePermission) {
        self.permission = permission
    }

    /// Returns true when the system prompt should be shown for this tap.
    mutating func tappedAllow() -> Bool {
        guard !didRequest, permission == .notDetermined else { return false }
        didRequest = true
        return true
    }

    /// The answer came back (granted or denied): granted goes on to the wake word, denied states
    /// why voice cannot be used and goes to the account step with voice off.
    mutating func resolve(in flow: inout SetupFlowModel) {
        switch permission {
        case .granted:
            flow.advance()
        case .denied:
            voiceTurnedOff = true
            flow.jumpTo(.account)
        case .notDetermined:
            break
        }
    }
}

enum MicrophonePermission {
    case notDetermined
    case granted
    case denied
}

/// Step 3 — the wake word. Setup sits in a listening state, shows the wave while receiving input
/// and has confirmation when "Auris" was heard. Nothing past the wake word runs during setup.
struct SetupWakeWordModel {
    private(set) var isListening = true
    private(set) var didHearYou = false
    private(set) var retryHintShown = false

    /// The wave the screen shows while it listens (onboarding.md, step 3): up while the model is
    /// listening, gone once the name is heard.
    var showsListeningWave: Bool { isListening }

    mutating func heardWakeWord(in flow: inout SetupFlowModel) {
        didHearYou = true
        isListening = false
        flow.advance()
    }

    /// The hint is guidance, not an ending: setup keeps listening.
    mutating func showRetryHint() {
        retryHintShown = true
        isListening = true
    }
}