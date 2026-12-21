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

    func testOfferedWhenSetupEndedWithoutPracticeAndVoiceCanWork() {
        XCTAssertTrue(GuidedFirstTryModel(state: readyState).isOffered)
    }

    func testNotOfferedWhenSetupIncludedPractice() {
        var state = readyState
        state.setupEndedWithoutPractice = false
        XCTAssertFalse(GuidedFirstTryModel(state: state).isOffered,
                       "an upgrade never ran setup, and never practised here either")
    }

    func testEveryVoiceConditionIsRequired() {
        var noVoice = readyState; noVoice.voiceEnabled = false
        XCTAssertFalse(GuidedFirstTryModel(state: noVoice).isOffered, "voice is switched off")

        var noModels = readyState; noModels.modelsReady = false
        XCTAssertFalse(GuidedFirstTryModel(state: noModels).isOffered, "the models are not down yet")

        var noMic = readyState; noMic.microphoneGranted = false
        XCTAssertFalse(GuidedFirstTryModel(state: noMic).isOffered, "there is nothing to speak into")

        var noHeadset = readyState; noHeadset.externalMicrophoneConnected = false
        XCTAssertFalse(GuidedFirstTryModel(state: noHeadset).isOffered,
                       "the sheet needs a headset, the opposite of what the old rule said")
    }

    func testOfferedOnlyOnce() {
        var state = readyState
        state.offered = true
        XCTAssertFalse(GuidedFirstTryModel(state: state).isOffered, "being turned down is an answer")
    }

    func testTranslationModelIsPartOfReadyOnlyOnLanguagesThatTranslate() {
        XCTAssertTrue(SetupVoiceReadiness.modelsReady(asrInstalled: true, translationInstalled: false, languageCode: "en"))
        XCTAssertFalse(SetupVoiceReadiness.modelsReady(asrInstalled: true, translationInstalled: false, languageCode: "zh"),
                       "a Chinese phone translates its sessions, so it needs that model first")
        XCTAssertTrue(SetupVoiceReadiness.modelsReady(asrInstalled: true, translationInstalled: true, languageCode: "ja"))
        XCTAssertFalse(SetupVoiceReadiness.modelsReady(asrInstalled: false, translationInstalled: true, languageCode: "en"),
                       "translation is no substitute for the speech model")
    }

    @MainActor
    func testSetupEndingWithoutPracticeIsWhatMakesAnInstallEligible() {
        let defaults = scratchDefaults()
        let open = { (defaults: UserDefaults) in
            GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                      modelsReady: { true }, microphoneGranted: { true },
                                      externalMicrophone: { true }, languageCode: { "en" })
        }

        // Nothing recorded: setup never ran here, so the offer never comes.
        XCTAssertNil(open(defaults))

        GuidedFirstTryOffer.recordSetupFinished(practised: true, defaults: defaults)
        XCTAssertNil(open(defaults), "practising in setup leaves nothing to make up for")

        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)
        XCTAssertEqual(open(defaults)?.setupEndedWithoutPractice, true)
        XCTAssertEqual(open(defaults)?.voiceEnabled, true)
    }

    @MainActor
    func testTheTranslationModelIsCountedOnATranslatingPhone() {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)

        let korean = GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                               modelsReady: { true }, microphoneGranted: { true },
                                               externalMicrophone: { true }, languageCode: { "ko" },
                                               translationInstalled: { false })
        XCTAssertEqual(korean?.modelsReady, false,
                       "without that model a Korean session has nothing to translate through")
    }

    /// Setup itself records the eligibility when it ends, from what actually happened there.
    @MainActor
    func testSetupRecordsWhetherItEndedWithoutPractice() {
        let defaults = scratchDefaults()
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
        XCTAssertEqual(GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                                modelsReady: { true }, microphoneGranted: { true },
                                                externalMicrophone: { true }, languageCode: { "en" })?
                        .setupEndedWithoutPractice, true,
                       "setup ended here with no practice recorded")

        let defaults2 = scratchDefaults()
        var practised = SetupPracticeModel(downloadReady: true, defaults: defaults2)
        // A setup that is on its commands step, as the flow records it when presented.
        defaults2.set(SetupStep.commands.rawValue, forKey: SetupFlowModel.resumeKey)
        var flow2 = SetupFlowModel(defaults: defaults2)
        var account = SetupAccountModel(providers: [.apple])
        // Practice finished on step 4, then the last step: both facts are recorded by the code
        // that owns them, not written by the test.
        practised.finish(in: &flow2)
        account.continueAsGuest(in: &flow2)
        let state = GuidedFirstTryOffer.state(defaults: defaults2, voiceEnabled: { _ in true },
                                              modelsReady: { true }, microphoneGranted: { true },
                                              externalMicrophone: { true }, languageCode: { "en" })
        XCTAssertEqual(defaults2.bool(forKey: GuidedFirstTryPresenter.practiceDoneKey), true, "practice was recorded")
        XCTAssertEqual(defaults2.object(forKey: GuidedFirstTryOffer.setupFinishedWithoutPracticeKey) as? Bool, false, "and setup read it when it ended")
        XCTFail("practiceDone=\(defaults2.bool(forKey: GuidedFirstTryPresenter.practiceDoneKey)) key=\(String(describing: defaults2.object(forKey: GuidedFirstTryOffer.setupFinishedWithoutPracticeKey))) state=\(String(describing: state))")
    }

    private var readyState: GuidedFirstTryState {
        GuidedFirstTryState(
            setupEndedWithoutPractice: true,
            voiceEnabled: true,
            modelsReady: true,
            microphoneGranted: true,
            externalMicrophoneConnected: true,
            offered: false
        )
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupAccountAndFirstTryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}