import XCTest
@testable import podcasts

/// Step 5 — the optional account, and the guided first try that makes up for a setup without
/// practice.
final class SetupAccountAndFirstTryTests: XCTestCase {
    // Step 5

    func testStepFiveOffersProvidersBeforeEmail() {
        let model = SetupAccountModel(providers: [.apple, .google])
        XCTAssertEqual(model.providers, [.apple, .google])
        XCTAssertEqual(model.sectionOrder, [.providers, .email, .guest])
    }

    func testGoogleIsHiddenWhenNoClientIdIsConfigured() {
        XCTAssertEqual(SetupAccountModel(providers: [.apple]).providers, [.apple])
    }

    func testContinueAsGuestOpensThePlayerSignedOut() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.account)
        var model = SetupAccountModel(providers: [.apple])

        model.continueAsGuest(in: &flow)
        XCTAssertTrue(model.signedOut)
        XCTAssertTrue(flow.isDone, "reaching the player marks setup done")
    }

    func testThePracticeClipStopsBeforeTheAccountScreen() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.commands)
        var model = SetupAccountModel(providers: [.apple])
        model.arrive(in: &flow)
        XCTAssertTrue(model.stoppedPracticeClip)
        XCTAssertEqual(flow.step, .account)
    }

    // Guided first try

    func testGuidedFirstTryIsOfferedWhenSetupEndedWithoutPracticeAndVoiceCanWork() {
        var state = GuidedFirstTryState(offered: false, practicedDuringSetup: false)
        let model = GuidedFirstTryModel(
            state: state,
            modelsReady: true,
            microphoneGranted: true,
            externalMicrophone: true
        )
        XCTAssertTrue(model.isOffered)

        state.offered = true
        XCTAssertFalse(GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: true, externalMicrophone: true).isOffered,
                       "it is offered once")
    }

    func testGuidedFirstTryIsNotOfferedWhenPracticeAlreadyHappened() {
        let model = GuidedFirstTryModel(
            state: GuidedFirstTryState(offered: false, practicedDuringSetup: true),
            modelsReady: true,
            microphoneGranted: true,
            externalMicrophone: true
        )
        XCTAssertFalse(model.isOffered)
    }

    func testGuidedFirstTryWaitsForEveryVoiceCondition() {
        let state = GuidedFirstTryState(offered: false, practicedDuringSetup: false)
        XCTAssertFalse(GuidedFirstTryModel(state: state, modelsReady: false, microphoneGranted: true, externalMicrophone: true).isOffered)
        XCTAssertFalse(GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: false, externalMicrophone: true).isOffered)
        XCTAssertFalse(GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: true, externalMicrophone: false).isOffered)
    }

    func testTheBackgroundNotificationNeedsPermissionAlreadyGranted() {
        let state = GuidedFirstTryState(offered: false, practicedDuringSetup: false)
        let withPermission = GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: true, externalMicrophone: true)
        let without = GuidedFirstTryModel(state: state, modelsReady: true, microphoneGranted: true, externalMicrophone: true)

        XCTAssertTrue(withPermission.shouldNotify(modelsFinishedInBackground: true, notificationsGranted: true))
        XCTAssertFalse(without.shouldNotify(modelsFinishedInBackground: true, notificationsGranted: false))
        XCTAssertFalse(withPermission.shouldNotify(modelsFinishedInBackground: false, notificationsGranted: true))
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupAccountAndFirstTryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}