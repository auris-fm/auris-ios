import AVFoundation
import XCTest
@testable import podcasts

/// One practice run, shared by step 4 and the guided first try: the clip plays on its own, the
/// person's episode stops first, and the download and the commands land in the same model.
@MainActor
final class PracticeSessionTests: XCTestCase {
    func testBeginningPausesTheirEpisodeBeforeTheClipStarts() {
        let pauser = PauserSpy()
        let player = SessionPlayerSpy()
        let events = EventLog()
        player.events = events

        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: true, defaults: scratch()),
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: { pauser.pause(); events.log("paused-theirs") },
            makePlayer: { player }
        )
        session.begin(downloadPercent: nil)

        XCTAssertEqual(events.entries, ["paused-theirs", "play"],
                       "the episode stops before the clip, so the two never play together")
        XCTAssertEqual(pauser.pauses, 1)
        XCTAssertNotNil(session.player)
    }

    func testAnUnfinishedDownloadStartsTheClipWhenItFinishes() {
        let player = SessionPlayerSpy()
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: false, defaults: scratch()),
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: {},
            makePlayer: { player }
        )

        session.begin(downloadPercent: 40)
        XCTAssertNil(session.player, "nothing plays while the models are still downloading")
        XCTAssertEqual(session.model.downloadPercent, 40)

        session.updateDownload(percent: 100)
        session.downloadBecameReady()

        XCTAssertNotNil(session.player, "a finished download starts practice")
        XCTAssertEqual(session.model.currentCommand, .pause)
    }

    func testEndStopsTheClipAndHandsVoiceBack() async {
        let handoff = PracticePlaybackHandoff()
        let player = SessionPlayerSpy()
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: true, defaults: scratch()),
            handoff: handoff,
            pauseTheirPlayback: {},
            makePlayer: { player }
        )
        session.begin(downloadPercent: nil)

        session.end()

        XCTAssertFalse(player.playing, "the clip stops with the step")
        XCTAssertNil(session.player)
        // With nothing installed the executor's handoff answers false, the ordinary path.
        let tookAfterEnd = await handoff.take(.pause)
        XCTAssertFalse(tookAfterEnd, "voice goes back to the ordinary pipeline")
    }

    // MARK: - the real clip player

    func testTheRealClipPlayerReportsASeekAndTheClipMoves() {
        guard let url = SetupPracticeClip.url() else {
            return XCTFail("onboarding-practice.mp3 must ship in the app bundle")
        }
        let player = ClipPracticePlayer(clipURL: url)
        defer { player.end() }
        waitUntilReady(player)

        XCTAssertFalse(player.isSeeking)
        player.skip(by: 30)
        XCTAssertTrue(player.isSeeking, "a seek in flight must be visible to the step")

        let landed = expectation(description: "the seek completes")
        // The completion clears the flag on the next main-queue turn; polling main keeps the test on
        // the same actor the app uses without a fixed sleep.
        func poll() {
            if !player.isSeeking {
                landed.fulfill()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
        wait(for: [landed], timeout: 5)
        XCTAssertFalse(player.isSeeking, "and it clears once the seek lands")
        XCTAssertGreaterThan(player.currentPosition, 0, "the clip really moved: a landed jump, not a flag")
    }

    func testAnEarlierSeekCompletingDoesNotEndTheLaterOne() {
        var ownership = SeekOwnership()
        let first = ownership.begin()
        let second = ownership.begin()
        XCTAssertTrue(ownership.isSeeking)

        ownership.complete(first)
        XCTAssertTrue(ownership.isSeeking, "the first seek finishing says nothing about the second")

        ownership.complete(second)
        XCTAssertFalse(ownership.isSeeking)
    }

    func testTheLatestSeekClearsTheFlagHoweverItEnded() {
        var ownership = SeekOwnership()
        let token = ownership.begin()
        ownership.complete(token)
        XCTAssertFalse(ownership.isSeeking,
                       "a seek that did not land still ends the wait: the step reads the position next")
    }

    func testEndingTheClipStopsWaiting() {
        var ownership = SeekOwnership()
        let token = ownership.begin()
        ownership.reset()
        XCTAssertFalse(ownership.isSeeking)

        ownership.complete(token)
        XCTAssertFalse(ownership.isSeeking, "a completion after the clip went away changes nothing")
    }

    /// A seek only means something on a loaded item; the clip loads asynchronously from the bundle.
    private func waitUntil(_ condition: @escaping () -> Bool) {
        let done = expectation(description: "condition")
        var polls = 0
        func poll() {
            polls += 1
            if condition() || polls > 100 {
                done.fulfill()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
        wait(for: [done], timeout: 5)
    }

    private func waitUntilReady(_ player: ClipPracticePlayer) {
        let ready = expectation(description: "the clip loaded")
        var polls = 0
        func poll() {
            polls += 1
            if player.isReadyToSeek || polls > 100 {
                ready.fulfill()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { poll() }
        }
        poll()
        wait(for: [ready], timeout: 5)
    }

    private func scratch() -> UserDefaults {
        let name = "PracticeSessionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

private final class EventLog {
    private(set) var entries: [String] = []
    func log(_ entry: String) { entries.append(entry) }
}

private final class PauserSpy: PlaybackManagerPracticePauser {
    private(set) var pauses = 0
    func pause() { pauses += 1 }
}

private final class SessionPlayerSpy: SetupPracticePlayer {
    var playing = false
    var position: TimeInterval = 0
    var isSeeking = false
    var events: EventLog?

    var isCurrentlyPlaying: Bool { playing }
    var currentPosition: TimeInterval { position }

    func play() { playing = true; events?.log("play") }
    func pause() { playing = false; events?.log("pause") }
    func end() { playing = false }
    func skip(by seconds: Int) { position += TimeInterval(seconds) }
}
