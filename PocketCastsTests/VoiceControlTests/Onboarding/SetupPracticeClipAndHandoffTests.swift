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
        var model = SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())

        bridge.voiceCommandForTest(.pause, in: &model)
        player.playing = false
        bridge.playerStateChanged(in: &model)
        bridge.voiceCommandForTest(.play, in: &model)
        player.playing = true
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .skipAhead)

        bridge.voiceCommandForTest(.skipAhead, in: &model)
        // Mid-seek the player reports the target, not where it will land. That must not confirm.
        player.seeking = true
        player.position = 40
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .skipAhead, "a position read mid-seek is not a landing")

        player.seeking = false
        player.position = 39.6 // keyframe seeking lands slightly short
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .done)
    }

    func testPlaybackDriftPastAStaleBaselineDoesNotConfirmASkip() {
        let player = PlayerSpy()
        player.position = 10
        var bridge = setupBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())
        bridge.voiceCommandForTest(.pause, in: &model)
        player.playing = false
        bridge.playerStateChanged(in: &model)
        bridge.voiceCommandForTest(.play, in: &model)
        player.playing = true
        bridge.playerStateChanged(in: &model)

        // No skip was ever asked for; ordinary playback runs past thirty seconds, then a pause
        // arrives from somewhere else. Nothing may confirm the jump.
        player.position = 45
        player.playing = false
        bridge.playerStateChanged(in: &model)

        XCTAssertEqual(model.currentCommand, .skipAhead)
    }

    func testAPausePracticeDidNotAskForConfirmsNothing() {
        let player = PlayerSpy()
        player.playing = true
        var bridge = setupBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())
        XCTAssertEqual(model.currentCommand, .pause)

        // Headset out, an interruption: the player stopped, but the person did not say "pause", so
        // the step still asks for one.
        player.playing = false
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .pause, "only the command on screen may confirm")

        // They say it, and the player really stops.
        player.playing = true
        bridge.voiceCommandForTest(.pause, in: &model)
        player.playing = false
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .play)
    }

    func testOnlyTheCommandOnScreenIsTaken() {
        let player = PlayerSpy()
        var bridge = setupBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())
        XCTAssertEqual(model.currentCommand, .pause)

        var tookJump = false
        SetupPracticeCommandRouter.voiceIntent(.seekRelative(deltaSeconds: 30, direction: .forward), into: &bridge, model: &model)
        tookJump = model.currentCommand != .pause
        XCTAssertFalse(tookJump, "a jump ahead is not the command on screen")
        XCTAssertEqual(player.skips, [], "and it must not reach the player")

        SetupPracticeCommandRouter.voiceIntent(.pause, into: &bridge, model: &model)
        XCTAssertEqual(player.pauseCount, 1)
    }

    @MainActor
    func testTheExecutorHandsPlaybackToPracticeWhileItIsOnScreen() async {
        let player = PlayerSpy()
        var bridge = setupBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true, defaults: scratchDefaults())
        let handoff = PracticePlaybackHandoff()
        handoff.install { intent in
            SetupPracticeCommandRouter.voiceIntent(intent, into: &bridge, model: &model)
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
        SetupPracticePlayerBridge(player: player)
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
    mutating func voiceCommandForTest(_ command: SetupPracticeCommand, in model: inout SetupPracticeModel) {
        _ = voiceCommand(command, in: &model)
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
    func end() { playing = false }

    /// Moves the position the way a real seek does: instantly, unless the case is pretending the
    /// seek is still in flight.
    func skip(by seconds: Int) {
        skips.append(seconds)
        if !seeking { position += TimeInterval(seconds) }
    }
}
/// The bridge must not confirm a jump while the player reports a seek still in flight.
final class SetupPracticeSeekingPlayerTests: XCTestCase {
    func testTheSkipWaitsForTheSeekToFinish() {
        // A mid-seek position read is the seek's target, not where the clip landed.
        let spy = SeekingPlayerSpy(seeking: true, position: 40)
        var bridge = bridge(over: spy)
        var model = SetupPracticeModel(downloadReady: true)
        commandPauseAndPlay(&bridge, player: spy, model: &model)
        bridge.voiceCommand(.skipAhead, in: &model)

        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .skipAhead)

        spy.seeking = false
        spy.position = 69.5
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .done)
    }


    private func bridge(over player: SeekingPlayerSpy) -> SetupPracticePlayerBridge {
        let name = "SetupPracticeSeekingPlayerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return SetupPracticePlayerBridge(player: player)
    }

    private func commandPauseAndPlay(_ bridge: inout SetupPracticePlayerBridge, player: SeekingPlayerSpy, model: inout SetupPracticeModel) {
        bridge.voiceCommand(.pause, in: &model)
        player.playing = false
        bridge.playerStateChanged(in: &model)
        bridge.voiceCommand(.play, in: &model)
        player.playing = true
        bridge.playerStateChanged(in: &model)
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
    func end() { playing = false }
    func skip(by seconds: Int) { if !seeking { position += TimeInterval(seconds) } }
}
