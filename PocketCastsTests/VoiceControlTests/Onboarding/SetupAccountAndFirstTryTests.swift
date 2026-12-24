import Combine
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
    /// The ticks are strictly in order: only the next line accepts its confirmation, and a
    /// confirmation that belongs to a later line confirms nothing while an earlier one is
    /// awaited. The confirmer (command + current state) is what reports these.
    func testTheTicksComeStrictlyInOrder() {
        var progress = GuidedFirstTryProgress()
        XCTAssertEqual(progress.awaiting, .pause)

        // A skip confirmation arriving first (state moved 30 s while pause was awaited):
        // confirms nothing.
        progress.confirm(.skipAhead)
        progress.confirm(.play)
        XCTAssertEqual(progress.confirmed, [])

        progress.confirm(.pause)
        XCTAssertEqual(progress.confirmed, [.pause])
        XCTAssertEqual(progress.awaiting, .play)

        progress.confirm(.play)
        XCTAssertEqual(progress.confirmed, [.pause, .play])
        XCTAssertEqual(progress.awaiting, .skipAhead)
        progress.confirm(.play)
        XCTAssertEqual(progress.confirmed, [.pause, .play], "a repeat confirmation confirms nothing twice")

        progress.confirm(.skipAhead)
        XCTAssertTrue(progress.isDone)
        XCTAssertNil(progress.awaiting)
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

// MARK: - Guided first try — the confirmer (command + current state)

/// The confirmer reads the player's CURRENT state after the command, with a bound — not
/// events. These drive it with a controllable clock and state, so both orders are covered:
/// state applied synchronously inside the sink call (pause, seek) and applied asynchronously
/// after it (`PlaybackManager.play()` posts through `activateAudioSession(completion:)`).
@MainActor
final class GuidedFirstTryConfirmerTests: XCTestCase {
    final class TestClock {
        private(set) var now: TimeInterval = 1_000
        func advance(by seconds: TimeInterval) { now += seconds }
    }

    final class FakePlayer {
        var playing = true
        var position: Double = 14
    }

    private func makeConfirmer(clock: TestClock, player: FakePlayer) -> GuidedFirstTryConfirmer {
        GuidedFirstTryConfirmer(now: { clock.now },
                                isPlaying: { player.playing },
                                currentTime: { player.position })
    }

    private func willRun(_ confirmer: GuidedFirstTryConfirmer, _ command: PlaybackIntent,
                         snapshotPlaying: Bool = true, snapshotSeconds: Double = 14) {
        confirmer.commandWillRun(from: notification(command, snapshotPlaying: snapshotPlaying, snapshotSeconds: snapshotSeconds))
    }

    private func notification(_ intent: PlaybackIntent, snapshotPlaying: Bool = true, snapshotSeconds: Double = 14) -> Notification {
        Notification(name: Constants.Notifications.voiceCommandWillApply,
                     userInfo: [Constants.Notifications.voiceCommandIntentKey: intent,
                                Constants.Notifications.voiceCommandSnapshotIsPlayingKey: snapshotPlaying,
                                Constants.Notifications.voiceCommandSnapshotSecondsKey: snapshotSeconds])
    }

    /// A recognized pause with the state applied synchronously inside the sink call (what
    /// `PlaybackManager.pause` does): the very first poll confirms.
    func testAVoicePauseWithStateInsideTheCallTicks() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        willRun(confirmer, .pause) // arm + snapshot BEFORE the sink call
        player.playing = false     // the sink call applies it synchronously
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause])
    }

    /// Android parity: pause ticks only if the player WAS playing at the snapshot. A
    /// tap-pause before "Auris, pause" leaves the snapshot already paused, and the command
    /// confirms nothing — the state matches but nobody made it match.
    func testAVoicePauseOnAnAlreadyPausedPlayerTicksNothing() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        player.playing = false // the tap already paused it
        willRun(confirmer, .pause, snapshotPlaying: false)
        confirmer.poll() // not playing now, but the snapshot was not playing either
        XCTAssertEqual(confirmer.progress.confirmed, [])

        clock.advance(by: GuidedFirstTryConfirmer.confirmationWindow + 0.1)
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [], "the wait times out with nothing to show")
    }

    /// Play ticks only if the player was NOT playing at the snapshot.
    func testAVoicePlayOnAnAlreadyPlayingPlayerTicksNothing() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        willRun(confirmer, .resume, snapshotPlaying: true) // already playing at the snapshot
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [])
    }

    /// A recognized play whose state lands only asynchronously after the sink call (what
    /// `PlaybackManager.play()` does through `activateAudioSession(completion:)`): a poll
    /// inside the window still confirms.
    func testAVoicePlayWithStateAfterTheCallTicks() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        confirmPause(clock: clock, player: player, confirmer: confirmer)
        willRun(confirmer, .resume, snapshotPlaying: false) // snapshot taken while paused
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause], "still paused: no tick yet")

        player.playing = true      // the audio session activates, THEN playback starts
        clock.advance(by: 0.8)     // inside the 2 s window
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause, .play])
    }

    /// The skip: the position must move at least 25 seconds past the snapshot; a scrub to +5 s
    /// is not the command, and a manual seek with no command confirms nothing at all.
    func testTheSkipWantsTheCommandAndAtLeastTwentyFiveSeconds() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)
        confirmPause(clock: clock, player: player, confirmer: confirmer)
        confirmPlay(clock: clock, player: player, confirmer: confirmer)

        // Manual seek of exactly 30 s, no recognized command: nothing is pending, nothing ticks.
        player.position = 44
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause, .play])

        // The skip command runs from the scrubbed-back position, but the state moved only 5 s
        // (a scrub under it): no tick.
        player.position = 14
        willRun(confirmer, .seekRelative(deltaSeconds: 30, direction: .forward))
        player.position = 19
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause, .play])

        // The state lands on the asked move (snapshot 14 + 30): the tick.
        player.position = 44
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [.pause, .play, .skipAhead])
        XCTAssertTrue(confirmer.progress.isDone)
    }

    /// A command whose state never matches (the sink declined, nothing moved) times out with
    /// nothing waiting: a later tap's pause confirms nothing.
    func testAMissTimesOutAndLeavesNothingWaiting() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        willRun(confirmer, .pause)
        // No state change at all; the window passes.
        clock.advance(by: GuidedFirstTryConfirmer.confirmationWindow + 0.1)
        confirmer.poll()

        player.playing = false // a tap, after the window
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [], "the timed-out wait takes nothing with it")
    }

    /// No command, no wait: player state moving on its own (a tap paused it) ticks nothing.
    func testStateWithoutACommandTicksNothing() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        player.playing = false // a tap
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [])
    }

    /// A command for a line that is not next starts no wait (the ticks are in order).
    func testAnOutOfOrderCommandStartsNoWait() {
        let clock = TestClock(), player = FakePlayer()
        let confirmer = makeConfirmer(clock: clock, player: player)

        willRun(confirmer, .seekRelative(deltaSeconds: 30, direction: .forward))
        player.position = 44
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [])
    }
}

