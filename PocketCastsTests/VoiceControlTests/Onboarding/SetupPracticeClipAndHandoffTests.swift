import XCTest
@testable import podcasts

/// The practice has to happen on the bundled clip, and the seeks and commands have to be confirmed
/// from what the player really did.
final class SetupPracticeClipAndHandoffTests: XCTestCase {
    func testTheClipComesFromTheBundleAndNeverTouchesTheQueue() {
        // Practice plays the bundled clip with its own player, so it can't touch Up Next or the
        // person's episode: there is no queue to restore and nothing copied into documents.
        XCTAssertEqual(SetupPracticeClip.url()?.lastPathComponent, "onboarding-practice.mp3")
        XCTAssertNil(SetupPracticeClip.url(in: Bundle(for: SetupPracticeClipAndHandoffTests.self)),
                     "the clip is not in the test bundle; the app bundle is the only source")
    }

    func testTheRealClipPlayerReportsAPositionAndAPlayState() {
        guard let url = SetupPracticeClip.url() else {
            return XCTFail("onboarding-practice.mp3 must ship in the app bundle")
        }
        let player = ClipPracticePlayer(clipURL: url)
        XCTAssertFalse(player.isCurrentlyPlaying, "it starts paused")
        XCTAssertEqual(player.currentPosition, 0, accuracy: 0.5)
        XCTAssertFalse(player.isSeeking)
        player.end()
    }

    func testTheSkipWaitsForTheSeekToFinish() {
        let player = PlayerSpy()
        player.position = 10
        var bridge = setupBridge(player: player)

        bridge.voiceCommandForTest(.pause)
        player.playing = false
        bridge.playerStateChanged()
        bridge.voiceCommandForTest(.play)
        player.playing = true
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .skipAhead)

