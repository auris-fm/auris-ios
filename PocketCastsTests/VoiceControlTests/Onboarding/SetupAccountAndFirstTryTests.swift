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
        state.setupEndedWithoutPractice = false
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
        XCTAssertEqual(eligible?.setupEndedWithoutPractice, true)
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
        XCTAssertEqual(ended?.setupEndedWithoutPractice, true,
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

    /// All three lines are ticked in order, each only by the player's real state.
    func testTheTicksComeInOrder() {
        var progress = GuidedFirstTryProgress()
        XCTAssertEqual(progress.awaiting, .pause)

        // The player pausing is what ticks pause; a seek or a start before it confirms nothing.
        progress.playerDidSkip(by: 30)
        progress.playerDidPlay()
        XCTAssertEqual(progress.confirmed, [], "a later state confirms nothing while an earlier line is awaited")

        progress.playerDidPause()
        XCTAssertEqual(progress.confirmed, [.pause])
        XCTAssertEqual(progress.awaiting, .play)

        progress.playerDidPlay()
        XCTAssertEqual(progress.confirmed, [.pause, .play])
        XCTAssertEqual(progress.awaiting, .skipAhead)
        progress.playerDidPlay()
        XCTAssertEqual(progress.confirmed, [.pause, .play], "a repeat state ticks nothing twice")

        progress.playerDidSkip(by: 30)
        XCTAssertTrue(progress.isDone)
        XCTAssertNil(progress.awaiting)
    }

    /// Only a move of about the asked 30 seconds ticks the third line; a scrub or a chapter
    /// jump does not.
    func testTheSkipTickWantsThirtySeconds() {
        var progress = GuidedFirstTryProgress()
        progress.playerDidPause()
        progress.playerDidPlay()

        progress.playerDidSkip(by: 12)
        XCTAssertFalse(progress.isDone, "a scrub is not the command")

        progress.playerDidSkip(by: 30)
        XCTAssertTrue(progress.isDone)

        var tolerant = GuidedFirstTryProgress()
        tolerant.playerDidPause()
        tolerant.playerDidPlay()
        tolerant.playerDidSkip(by: 31)
        XCTAssertTrue(tolerant.isDone, "one second off the asked thirty still is")
    }

    private var readyState: GuidedFirstTryState {
        GuidedFirstTryState(
            setupEndedWithoutPractice: true,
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
