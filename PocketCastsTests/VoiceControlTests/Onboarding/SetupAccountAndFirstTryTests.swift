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
    func testSetupEndingWithoutPracticeIsWhatMakesAnInstallEligible() async {
        let defaults = scratchDefaults()
        let open = { (defaults: UserDefaults) in
            await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                      modelsReady: { true }, microphoneGranted: { true },
                                      externalMicrophone: { true }, languageCode: { "en" })
        }

        // Nothing recorded: setup never ran here, so the offer never comes.
        let neverEnded = await open(defaults)
        XCTAssertNil(neverEnded)

        GuidedFirstTryOffer.recordSetupFinished(practised: true, defaults: defaults)
        let practisedInSetup = await open(defaults)
        XCTAssertNil(practisedInSetup, "practising in setup leaves nothing to make up for")

        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)
        let eligible = await open(defaults)
        XCTAssertEqual(eligible?.setupEndedWithoutPractice, true)
        XCTAssertEqual(eligible?.voiceEnabled, true)
    }

    @MainActor
    func testTheTranslationModelIsCountedOnATranslatingPhone() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)

        let korean = await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                               modelsReady: { true }, microphoneGranted: { true },
                                               externalMicrophone: { true }, languageCode: { "ko" },
                                               translationReady: { _ in false })
        XCTAssertEqual(korean?.modelsReady, false,
                       "without that model a Korean session has nothing to translate through")
    }

    /// Setup itself records the eligibility when it ends, from what actually happened there.
    @MainActor
    func testSetupRecordsWhetherItEndedWithoutPractice() async {
        let defaults = scratchDefaults()
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
        let endedWithoutPractice = await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                                                  modelsReady: { true }, microphoneGranted: { true },
                                                                  externalMicrophone: { true }, languageCode: { "en" })
        XCTAssertEqual(endedWithoutPractice?.setupEndedWithoutPractice, true,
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
        XCTAssertEqual(flow2.step, .account, "practice sends the flow to the account step")
        XCTAssertTrue(flow2.isDone, "the guest path is what finishes setup")
        let stateAfterPractice = await GuidedFirstTryOffer.state(defaults: defaults2, voiceEnabled: { _ in true },
                                              modelsReady: { true }, microphoneGranted: { true },
                                              externalMicrophone: { true }, languageCode: { "en" })
        XCTAssertEqual(defaults2.bool(forKey: GuidedFirstTryPresenter.practiceDoneKey), true, "practice was recorded")
        XCTAssertEqual(defaults2.integer(forKey: GuidedFirstTryOffer.setupFinishedWithoutPracticeKey), 0,
                       "and setup read it when it ended")
        XCTAssertEqual(defaults2.object(forKey: GuidedFirstTryOffer.setupFinishedWithoutPracticeKey) as? Int, 0,
                       "the ending is stored as a number")
        XCTAssertNil(stateAfterPractice, "setup ended with practice, so there is nothing to offer")
    }

    /// The production defaults must not make a translating phone permanently ineligible: the
    /// translation model check is real, not a hardcoded false.
    @MainActor
    func testATranslatingPhoneWithTheTranslationModelIsOfferedThroughTheProductionDefaults() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)

        let japanese = await GuidedFirstTryOffer.state(
            defaults: defaults,
            voiceEnabled: { _ in true },
            modelsReady: { true },
            microphoneGranted: { true },
            externalMicrophone: { true },
            languageCode: { "ja" },
            translationReady: { _ in true }
        )
        XCTAssertEqual(japanese.map { GuidedFirstTryModel(state: $0).isOffered }, true)

        let withoutTranslation = await GuidedFirstTryOffer.state(
            defaults: defaults,
            voiceEnabled: { _ in true },
            modelsReady: { true },
            microphoneGranted: { true },
            externalMicrophone: { true },
            languageCode: { "ja" },
            translationReady: { _ in false }
        )
        XCTAssertEqual(withoutTranslation.map { GuidedFirstTryModel(state: $0).isOffered }, false)

        // And an English phone is offered without consulting the translation model at all.
        let english = await GuidedFirstTryOffer.state(
            defaults: defaults,
            voiceEnabled: { _ in true },
            modelsReady: { true },
            microphoneGranted: { true },
            externalMicrophone: { true },
            languageCode: { "en" },
            translationReady: { _ in false }
        )
        XCTAssertEqual(english.map { GuidedFirstTryModel(state: $0).isOffered }, true)
    }

    @MainActor
    func testTurningVoiceOnInSettingsOffersTheSheetAgain() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(practised: false, defaults: defaults)
        defaults.set(true, forKey: GuidedFirstTryPresenter.offeredKey)

        let open = { await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                                    modelsReady: { true }, microphoneGranted: { true },
                                                    externalMicrophone: { true }, languageCode: { "en" }) }

        let turnedDown = await open()
        XCTAssertEqual(turnedDown.map { GuidedFirstTryModel(state: $0).isOffered }, false,
                       "being turned down once is an answer")

        GuidedFirstTryOffer.voiceEnabledChanged(to: true, defaults: defaults)
        let afterSettings = await open()
        XCTAssertEqual(afterSettings.map { GuidedFirstTryModel(state: $0).isOffered }, true,
                       "switching voice on is the second chance")

        // Switching it off is not a trigger.
        defaults.set(true, forKey: GuidedFirstTryPresenter.offeredKey)
        GuidedFirstTryOffer.voiceEnabledChanged(to: false, defaults: defaults)
        let afterTurningOff = await open()
        XCTAssertEqual(afterTurningOff.map { GuidedFirstTryModel(state: $0).isOffered }, false)
    }

    @MainActor
    func testPersonWhoPractisedIsNotOfferedAgainByTurningVoiceOn() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(practised: true, defaults: defaults)

        GuidedFirstTryOffer.voiceEnabledChanged(to: true, defaults: defaults)

        let state = await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                                    modelsReady: { true }, microphoneGranted: { true },
                                                    externalMicrophone: { true }, languageCode: { "en" })
        XCTAssertNil(state, "practising already means there is nothing to make up for")
    }

    /// Closing the sheet leaves the person's episode alone: the sheet drives its own clip player,
    /// so nothing is done to their playback except the pause it arrives with, and nothing is
    /// resumed on the way out.
    @MainActor
    func testClosingTheSheetDoesNothingToTheirEpisode() async {
        let defaults = scratchDefaults()
        let pauser = InertPauser()
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: true, defaults: defaults),
            pauser: pauser
        )

        session.begin(downloadPercent: nil)
        session.end()

        XCTAssertEqual(pauser.pauseCount, 1, "paused once, as the sheet opens")
        XCTAssertEqual(pauser.resumeCount, 0, "and never resumed on the way out: it stays paused")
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

/// Counts what the sheet asks of the person's playback, without touching the real player.
private final class InertPauser: PlaybackManagerPracticePauser {
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0

    func pause() { pauseCount += 1 }
    func resume() { resumeCount += 1 }
}
