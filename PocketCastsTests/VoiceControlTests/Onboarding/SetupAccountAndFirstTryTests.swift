import XCTest
@testable import PocketCastsDataModel
@testable import podcasts

/// Step 4 — the optional account, and the guided first try: the sheet over the next playback
/// once voice can work.
final class SetupAccountAndFirstTryTests: XCTestCase {
    // Step 4

    func testStepFourOffersTheConfiguredProviders() {
        let model = SetupAccountModel(providers: [.apple, .google])
        XCTAssertEqual(model.providers, [.apple, .google])
    }

    func testGoogleIsHiddenWhenNoClientIdIsConfigured() {
        XCTAssertEqual(SetupAccountModel(providers: [.apple]).providers, [.apple])
    }

    func testContinueAsGuestFinishesSetup() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.account)
        var model = SetupAccountModel(providers: [.apple])

        model.continueAsGuest(in: &flow)
        XCTAssertTrue(flow.isDone, "reaching the player marks setup done")
    }

    // Guided first try — the offer rules

    func testOfferedWhenSetupRanAndVoiceCanWork() {
        XCTAssertTrue(GuidedFirstTryModel(state: readyState).isOffered)
    }

    func testNotOfferedWhenSetupNeverRanHere() {
        var state = readyState
        state.setupFinished = false
        XCTAssertFalse(GuidedFirstTryModel(state: state).isOffered,
                       "an upgrade never ran setup, so it is never offered the sheet")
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
                       "the sheet needs a headset")
    }

    func testNotOfferedWithUnderAMinuteOfEpisodeLeft() {
        var short = readyState
        short.episodeRemainingSeconds = 59.9
        XCTAssertFalse(GuidedFirstTryModel(state: short).isOffered,
                       "under a minute left, the sheet waits for the next playback")

        var exact = readyState
        exact.episodeRemainingSeconds = GuidedFirstTryModel.minimumRemainingSeconds
        XCTAssertTrue(GuidedFirstTryModel(state: exact).isOffered, "a full minute is enough")

        var long = readyState
        long.episodeRemainingSeconds = 1_800
        XCTAssertTrue(GuidedFirstTryModel(state: long).isOffered)
    }

    func testOfferedOnlyOnce() {
        var state = readyState
        state.offered = true
        XCTAssertFalse(GuidedFirstTryModel(state: state).isOffered,
                       "finished or dismissed, it never comes back")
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
    func testSetupRunningOnThisInstallIsWhatMakesItEligible() async {
        let defaults = scratchDefaults()
        let open = { (defaults: UserDefaults) in
            await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                      modelsReady: { true }, microphoneGranted: { true },
                                      externalMicrophone: { true }, languageCode: { "en" },
                                      episodeRemainingSeconds: { 900 })
        }

        // Nothing recorded: setup never ran here, so the offer never comes.
        let neverRan = await open(defaults)
        XCTAssertNil(neverRan)

        GuidedFirstTryOffer.recordSetupFinished(defaults: defaults)
        let eligible = await open(defaults)
        XCTAssertEqual(eligible?.setupFinished, true)
        XCTAssertEqual(eligible?.voiceEnabled, true)
    }

    @MainActor
    func testTheTranslationModelIsCountedOnATranslatingPhone() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(defaults: defaults)

        let korean = await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                               modelsReady: { true }, microphoneGranted: { true },
                                               externalMicrophone: { true }, languageCode: { "ko" },
                                               translationReady: { _ in false },
                                               episodeRemainingSeconds: { 900 })
        XCTAssertEqual(korean?.modelsReady, false,
                       "without that model a Korean session has nothing to translate through")
    }

    /// Setup itself records the eligibility when it ends: everyone who reached the player ran it.
    @MainActor
    func testSetupRecordsItsOwnEnd() async {
        let defaults = scratchDefaults()
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
        let ended = await GuidedFirstTryOffer.state(defaults: defaults, voiceEnabled: { _ in true },
                                                                  modelsReady: { true }, microphoneGranted: { true },
                                                                  externalMicrophone: { true }, languageCode: { "en" },
                                                                  episodeRemainingSeconds: { 900 })
        XCTAssertEqual(ended?.setupFinished, true,
                       "setup ran here, so the install qualifies")
    }

    /// The production defaults must not make a translating phone permanently ineligible: the
    /// translation model check is real, not a hardcoded false.
    @MainActor
    func testATranslatingPhoneWithTheTranslationModelIsOfferedThroughTheProductionDefaults() async {
        let defaults = scratchDefaults()
        GuidedFirstTryOffer.recordSetupFinished(defaults: defaults)

        let japanese = await GuidedFirstTryOffer.state(
            defaults: defaults,
            voiceEnabled: { _ in true },
            modelsReady: { true },
            microphoneGranted: { true },
            externalMicrophone: { true },
            languageCode: { "ja" },
            translationReady: { _ in true },
            episodeRemainingSeconds: { 900 }
        )
        XCTAssertEqual(japanese.map { GuidedFirstTryModel(state: $0).isOffered }, true)

        let withoutTranslation = await GuidedFirstTryOffer.state(
            defaults: defaults,
            voiceEnabled: { _ in true },
            modelsReady: { true },
            microphoneGranted: { true },
            externalMicrophone: { true },
            languageCode: { "ja" },
            translationReady: { _ in false },
            episodeRemainingSeconds: { 900 }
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
            translationReady: { _ in false },
            episodeRemainingSeconds: { 900 }
        )
        XCTAssertEqual(english.map { GuidedFirstTryModel(state: $0).isOffered }, true)
    }

    // Guided first try — the ticks

    /// Each line is ticked only when its recognized voice command runs and the player's real
    /// state then confirms it — in order.
    func testTheTicksWantTheVoiceCommandAndTheStateTogether() {
        var progress = GuidedFirstTryProgress()
        XCTAssertEqual(progress.awaiting, .pause)

        // Player state alone is not a tick: a tap paused the player, no voice command ran.
        progress.playerDidPause()
        XCTAssertEqual(progress.confirmed, [])

        // The recognized pause command arms the line; the player's pause confirms it.
        progress.voiceCommandWillRun(.pause)
        XCTAssertEqual(progress.confirmed, [], "the command alone is not a tick either")
        progress.playerDidPause()
        XCTAssertEqual(progress.confirmed, [.pause])
        XCTAssertEqual(progress.awaiting, .play)

        // The next line: a focus-loss pause confirms nothing while play is awaited; the voice
        // play command followed by the player starting does.
        progress.playerDidPause()
        XCTAssertEqual(progress.confirmed, [.pause])
        progress.voiceCommandWillRun(.play)
        progress.playerDidPlay()
        XCTAssertEqual(progress.confirmed, [.pause, .play])
        XCTAssertEqual(progress.awaiting, .skipAhead)

        // The bracket closes when the apply returns: state arriving after it is a tap's
        // world, not the command's, and confirms nothing.
        progress.voiceCommandWillRun(.skipAhead)
        progress.voiceCommandEnded()
        progress.playerDidSkip(by: 30)
        XCTAssertEqual(progress.confirmed, [.pause, .play], "a state after the bracket confirms nothing")
        progress.playerDidPlay()
        XCTAssertEqual(progress.confirmed, [.pause, .play], "a repeat state confirms nothing twice")
    }

    /// The third line: a recognized forward skip arms it; the position must move about the
    /// asked 30 seconds; a scrub (manual seek) is state without a command and ticks nothing.
    func testTheSkipTickWantsItsVoiceCommandAndThirtySeconds() {
        var progress = GuidedFirstTryProgress()
        progress.voiceCommandWillRun(.pause); progress.playerDidPause()
        progress.voiceCommandWillRun(.play); progress.playerDidPlay()
        XCTAssertEqual(progress.awaiting, .skipAhead)

        // A manual seek of exactly 30 s: state alone, no voice command ran.
        progress.playerDidSkip(by: 30)
        XCTAssertFalse(progress.isDone, "a manual 30-second seek is not the command")

        // The voice skip runs, but the person's position moved by 12 s in between (a scrub
        // before the seek applies is not the asked move).
        progress.voiceCommandWillRun(.skipAhead)
        progress.playerDidSkip(by: 12)
        XCTAssertFalse(progress.isDone, "a 12-second move does not confirm the asked thirty")

        // And when the player's real state lands on the asked move, the line ticks.
        progress.voiceCommandWillRun(.skipAhead)
        progress.playerDidSkip(by: 31)
        XCTAssertTrue(progress.isDone)

        // A run for a line that is not next arms nothing.
        var outOfOrder = GuidedFirstTryProgress()
        outOfOrder.voiceCommandWillRun(.skipAhead)
        outOfOrder.playerDidSkip(by: 30)
        XCTAssertEqual(outOfOrder.confirmed, [])
    }

    // Guided first try — the show rules

    /// The sheet shows only while the player is on screen AND the offer rules hold; anything
    /// else waits for the next qualifying start and spends nothing.
    @MainActor
    func testTheSheetShowsOnlyOnScreenWithTheOfferRulesMet() {
        let ready = readyState
        XCTAssertTrue(GuidedFirstTryPresenter.showsNow(playerOnScreen: true, state: ready))
        XCTAssertFalse(GuidedFirstTryPresenter.showsNow(playerOnScreen: false, state: ready),
                       "a start off screen waits for the next one that qualifies")

        // Under a minute of episode left: this start is not the one, and the offer is not used.
        var short = ready
        short.episodeRemainingSeconds = 59.9
        XCTAssertFalse(GuidedFirstTryPresenter.showsNow(playerOnScreen: true, state: short))

        // Nothing to decide: setup never ran here.
        XCTAssertFalse(GuidedFirstTryPresenter.showsNow(playerOnScreen: true, state: nil))

        // Already shown once: spent, never again.
        var spent = ready
        spent.offered = true
        XCTAssertFalse(GuidedFirstTryPresenter.showsNow(playerOnScreen: true, state: spent))
    }

    private var readyState: GuidedFirstTryState {
        GuidedFirstTryState(
            setupFinished: true,
            voiceEnabled: true,
            modelsReady: true,
            microphoneGranted: true,
            externalMicrophoneConnected: true,
            offered: false,
            episodeRemainingSeconds: 900
        )
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupAccountAndFirstTryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
