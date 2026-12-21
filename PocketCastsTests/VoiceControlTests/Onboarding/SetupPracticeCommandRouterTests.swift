import XCTest
@testable import podcasts

/// Maps the voice pipeline's playback intents onto step 4's practice commands, and refuses
/// everything that is not one of the three commands practice asks for.
final class SetupPracticeCommandRouterTests: XCTestCase {
    func testPauseIntentMapsToThePauseCommand() {
        XCTAssertEqual(SetupPracticeCommandRouter.command(for: .pause), .pause)
    }

    func testResumeIntentMapsToThePlayCommand() {
        XCTAssertEqual(SetupPracticeCommandRouter.command(for: .resume), .play)
    }

    func testAForwardSeekOfThirtySecondsMapsToTheSkipCommand() {
        XCTAssertEqual(SetupPracticeCommandRouter.command(for: .seekRelative(deltaSeconds: 30, direction: .forward)), .skipAhead)
    }

    func testASeekOfSomeOtherLengthIsNotTheSkipCommand() {
        XCTAssertNil(SetupPracticeCommandRouter.command(for: .seekRelative(deltaSeconds: 15, direction: .forward)))
        XCTAssertNil(SetupPracticeCommandRouter.command(for: .seekRelative(deltaSeconds: nil, direction: .forward)))
        XCTAssertNil(SetupPracticeCommandRouter.command(for: .seekRelative(deltaSeconds: 30, direction: .backward)))
    }

    func testNextEpisodeAndAbsoluteSeeksAreNotPracticeCommands() {
        XCTAssertNil(SetupPracticeCommandRouter.command(for: .nextEpisode))
        XCTAssertNil(SetupPracticeCommandRouter.command(for: .seekTo(positionSeconds: 30)))
    }

    func testPracticeOnlyAcceptsTheCommandItIsWaitingFor() {
        var bridge = SetupPracticePlayerBridge(player: PracticePlayerSpy(playing: true, position: 8))
        var model = SetupPracticeModel(downloadReady: true)
        XCTAssertTrue(bridge.accepts(.pause, in: model))
        XCTAssertFalse(bridge.accepts(.skipAhead, in: model), "practice asks for pause first")

        bridge.voiceCommand(.pause, in: &model)
        bridge.playerStateChanged(in: &model)
        XCTAssertTrue(bridge.accepts(.play, in: model))
    }
}
/// The practice screen's live line: what the player is doing right now, shown beside the command.
final class SetupPracticeLiveLineTests: XCTestCase {
    func testTheLineShowsPlayingWithTheClockWhileTheClipPlays() {
        let line = SetupPracticeLiveLine.make(playing: true, position: 8)
        XCTAssertEqual(line, "Playing · 00:08")
    }

    func testTheLineShowsPausedWithTheClockWhenTheClipIsPaused() {
        let line = SetupPracticeLiveLine.make(playing: false, position: 10)
        XCTAssertEqual(line, "Paused · 00:10")
    }

    func testTheClockPadsSecondsAndGoesPastAMinute() {
        XCTAssertEqual(SetupPracticeLiveLine.clock(5), "00:05")
        XCTAssertEqual(SetupPracticeLiveLine.clock(44), "00:44")
        XCTAssertEqual(SetupPracticeLiveLine.clock(75), "01:15")
        XCTAssertEqual(SetupPracticeLiveLine.clock(-3), "00:00", "a negative position never renders")
    }
}
