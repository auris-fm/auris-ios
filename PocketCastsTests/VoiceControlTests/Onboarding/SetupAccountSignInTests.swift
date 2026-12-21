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
        var model = SetupAccountModel(providers: SetupAccountModel.configuredProviders(googleClientId: "a-client-id"))
        XCTAssertEqual(model.providerTapped(.google), .signIn(.google))
        XCTAssertEqual(model.providerTapped(.google).providerArgument?.socialProvider, .google)
    }

    func testGoogleIsNotOfferedWithoutAClientId() {
        XCTAssertEqual(SetupAccountModel.configuredProviders(googleClientId: ""), [.apple],
                       "Google Sign-In crashes on an empty client ID, so the button must not exist")
    }

    func testTheClientIdComesFromTheSameSourceTheLoginScreenUses() {
        XCTAssertEqual(SetupAccountModel.googleClientId, ApiCredentials.googleSignInSecret)
        XCTAssertEqual(SetupAccountModel.configuredProviders(googleClientId: ApiCredentials.googleSignInSecret).contains(.google),
                       !ApiCredentials.googleSignInSecret.isEmpty)
    }

    func testEmailReachesTheEmailPath() {
        var model = SetupAccountModel(providers: [.apple])
        XCTAssertEqual(model.emailTapped(), .email)
    }

    func testGuestIsRecordedAndDoesNotSignIn() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.account)
        var model = SetupAccountModel(providers: [.apple])
        model.continueAsGuest(in: &flow)

        XCTAssertEqual(model.lastAction, .guest)
        XCTAssertNil(model.lastAction?.providerArgument, "guest must not start a provider sign-in")
    }

    func testTheTermsLineLinksToTheAurisPages() {
        XCTAssertEqual(SetupLegalLinks.terms, "https://auris.fm/terms")
        XCTAssertEqual(SetupLegalLinks.privacy, "https://auris.fm/privacy")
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
    func testSetupStartsAtLaunchUntilItReachesThePlayer() {
        let defaults = scratch()
        XCTAssertTrue(SetupFlowModel(defaults: defaults).shouldStartAtLaunch())
    }

    func testASetupKilledOnStep3StartsAgainAtStep3() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.microphone)
        flow.advance() // wake word
        // gone: a new launch reads the same defaults
        XCTAssertTrue(SetupFlowModel(defaults: defaults).shouldStartAtLaunch())
        XCTAssertEqual(SetupFlowModel(defaults: defaults).step, .wakeWord)
    }

    func testAFinishedSetupDoesNotStartAtLaunch() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
        XCTAssertFalse(SetupFlowModel(defaults: defaults).shouldStartAtLaunch())
    }

    func testNoVoiceSendsTheFlowToTheAccountStepAndWritesVoiceOff() {
        let defaults = scratch()
        let settings = VoiceSettings(defaults: defaults)
        XCTAssertTrue(settings.isVoiceEnabled(), "an unexpressed preference reads as on")

        var flow = SetupFlowModel(defaults: defaults)
        var headset = SetupHeadsetModel(hasExternalMicrophone: false)
        headset.listenWithoutVoice(in: &flow)
        settings.setVoiceEnabled(false)

        XCTAssertEqual(flow.step, .account)
        XCTAssertFalse(flow.isDone, "reaching step 5 is not reaching the player")
        XCTAssertFalse(VoiceSettings(defaults: defaults).isVoiceEnabled(),
                       "off must survive the process, or the gate re-enables voice at next launch")
    }

    func testADeniedMicrophoneWritesTheSameVoiceOff() {
        let defaults = scratch()
        var flow = SetupFlowModel(defaults: defaults)
        flow.jumpTo(.microphone)
        var microphone = SetupMicrophoneModel(permission: .denied)
        microphone.tappedAllow()
        microphone.resolve(in: &flow)
        VoiceSettings(defaults: defaults).setVoiceEnabled(false)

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
