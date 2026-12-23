import Foundation
import PocketCastsServer

/// What first-run setup lets the microphone do right now — the `SetupAllowsListening` condition
/// and the step-3 `ModelsReady` exception of voice-control-core.md, read from the stored setup
/// flow (onboarding.md: "Listening during setup").
enum SetupListening: Equatable {
    /// Setup is finished, or this install never ran one (an upgrade): the gate's own conditions
    /// decide with no setup rule.
    case finished
    /// Step 3 (wake word): listening is allowed before the models (the bundled wake-word stage
    /// needs none), and only that stage runs — a detection goes to the screen and nothing to
    /// recognition, routing or the cloud.
    case wakeWord
    /// Step 4 (commands, the practice): listening is allowed; the practice runs the downloaded
    /// models, so readiness is required as usual.
    case commands
    /// The opening, steps 1, 2 and 5: no listening at all.
    case notAllowed

    init(launch: SetupLaunch) {
        switch launch {
        case .none:
            self = .finished
        case .firstRun:
            self = .notAllowed
        case .resume(let step):
            switch step {
            case .wakeWord: self = .wakeWord
            case .commands: self = .commands
            case .headset, .microphone, .account: self = .notAllowed
            }
        }
    }

    /// The setup state as the app has it stored right now. Asks `SetupLaunch.decision`, so the
    /// sign-in rule is the same one presentation uses: a signed-in user never sees setup, so a
    /// stored step is not in progress and does not silence voice.
    static func current(defaults: UserDefaults = .standard,
                        firstRunRequested: Bool = Settings.shouldShowInitialOnboardingFlow,
                        isSignedIn: Bool = SyncManager.isUserLoggedIn()) -> SetupListening {
        SetupListening(launch: SetupLaunch.decision(defaults: defaults,
                                                    firstRunRequested: firstRunRequested,
                                                    isSignedIn: isSignedIn))
    }

    /// `SetupAllowsListening`: setup is finished, or the user is on a practice step (3 or 4).
    var allowsListening: Bool {
        switch self {
        case .finished, .wakeWord, .commands: return true
        case .notAllowed: return false
        }
    }

    /// The `ModelsReady` exception on step 3: the gate lets the bundled wake-word stage run
    /// before the models are downloaded.
    var allowsListeningBeforeModels: Bool {
        self == .wakeWord
    }

    /// On step 3 only the bundled wake-word stage runs: a detection is reported to the screen
    /// and nothing is passed to recognition, routing or the cloud.
    var runsWakeWordStageOnly: Bool {
        self == .wakeWord
    }

    var setupAllowsListeningCondition: GateCondition {
        allowsListening ? .allowed : .blocked(reason: "setup_not_finished")
    }
}