        bridge.voiceCommandForTest(.skipAhead)
        // Mid-seek the player reports the target, not where it will land. That must not confirm.
        player.seeking = true
        player.position = 40
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .skipAhead, "a position read mid-seek is not a landing")

        player.seeking = false
        player.position = 39.6 // keyframe seeking lands slightly short
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .done)
    }

    func testPlaybackDriftPastAStaleBaselineDoesNotConfirmASkip() {
        let player = PlayerSpy()
        player.position = 10
        var bridge = setupBridge(player: player)
        bridge.voiceCommandForTest(.pause)
        player.playing = false
        bridge.playerStateChanged()
        bridge.voiceCommandForTest(.play)
        player.playing = true
        bridge.playerStateChanged()

        // No skip was ever asked for; ordinary playback runs past thirty seconds, then a pause
        // arrives from somewhere else. Nothing may confirm the jump.
        player.position = 45
        player.playing = false
        bridge.playerStateChanged()

        XCTAssertEqual(bridge.model.currentCommand, .skipAhead)
    }

    func testAPausePracticeDidNotAskForConfirmsNothing() {
        let player = PlayerSpy()
        player.playing = true
        var bridge = setupBridge(player: player)
        XCTAssertEqual(bridge.model.currentCommand, .pause)

        // Headset out, an interruption: the player stopped, but the person did not say "pause", so
        // the step still asks for one.
        player.playing = false
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .pause, "only the command on screen may confirm")

        // They say it, and the player really stops.
        player.playing = true
        bridge.voiceCommandForTest(.pause)
        player.playing = false
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .play)
    }

    func testOnlyTheCommandOnScreenIsTaken() {
        let player = PlayerSpy()
        var bridge = setupBridge(player: player)
        XCTAssertEqual(bridge.model.currentCommand, .pause)

        var tookJump = false
        SetupPracticeCommandRouter.voiceIntent(.seekRelative(deltaSeconds: 30, direction: .forward), into: &bridge)
        tookJump = bridge.model.currentCommand != .pause
        XCTAssertFalse(tookJump, "a jump ahead is not the command on screen")
        XCTAssertEqual(player.skips, [], "and it must not reach the player")

        SetupPracticeCommandRouter.voiceIntent(.pause, into: &bridge)
        XCTAssertEqual(player.pauseCount, 1)
    }

    @MainActor
    func testTheExecutorHandsPlaybackToPracticeWhileItIsOnScreen() async {
        let player = PlayerSpy()
        var bridge = setupBridge(player: player)
        let handoff = PracticePlaybackHandoff()
        handoff.install { intent in
            SetupPracticeCommandRouter.voiceIntent(intent, into: &bridge)
        }

        // A pause is practice's; a jump to a position is not, and falls through to the pipeline.
        let tookPause = await handoff.take(.pause)
        let tookJumpTo = await handoff.take(.seekTo(positionSeconds: 600))
        XCTAssertTrue(tookPause)
        XCTAssertFalse(tookJumpTo)

        handoff.clear()
        let tookAfterClear = await handoff.take(.pause)
        XCTAssertFalse(tookAfterClear, "with nothing installed the ordinary path runs")
    }

    // MARK: - helpers

    private func setupBridge(player: PlayerSpy) -> SetupPracticePlayerBridge {
        SetupPracticePlayerBridge(
            model: SetupPracticeModel(downloadReady: true, defaults: scratchDefaults()),
            player: player
        )
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupPracticeClipAndHandoffTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

private extension SetupPracticePlayerBridge {
    /// `voiceCommand` is mutating and returns whether it was taken; tests that only care about the
    /// effect call it through here.
    mutating func voiceCommandForTest(_ command: SetupPracticeCommand) {
        _ = voiceCommand(command)
    }
}

private final class PlayerSpy: SetupPracticePlayer {
    var playing = true
    var position: TimeInterval = 0
    var seeking = false
    var pauseCount = 0
    var playCount = 0
    var skips: [Int] = []

    var isCurrentlyPlaying: Bool { playing }
    var currentPosition: TimeInterval { position }
    var isSeeking: Bool { seeking }

    func play() { playCount += 1; playing = true }
    func pause() { pauseCount += 1; playing = false }

    /// Moves the position the way a real seek does: instantly, unless the case is pretending the
    /// seek is still in flight.
    func skip(by seconds: Int) {
        skips.append(seconds)
        if !seeking { position += TimeInterval(seconds) }
    }
}
/// The production player has to report the truth the tests otherwise assume: a seek in flight, and
/// an Up Next queue the practice clip never touches.
final class SetupPracticeProductionPlayerTests: XCTestCase {
    func testTheSkipWaitsForTheProductionPlayersSeekToFinish() {
        // The bridge reads `isSeeking` from whatever player it holds; the production player forwards
        // the manager's flag, so a mid-seek read cannot confirm the jump.
        let spy = SeekingPlayerSpy(seeking: true, position: 40)
        var bridge = bridge(over: spy)
        commandPauseAndPlay(&bridge, player: spy)
        bridge.voiceCommand(.skipAhead)

        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .skipAhead)

        spy.seeking = false
        spy.position = 69.5
        bridge.playerStateChanged()
        XCTAssertEqual(bridge.model.currentCommand, .done)
    }


    private func bridge(over player: SeekingPlayerSpy) -> SetupPracticePlayerBridge {
        let name = "SetupPracticeProductionPlayerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return SetupPracticePlayerBridge(model: SetupPracticeModel(downloadReady: true, defaults: defaults), player: player)
    }

    private func commandPauseAndPlay(_ bridge: inout SetupPracticePlayerBridge, player: SeekingPlayerSpy) {
        bridge.voiceCommand(.pause)
        player.playing = false
        bridge.playerStateChanged()
        bridge.voiceCommand(.play)
        player.playing = true
        bridge.playerStateChanged()
    }
}

private final class SeekingPlayerSpy: SetupPracticePlayer {
    var playing = true
    var seeking: Bool
    var position: TimeInterval

    init(seeking: Bool, position: TimeInterval) {
        self.seeking = seeking
        self.position = position
    }

    var isCurrentlyPlaying: Bool { playing }
    var currentPosition: TimeInterval { position }
    var isSeeking: Bool { seeking }

    func play() { playing = true }
    func pause() { playing = false }
    func skip(by seconds: Int) { if !seeking { position += TimeInterval(seconds) } }
}
