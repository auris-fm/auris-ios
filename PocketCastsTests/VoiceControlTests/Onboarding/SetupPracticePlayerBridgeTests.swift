import XCTest
@testable import podcasts

/// The seam between step 4's practice and the real player: practice commands arrive, the player
/// is driven, and each confirmation is read back from actual playback state rather than order.
final class SetupPracticePlayerBridgeTests: XCTestCase {
    func testPauseCommandPausesTheClipAndThePauseConfirms() {
        let player = PracticePlayerSpy(playing: true, position: 8)
        var bridge = SetupPracticePlayerBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true)

        bridge.started()
        XCTAssertTrue(player.isPlaying)

        bridge.voiceCommand(.pause, in: &model)
        XCTAssertFalse(player.isPlaying, "the clip must actually pause")

        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .play)
    }

    func testPlayCommandResumesAndTheStateConfirms() {
        let player = PracticePlayerSpy(playing: false, position: 10)
        var bridge = SetupPracticePlayerBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true)
        bridge.started()
        bridge.voiceCommand(.pause, in: &model)
        bridge.playerStateChanged(in: &model)

        bridge.voiceCommand(.play, in: &model)
        XCTAssertTrue(player.isPlaying)

        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .skipAhead)
    }

    func testSkipIsConfirmedByThePositionMovingThirtySeconds() {
        let player = PracticePlayerSpy(playing: true, position: 14)
        var bridge = SetupPracticePlayerBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true)
        bridge.started()
        bridge.voiceCommand(.pause, in: &model); bridge.playerStateChanged(in: &model)
        bridge.voiceCommand(.play, in: &model); bridge.playerStateChanged(in: &model)

        bridge.voiceCommand(.skipAhead, in: &model)
        XCTAssertEqual(player.position, 44, accuracy: 0.5)

        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .done)
    }

    func testAMissedSkipIsNotConfirmed() {
        // A player that applies only part of the requested skip (a clip ending, a stalled seek).
        let player = PracticePlayerSpy(playing: true, position: 14)
        player.secondsActuallySkipped = 9
        var bridge = SetupPracticePlayerBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true)
        bridge.started()
        bridge.voiceCommand(.pause, in: &model); bridge.playerStateChanged(in: &model)
        bridge.voiceCommand(.play, in: &model); bridge.playerStateChanged(in: &model)

        bridge.voiceCommand(.skipAhead, in: &model)
        bridge.playerStateChanged(in: &model)
        XCTAssertEqual(model.currentCommand, .skipAhead, "a jump short of the asked 30 seconds cannot confirm it")
    }

    func testStoppingThePracticePausesTheClip() {
        let player = PracticePlayerSpy(playing: true, position: 5)
        var bridge = SetupPracticePlayerBridge(player: player)
        var model = SetupPracticeModel(downloadReady: true)
        bridge.started()
        bridge.stopped()
        XCTAssertFalse(player.isPlaying)
    }
}

/// A stand-in for the real player: records what practice asked for and reports a position that
/// moves only when a skip is actually applied.
final class PracticePlayerSpy: SetupPracticePlayer {
    private(set) var isPlaying: Bool
    private(set) var position: TimeInterval
    /// What the player really moves by, when it cannot honour the full request.
    var secondsActuallySkipped: Int?

    init(playing: Bool, position: TimeInterval) {
        self.isPlaying = playing
        self.position = position
    }

    var currentPosition: TimeInterval { position }
    var isCurrentlyPlaying: Bool { isPlaying }
    /// A spy seek is instantaneous unless a case says otherwise.
    var isSeeking = false

    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func end() { isPlaying = false }

    func skip(by seconds: Int) {
        position += TimeInterval(secondsActuallySkipped ?? seconds)
    }
}