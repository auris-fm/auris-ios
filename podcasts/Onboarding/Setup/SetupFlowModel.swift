import Foundation

/// The five steps of first-run setup, in the order the onboarding spec fixes them.
enum SetupStep: Int, CaseIterable {
    case headset
    case microphone
    case wakeWord
    case commands
    case account

    /// The one-based number the progress bar shows ("Step N of 5").
    var number: Int { rawValue + 1 }
}

/// Which step a returning user resumes at, and whether the opening still has to play.
/// The resume point persists across launches; reaching the player ends the flow for good.
struct SetupFlowModel {
    private static let resumeKey = "onboarding_setup_resume_step"
    private static let openingPlayedKey = "onboarding_setup_opening_played"
    static let doneKey = "onboarding_setup_done"

    private let defaults: UserDefaults

    /// The step the user is on. A done flow reads as `headset` but never resumes.
    private(set) var step: SetupStep

    init(defaults: UserDefaults) {
        self.defaults = defaults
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

    /// First run is over once setup reached the player. A launch that finds setup unfinished —
    /// killed on step 3, say — opens the setup at the step it stopped on rather than skipping it.
    func shouldStartAtLaunch() -> Bool { !isDone }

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
    }

    /// The player opened: the flow is complete and its resume point is wiped.
    mutating func markDone() {
        defaults.set(true, forKey: Self.doneKey)
        defaults.removeObject(forKey: Self.resumeKey)
    }

    /// The opening finished (or reduce-motion showed the still lockup): never play it again.
    mutating func markOpeningPlayed() {
        defaults.set(true, forKey: Self.openingPlayedKey)
    }
}
