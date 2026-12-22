import XCTest
@testable import PocketCastsDataModel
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
        XCTAssertFalse(defaults2.bool(forKey: GuidedFirstTryOffer.setupFinishedWithoutPracticeKey),
                       "and setup read it when it ended")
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

    /// Closing the sheet leaves the person's episode where it was: still the current episode, at
    /// the same position, paused. The sheet plays its own clip, so this is what "untouched" looks
    /// like from the player's side.
    @MainActor
    func testClosingTheSheetLeavesTheSameEpisodeAtTheSamePositionPaused() async throws {
        let episode = Episode()
        episode.uuid = "guided-first-try-\(UUID().uuidString)"
        episode.podcastUuid = "guided-first-try"
        episode.title = "An episode they were listening to"
        episode.duration = 30
        episode.contentType = "audio/wav"
        // Longer than the seek below, so the position is a real place inside the episode rather
        // than an end-of-file clamp both readings would agree on.
        try FingerprintFixtures.writeAudio(seconds: 30, to: URL(fileURLWithPath: DownloadManager.shared.path(for: episode)))
        defer { try? FileManager.default.removeItem(atPath: DownloadManager.shared.path(for: episode)) }

        let override = CurrentEpisodeOverride(episode: episode)
        defer { override.restore() }

        let manager = PlaybackManager.shared
        XCTAssertEqual(manager.currentEpisode?.uuid, episode.uuid, "premise: their episode is the one loaded")

        manager.load(episode: episode, autoPlay: true, overrideUpNext: true)
        await waitForPlaybackToStart(manager)
        manager.seekTo(time: 15, startPlaybackAfterSeek: false)
        let positionBefore = manager.currentTime
        XCTAssertGreaterThan(positionBefore, 0, "premise: they are part-way through")
        XCTAssertLessThan(positionBefore, episode.duration, "premise: and not at the end of the episode")

        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())
        )
        session.begin(downloadPercent: nil)
        // The player reports "about to play" from the moment play is asked for until the audio
        // session's async activation finishes; pause clears only the real player, so their episode
        // reads as playing just long enough for the pause to be undone. Wait that window out before
        // asserting the sheet paused them.
        await waitUntilPlaybackSettles(manager)
        XCTAssertFalse(manager.isPlaying, "the sheet pauses their episode while it runs")

        session.end()

        XCTAssertEqual(manager.currentEpisode?.uuid, episode.uuid, "the same episode is still loaded")
        XCTAssertEqual(manager.currentTime, positionBefore, accuracy: 0.5, "at the same position")
        XCTAssertFalse(manager.isPlaying, "and paused: nothing resumes it")
    }

    /// Waiting for the launch window where `isPlaying` is still true after a pause.
    @MainActor
    private func waitUntilPlaybackSettles(_ manager: PlaybackManager) async {
        for _ in 0..<200 {
            if !manager.isPlaying { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// The player loads asynchronously; wait for it rather than sleeping a guessed interval.
    @MainActor
    private func waitForPlaybackToStart(_ manager: PlaybackManager) async {
        for _ in 0..<200 {
            if manager.isPlaying { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("premise: the episode never started playing")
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
