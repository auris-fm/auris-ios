import Foundation

/// Whether this launch opens first-run setup.
///
/// The decision lives here, away from the view, so it can be driven with the same defaults an
/// upgraded install or a killed setup leaves behind.
enum SetupLaunch: Equatable {
    /// A first run: the app's own flag is still set, so setup has never been presented.
    case firstRun
    /// A setup this install began and never finished: resume at the step it stopped on.
    case resume(SetupStep)
    /// Nothing to do: setup is finished, or this install never started one.
    case none

    static func decision(defaults: UserDefaults,
                         firstRunRequested: Bool) -> SetupLaunch {
        let flow = SetupFlowModel(defaults: defaults)
        guard !flow.isDone else { return .none }

        if firstRunRequested {
            return .firstRun
        }

        // Upgraded installs have never written a setup key; they must not be sent into setup.
        guard defaults.object(forKey: SetupFlowModel.resumeKey) != nil else { return .none }
        return .resume(flow.step)
    }
}