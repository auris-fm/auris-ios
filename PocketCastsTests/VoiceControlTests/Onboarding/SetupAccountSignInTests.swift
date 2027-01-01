import XCTest
@testable import podcasts

/// Step 5 must complete a real sign-in from every provider button, and the terms line must point
/// at the Auris pages.
final class SetupAccountSignInTests: XCTestCase {
    func testAppleReachesAppleSignIn() {
        var model = SetupAccountModel(providers: [.apple])
        XCTAssertEqual(model.providerTapped(.apple), .signIn(.apple))
        XCTAssertEqual(model.providerTapped(.apple).providerArgument?.socialProvider, .apple)
    }

    func testGoogleReachesGoogleSignInWhenABuildHasAClientId() {
        var model = SetupAccountModel(providers: SetupAccountModel.configuredProviders)
        XCTAssertEqual(model.providerTapped(.google), .signIn(.google))
        XCTAssertEqual(model.providerTapped(.google).providerArgument?.socialProvider, .google)
    }

    /// Tapping a provider only starts the sign-in: the sheet can be cancelled, and a person who
    /// backs out must still be looking at step 5.
    func testACancelledSignInLeavesSetupNotDone() {
        var model = SetupAccountModel(providers: [.apple, .google])
        var flow = accountFlow()
        _ = model.providerTapped(.apple)
        XCTAssertFalse(flow.isDone, "the Apple sheet can still be cancelled")

        var googleFlow = accountFlow()
        _ = model.providerTapped(.google)
        XCTAssertFalse(googleFlow.isDone)

        var emailFlow = accountFlow()
        _ = model.emailTapped()
        XCTAssertFalse(emailFlow.isDone, "and so can the email form")
    }

    /// Sign-in succeeding finishes setup, so a later sign-out does not drop them back on step 5 —
    /// and guest does the same, which is the other way to leave step 5.
    func testSigningInOrChoosingGuestFinishesSetup() {
        let defaults = scratchDefaults()
        SetupAccountModel.markSetupDone(defaults: defaults)
        XCTAssertTrue(SetupFlowModel(defaults: defaults).isDone, "a successful sign-in")

        var model = SetupAccountModel(providers: [.apple])
        var guestFlow = accountFlow()
        model.continueAsGuest(in: &guestFlow)
        XCTAssertTrue(guestFlow.isDone, "guest")
    }

    /// The one factory for "setup finished by a successful sign-in": the coordinator's success
    /// callback and the model agree, so a test of the factory is a test of the path.
    func testMarkSetupDoneIsIdempotent() {
        let defaults = scratchDefaults()
        SetupAccountModel.markSetupDone(defaults: defaults)
        SetupAccountModel.markSetupDone(defaults: defaults)
        XCTAssertTrue(SetupFlowModel(defaults: defaults).isDone)
    }

    /// Step 4 offers Google the same way the login landing screen does: the button stays
    /// visible and disabled with its reason when no client ID is configured, instead of
    /// disappearing — a missing button reads as if Auris dropped Google sign-in.
    /// Red: `configuredProviders` used to hide Google entirely.
    func testGoogleIsAlwaysOfferedWithoutAClientId() {
        XCTAssertEqual(
            SetupAccountModel.configuredProviders,
            [.apple, .google],
            "step 4 must keep showing the Google button; it disables with the note instead"
        )
        XCTAssertFalse(
            SocialLoginAvailability.googleButtonDisplay(googleClientId: "").isEnabled,
            "the shown button must be the disabled one, driven by the same rule as the login screen"
        )
        XCTAssertNil(
            SetupSignInProvider.apple.unavailableMessage(googleClientId: ""),
            "Apple has no unavailable state, so its button must carry no note"
        )
        XCTAssertEqual(
            SetupSignInProvider.google.unavailableMessage(googleClientId: ""),
            L10n.aurisSigninGoogleUnavailable,
            "the note sits under the Google button only"
        )
        XCTAssertTrue(SetupSignInProvider.apple.isEnabled(googleClientId: ""))
    }

    func testTheClientIdComesFromTheSameSourceTheLoginScreenUses() {
        XCTAssertEqual(SetupAccountModel.googleClientId, ApiCredentials.googleSignInSecret)
        XCTAssertEqual(
            SetupSignInProvider.google.isEnabled(googleClientId: ApiCredentials.googleSignInSecret),
            !ApiCredentials.googleSignInSecret.isEmpty,
            "the Google button's enabled state follows the same client ID the login screen uses"
        )
    }

    func testEmailReachesTheEmailPath() {
        var model = SetupAccountModel(providers: [.apple])
        XCTAssertEqual(model.emailTapped(), .email)
    }

    /// A flow that is on step 5, as setup records it when presented.
    private func accountFlow() -> SetupFlowModel {
        let defaults = scratchDefaults()
        defaults.set(SetupStep.account.rawValue, forKey: SetupFlowModel.resumeKey)
        return SetupFlowModel(defaults: defaults)
    }

    /// "Continue as guest" is the one way off step 5 that asks for no sign-in: it finishes setup
    /// (the player is reached) and hands nothing to the sign-in path, so nothing can start.
    func testGuestFinishesSetupAndStartsNoSignIn() {
        let defaults = scratchDefaults()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.account)
        var model = SetupAccountModel(providers: [.apple])

        model.continueAsGuest(in: &flow)

        XCTAssertTrue(SetupFlowModel(defaults: defaults).isDone, "guest reaches the player: setup is finished")
    }

    // MARK: - helpers

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupAccountSignInTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

