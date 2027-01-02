struct GateSetup: Equatable {
    let enabledByUser: GateCondition
    let deviceSupported: GateCondition
    let modelsReady: GateCondition
    /// `SetupAllowsListening` (voice-control-core.md): first-run setup is finished, or the user
    /// is on onboarding step 3 (wake word), the only step that listens. Steps 1, 2 and 4 never listen.
    let setupAllowsListening: GateCondition

    var isReady: Bool {
        enabledByUser.isAllowed && deviceSupported.isAllowed && modelsReady.isAllowed
            && setupAllowsListening.isAllowed
    }

    static let allAllowed = GateSetup(
        enabledByUser: .allowed,
        deviceSupported: .allowed,
        modelsReady: .allowed,
        setupAllowsListening: .allowed
    )

    /// The setup question with the onboarding rules applied (voice-control-core.md): on step 3
    /// `ModelsReady` is `Allowed` without the downloaded models (only the bundled wake-word
    /// stage runs), and setup allows listening only when it is finished or on steps 3 and 4.
    static func resolved(enabledByUser: GateCondition,
                         deviceSupported: GateCondition,
                         modelsReady: GateCondition,
                         setupListening: SetupListening) -> GateSetup {
        GateSetup(
            enabledByUser: enabledByUser,
            deviceSupported: deviceSupported,
            modelsReady: setupListening.allowsListeningBeforeModels ? .allowed : modelsReady,
            setupAllowsListening: setupListening.setupAllowsListeningCondition
        )
    }
}

struct GateConflicts: Equatable {
    // Each field is updated only by its own source (the sinks and `recheck()` set one field,
    // never rebuild), so no update can drop another — a screen's mic-yield request survives a
    // battery or audio change, and a conflict survives the request opening.
    var notOnCall: GateCondition
    var notCasting: GateCondition
    var batteryOk: GateCondition
    var otherAppPlaying: GateCondition
    /// Help & feedback (or another screen that needs the mic itself) has asked voice control
    /// to release the microphone while it is open (voice-control-core.md `NotYieldingMic`).
    var notYieldingMic: GateCondition = .allowed

    var isClear: Bool {
        notOnCall.isAllowed && notCasting.isAllowed && batteryOk.isAllowed && otherAppPlaying.isAllowed
            && notYieldingMic.isAllowed
    }

    static let noneBlocked = GateConflicts(
        notOnCall: .allowed,
        notCasting: .allowed,
        batteryOk: .allowed,
        otherAppPlaying: .allowed,
        notYieldingMic: .allowed
    )
}

enum GateContext: Equatable {
    case none
    case playbackActive
    case appInForeground
    case both
}
