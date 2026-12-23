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

    /// Called when the flow is presented: decides whether it opens and, only when it does
    /// (`.firstRun` or `.resume`), records that this install has begun setup — the step it is on
    /// — so a kill before the first step change resumes instead of skipping. An install that does
    /// not open setup (a finished setup, an upgrade, a signed-in user) writes nothing.
    @discardableResult
    static func willPresent(defaults: UserDefaults,
                            firstRunRequested: Bool,
                            isSignedIn: Bool) -> SetupLaunch {
        let launch = decision(defaults: defaults, firstRunRequested: firstRunRequested, isSignedIn: isSignedIn)
        guard launch != .none else { return launch }
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted()
        return launch
    }

    /// One answer to "does setup open, and where": presentation and the gate's
    /// `SetupAllowsListening` both read it, so a stored step that will never be shown cannot
    /// silence voice.
    static func decision(defaults: UserDefaults,
                         firstRunRequested: Bool,
                         isSignedIn: Bool) -> SetupLaunch {
        // Setup is never presented to a signed-in user (`showInitialOnboardingIfNeeded` does not
        // open it for them), so a stored, unfinished setup is not in progress either: it would
        // otherwise keep `SetupAllowsListening` blocked for good.
        guard !isSignedIn else { return .none }

        let flow = SetupFlowModel(defaults: defaults)
        guard !flow.isDone else { return .none }

        if firstRunRequested {
            return .firstRun
        }

        // Upgraded installs have never written a setup key; they must not be sent into setup.
        guard flow.hasStarted else { return .none }
        return .resume(flow.step)
    }
}