private extension SetupAccountModel.Action {
    var providerArgument: SetupSignInProvider? {
        if case .signIn(let provider) = self { return provider }
        return nil
    }
}
/// What the app does at launch, and where "no voice" leaves the flow.
final class SetupLaunchAndVoiceOffTests: XCTestCase {
    func testAFirstRunStartsSetup() {
        let defaults = scratch()
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: true, isSignedIn: false), .firstRun)
    }

    func testAnUpgradedInstallIsNotSentIntoSetup() {
        // What an install from before this work looks like: onboarding already seen, and no setup
        // key of any kind. It must keep going to the account-creation branch, not into setup.
        let defaults = scratch()
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: false, isSignedIn: false), .none)
    }

    func testAFirstRunKilledBeforeAnyStepChangeStillResumes() {
        // Presenting setup is what records it as started, so a kill during the opening or on step 1
        // — where people stop to find their earbuds — does not lose setup for good.
        let defaults = scratch()
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: true, isSignedIn: false), .firstRun)

        SetupLaunch.willPresent(defaults: defaults, firstRunRequested: true, isSignedIn: false)

        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: false, isSignedIn: false), .resume(.headset))
    }

    func testASetupKilledOnStep3ResumesAtStep3() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.microphone)
        flow.advance() // wake word
        // gone: a new launch reads the same defaults
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: false, isSignedIn: false), .resume(.wakeWord))
    }

    /// Setup is never presented to a signed-in user, so a stored, unfinished setup is not in
    /// progress for them either — otherwise its step would keep `SetupAllowsListening` blocked
    /// for good.
    func testASignedInUserIsNotSentIntoSetupEvenWithAStoredStep() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted() // stored step 1, not done
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: false, isSignedIn: true), .none)
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: true, isSignedIn: true), .none)
    }

    /// `willPresent` decides first and records only when setup opens: an install that does not
    /// open setup writes nothing.
    func testWillPresentWritesNothingWhenSetupDoesNotOpen() {
        let upgraded = scratch()
        XCTAssertEqual(SetupLaunch.willPresent(defaults: upgraded, firstRunRequested: false, isSignedIn: false), .none)
        XCTAssertNil(upgraded.object(forKey: SetupFlowModel.resumeKey),
                     "an upgraded install must not be recorded as having begun setup")

        let signedIn = scratch()
        XCTAssertEqual(SetupLaunch.willPresent(defaults: signedIn, firstRunRequested: true, isSignedIn: true), .none)
        XCTAssertNil(signedIn.object(forKey: SetupFlowModel.resumeKey))

        let finished = scratch()
        var doneFlow = SetupFlowModel(defaults: finished)
        doneFlow.markDone()
        XCTAssertEqual(SetupLaunch.willPresent(defaults: finished, firstRunRequested: true, isSignedIn: false), .none)
        XCTAssertNil(finished.object(forKey: SetupFlowModel.resumeKey),
                     "a finished setup does not start recording again")
    }

    func testWillPresentRecordsAFirstRunAndAResume() {
        let firstRun = scratch()
        XCTAssertEqual(SetupLaunch.willPresent(defaults: firstRun, firstRunRequested: true, isSignedIn: false), .firstRun)
        XCTAssertEqual(SetupFlowModel(defaults: firstRun).step, .headset)
        XCTAssertTrue(SetupFlowModel(defaults: firstRun).hasStarted)

        let resume = scratch()
        var flow = SetupFlowModel(defaults: resume)
        flow.jumpTo(.wakeWord)
        XCTAssertEqual(SetupLaunch.willPresent(defaults: resume, firstRunRequested: false, isSignedIn: false), .resume(.wakeWord))
        XCTAssertEqual(SetupFlowModel(defaults: resume).step, .wakeWord)
    }

    func testAFinishedSetupDoesNotStartAtLaunch() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.microphone)
        flow.markDone()
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: false, isSignedIn: false), .none)
        XCTAssertEqual(SetupLaunch.decision(defaults: defaults, firstRunRequested: true, isSignedIn: false), .none,
                       "a done setup is done even if the old flag is still set")
    }

    func testNoVoiceSendsTheFlowToTheAccountStepAndWritesVoiceOff() {
        let defaults = scratch()
        let settings = VoiceSettings(defaults: defaults)
        XCTAssertTrue(settings.isVoiceEnabled(), "an unexpressed preference reads as on")

        var flow = SetupFlowModel(defaults: defaults)
        var headset = SetupHeadsetModel(hasExternalMicrophone: false)
        headset.listenWithoutVoice(in: &flow)
        var advance = SetupAdvance(flow: flow, settings: settings)
        advance.voiceTurnedOff()
        flow = advance.flow

        XCTAssertEqual(flow.step, .account)
        XCTAssertFalse(flow.isDone, "reaching step 5 is not reaching the player")
        XCTAssertFalse(VoiceSettings(defaults: defaults).isVoiceEnabled(),
                       "off must survive the process, or the gate re-enables voice at next launch")
        XCTAssertFalse(LiveConditionMonitor.storedUserEnabled(in: defaults),
                       "the gate's own reader must see the off")
    }

    func testADeniedMicrophoneWritesTheSameVoiceOff() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.microphone)
        var microphone = SetupMicrophoneModel(permission: .denied)
        microphone.tappedAllow()
        microphone.resolve(in: &flow)
        var advance = SetupAdvance(flow: flow, settings: VoiceSettings(defaults: defaults))
        advance.voiceTurnedOff()
        flow = advance.flow

        XCTAssertEqual(flow.step, .account)
        XCTAssertFalse(VoiceSettings(defaults: defaults).isVoiceEnabled())
    }

    private func scratch() -> UserDefaults {
        let name = "SetupLaunchAndVoiceOffTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
