import Foundation

/// The four steps of first-run setup, in the order the onboarding spec fixes them.
enum SetupStep: Int, CaseIterable {
    case headset
    case microphone
    case wakeWord
    case account

    /// The one-based number the progress bar shows ("Step N of 4").
    var number: Int { rawValue + 1 }
}

/// Which step a returning user resumes at, and whether the opening still has to play.
/// The resume point persists across launches; reaching the player ends the flow for good.
struct SetupFlowModel {
    private static let openingPlayedKey = "onboarding_setup_opening_played"
    static let doneKey = "onboarding_setup_done"
    static let resumeKey = "onboarding_setup_resume_step"

    private let defaults: UserDefaults

    /// The step the user is on. A done flow reads as `headset` but never resumes.
    private(set) var step: SetupStep

    #if DEBUG
    /// Developer capture override: when this key holds a step number, the flow starts there
    /// instead of at the stored resume point, so a step can be shown on demand (launch
    /// arguments land here as strings, so the value is read as a string first).
    static let debugStepKey = "onboarding_setup_debug_step"
    #endif

    init(defaults: UserDefaults) {
        self.defaults = defaults
        #if DEBUG
        if let debugRaw = defaults.string(forKey: Self.debugStepKey), let debugStep = Int(debugRaw), let step = SetupStep(rawValue: debugStep) {
            self.step = step
            return
        }
        #endif
        if defaults.bool(forKey: Self.doneKey) {
            step = .headset
        } else if let raw = defaults.object(forKey: Self.resumeKey) as? Int,
                  let saved = SetupStep(rawValue: raw) {
            step = saved
        } else {
            step = .headset
        }
    }

    var stepNumber: Int { step.number }
    var stepCount: Int { SetupStep.allCases.count }

    var isDone: Bool { defaults.bool(forKey: Self.doneKey) }

    /// Setup has begun on this install, whatever step it is on. Written when the flow is presented,
    /// so a kill during the opening or on step 1 still resumes rather than skipping setup for good.
    var hasStarted: Bool { defaults.object(forKey: Self.resumeKey) != nil }

    /// One stored fact for "setup started": the step it is on.
    mutating func recordStarted() {
        defaults.set(step.rawValue, forKey: Self.resumeKey)
        NotificationCenter.default.post(name: .onboardingSetupChanged, object: nil)
    }

    var shouldPlayOpening: Bool { !defaults.bool(forKey: Self.openingPlayedKey) }

    /// Moves to the next step, stopping at the last one.
    mutating func advance() {
        guard let next = SetupStep(rawValue: step.rawValue + 1) else { return }
        jumpTo(next)
    }

    /// Moves straight to a step (for example "Listen without voice" jumping to the account step).
    mutating func jumpTo(_ target: SetupStep) {
        step = target
        defaults.set(target.rawValue, forKey: Self.resumeKey)
        NotificationCenter.default.post(name: .onboardingSetupChanged, object: nil)
    }

    /// Step 2 is shown only with an external microphone connected (spec, "Microphone"): without
    /// one the flow belongs on step 1, whose waiting state says what is missing. Covers a resume
    /// at step 2 with no headset in, and a headset unplugged while step 2 is up.
    mutating func ensureExternalMicrophone(hasExternalMicrophone: Bool) {
        guard !hasExternalMicrophone, step == .microphone else { return }
        jumpTo(.headset)
    }

    /// The player opened: the flow is complete and its resume point is wiped.
    mutating func markDone() {
        defaults.set(true, forKey: Self.doneKey)
        defaults.removeObject(forKey: Self.resumeKey)
        // Recorded here, where setup actually ended, so the guided first try is offered only to
        // installs that ran setup: an upgrade never did, and never qualifies. Everyone who ran
        // setup qualifies the same way; the rest of the rules are asked at the moment of use.
        GuidedFirstTryOffer.recordSetupFinished(defaults: defaults)
        NotificationCenter.default.post(name: .onboardingSetupChanged, object: nil)
    }

    /// The opening finished (or reduce-motion showed the still lockup): never play it again.
    mutating func markOpeningPlayed() {
        defaults.set(true, forKey: Self.openingPlayedKey)
    }

    /// Developer replay: setup opens again from step 1; the account and all data stay.
    static func replay(defaults: UserDefaults) {
        defaults.set(false, forKey: Self.doneKey)
        defaults.set(SetupStep.headset.rawValue, forKey: Self.resumeKey)
        NotificationCenter.default.post(name: .onboardingSetupChanged, object: nil)
    }
}