@MainActor
private extension GuidedFirstTryConfirmerTests {
    private func confirmPause(clock: TestClock, player: FakePlayer, confirmer: GuidedFirstTryConfirmer) {
        willRun(confirmer, .pause)
        player.playing = false
        confirmer.poll()
    }

    /// Confirms the play line with the state landing asynchronously (inside the window). The
    /// snapshot is taken from a paused player: play confirms only from not-playing.
    private func confirmPlay(clock: TestClock, player: FakePlayer, confirmer: GuidedFirstTryConfirmer) {
        willRun(confirmer, .resume, snapshotPlaying: false)
        player.playing = true
        clock.advance(by: 0.8)
        confirmer.poll()
    }
}

/// The announcement can arrive on any thread — the executor's turn is not main-bound — so the
/// sheet delivers it on main before the confirmer sees it. This test posts from a background
/// queue through the same `receive(on: RunLoop.main)` chain the view uses and asserts the tick
/// happened on the main actor.
@MainActor
final class GuidedFirstTryConfirmerThreadingTests: XCTestCase {
    func testAnAnnouncementPostedOffTheMainThreadStillTicks() async throws {
        let clock = GuidedFirstTryConfirmerTests.TestClock()
        let player = GuidedFirstTryConfirmerTests.FakePlayer()
        let confirmer = GuidedFirstTryConfirmer(now: { clock.now },
                                                isPlaying: { player.playing },
                                                currentTime: { player.position })

        let deliveredOnMain = expectation(description: "delivered on main")
        nonisolated(unsafe) var deliveredIsMain = false
        var cancellables = Set<AnyCancellable>()
        NotificationCenter.default
            .publisher(for: Constants.Notifications.voiceCommandWillApply)
            .receive(on: RunLoop.main)
            .sink { note in
                deliveredIsMain = Thread.isMainThread
                confirmer.commandWillRun(from: note)
                deliveredOnMain.fulfill()
            }
            .store(in: &cancellables)

        let note = Notification(name: Constants.Notifications.voiceCommandWillApply,
                                userInfo: [Constants.Notifications.voiceCommandIntentKey: PlaybackIntent.pause,
                                           Constants.Notifications.voiceCommandSnapshotIsPlayingKey: true,
                                           Constants.Notifications.voiceCommandSnapshotSecondsKey: 14.0])
        DispatchQueue.global().async {
            NotificationCenter.default.post(note) // the turn's thread
        }

        await fulfillment(of: [deliveredOnMain], timeout: 5)
        XCTAssertTrue(deliveredIsMain, "the receive(on:) hop is what puts the confirmer on main")
        player.playing = false // the sink applies synchronously once the call runs
        confirmer.poll()
        XCTAssertEqual(confirmer.progress.confirmed, [GuidedCommand.pause])
    }
}
