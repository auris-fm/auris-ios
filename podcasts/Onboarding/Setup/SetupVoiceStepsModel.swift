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

    /// onboarding.md, step 3: a miss is 8 seconds of active listening with no detection — the
    /// "move the mic closer" hint appears and listening goes on.
    static let missAfterSeconds: TimeInterval = 8

    /// The clock the active-listening time is measured with, monotonic so a change to the wall
    /// clock cannot fire the hint early; tests inject their own.
    private let now: () -> TimeInterval
    /// Active listening accrued so far, and when the current running stretch began (nil while
    /// capture is not running, so blocked time never counts).
    private var activeListeningSeconds: TimeInterval = 0
    private var activeSince: TimeInterval?

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
        #if DEBUG
        // local capture-only hook, never committed
        if UserDefaults.standard.string(forKey: "onboarding_setup_debug_heard") == "1" {
            heardWakeWord()
        }
        #endif
    }

    /// The wave the screen shows: while step 3 listens there is no wave — just the panel with
    /// "“Auris”". The wave appears only once the wake word is detected, inside the heard panel.
    var showsListeningWave: Bool { didHearYou }

    /// The heard-state footnote under the panel ("You can go on; voice finishes getting ready in
    /// the background."). It belongs to the downloading state only.
    func heardFootline(downloadPercent: Int?) -> String? {
        downloadPercent == nil ? nil : L10n.onboardingSetupHeardContinueBody
    }

    /// The name was heard: listening stops (the miss clock with it). Going on is the screen's
    /// "Continue", not this event — onboarding.md step 3: "After 'I heard you', 'Continue' goes
    /// to step 4."
    mutating func heardWakeWord() {
        didHearYou = true
        isListening = false
        activeSince = nil
        retryHintShown = false
    }

    /// Capture started or stopped (the gate blocked, the microphone was lost): the miss clock only
    /// runs while capture is actually running.
    mutating func captureChanged(running: Bool) {
        guard isListening else { return }
        let time = now()
        if running {
            if activeSince == nil { activeSince = time }
        } else if let since = activeSince {
            activeListeningSeconds += time - since
            activeSince = nil
            if activeListeningSeconds >= Self.missAfterSeconds { showRetryHint() }
        }
    }

    /// The screen's timer ticked: 8 seconds of active listening with no detection are a miss.
    mutating func tick() {
        guard isListening, !retryHintShown, let since = activeSince else { return }
        if activeListeningSeconds + (now() - since) >= Self.missAfterSeconds {
            showRetryHint()
        }
    }

    /// The hint is guidance, not an ending: setup keeps listening. Once shown it stays, so a later
    /// miss does not reset it.
    mutating func showRetryHint() {
        retryHintShown = true
        isListening = true
    }
}