import Combine
import XCTest
@testable import podcasts

/// Step 4 — the three-command practice. Each command is confirmed against the player's real
/// state before the next one is offered, and an unfinished download sends the practice later.
final class SetupPracticeModelTests: XCTestCase {
    func testPracticeStartsWithPause() {
        let model = SetupPracticeModel(downloadReady: true)
        XCTAssertEqual(model.currentCommand, .pause)
        XCTAssertNil(model.downloadPercent)
    }

    func testEachCommandAdvancesOnlyWhenThePlayerConfirmsIt() {
        var model = SetupPracticeModel(downloadReady: true)

        model.playerDidPause()
        XCTAssertEqual(model.currentCommand, .play)

        model.playerDidPlay()
        XCTAssertEqual(model.currentCommand, .skipAhead)

        model.playerDidSkip(by: 30)
        XCTAssertEqual(model.currentCommand, .done)
    }

    func testAPauseConfirmationWithoutThePlayerBeingPausedDoesNotCount() {
        var model = SetupPracticeModel(downloadReady: true)
        model.playerDidPlay()
        XCTAssertEqual(model.currentCommand, .pause, "a play event cannot confirm the pause command")
    }

    func testSkipMustMoveThePositionByTheAskedAmount() {
        var model = SetupPracticeModel(downloadReady: true)
        model.playerDidPause()
        model.playerDidPlay()

        model.playerDidSkip(by: 10)
        XCTAssertEqual(model.currentCommand, .skipAhead, "10 seconds does not confirm a 30-second skip")

        model.playerDidSkip(by: 30)
        XCTAssertEqual(model.currentCommand, .done)
    }

    func testAnUnfinishedDownloadShowsPercentAndOffersPracticeLater() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.commands)
        var model = SetupPracticeModel(downloadReady: false)

        model.updateDownload(percent: 62)
        XCTAssertNil(model.currentCommand)
        XCTAssertEqual(model.downloadPercent, 62)

        model.practiceLater(in: &flow)
        XCTAssertEqual(flow.step, .account)
        XCTAssertTrue(model.movedPracticeToGuidedFirstTry)
    }

    func testPracticingLaterIsNotPossibleOnceTheModelsAreReady() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.commands)
        var model = SetupPracticeModel(downloadReady: true)
        model.practiceLater(in: &flow)
        XCTAssertFalse(model.movedPracticeToGuidedFirstTry)
    }

    func testFinishPracticeGoesToTheAccountStep() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.commands)
        var model = SetupPracticeModel(downloadReady: true)
        model.finish(in: &flow)
        XCTAssertEqual(flow.step, .account)
    }

    func testThePracticeClipShipsInTheBundle() {
        XCTAssertNotNil(
            Bundle.main.url(forResource: "onboarding-practice", withExtension: "mp3"),
            "the practice clip must ship in the app bundle as onboarding-practice.mp3"
        )
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupPracticeModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

/// A download that finishes while the person is on step 4 has to start practice there and then;
/// otherwise the step shows "Getting voice ready" forever.
final class SetupPracticeReadinessTests: XCTestCase {
    func testADownloadThatFinishesOnTheStepStartsPractice() {
        let defaults = UserDefaults(suiteName: "SetupPracticeReadinessTests-\(UUID().uuidString)")!
        var model = SetupPracticeModel(downloadReady: false, defaults: defaults)
        XCTAssertNil(model.currentCommand, "nothing to ask for until the models are there")

        model.updateDownload(percent: 62)
        XCTAssertEqual(model.downloadPercent, 62)

        model.downloadBecameReady()

        XCTAssertTrue(model.downloadReady)
        XCTAssertEqual(model.currentCommand, .pause, "the first command appears as soon as it can run")
        XCTAssertNil(model.downloadPercent, "and the download line goes away")
    }

    func testAReadyStepIsNotRewoundByALateReadiness() {
        let defaults = UserDefaults(suiteName: "SetupPracticeReadinessTests-\(UUID().uuidString)")!
        var model = SetupPracticeModel(downloadReady: true, defaults: defaults)
        model.record(.pause)
        model.playerDidPause() // "Auris, pause" confirmed: the step now asks for play
        XCTAssertEqual(model.currentCommand, .play)

        model.downloadBecameReady()

        XCTAssertEqual(model.currentCommand, .play, "a ready step keeps the command it is on")
        XCTAssertNil(model.downloadPercent)
    }

    /// "Practice later" then the download finishing must not start the clip over step 5, pause the
    /// person's episode there, or install the handoff. The session owns the subscription, so this
    /// is the production wiring: `begin` subscribes, `end` cancels.
    @MainActor
    func testTheDownloadFinishingAfterPracticeLaterStartsNothing() {
        let source = DownloadReadinessSourceStub()
        var pauses = 0
        var madePlayers = 0
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: false),
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: { pauses += 1 },
            makePlayer: { madePlayers += 1; return nil },
            downloadSource: source
        )

        session.begin(downloadPercent: 0)
        source.send(percent: 40, isReady: false)
        XCTAssertEqual(pauses, 0, "premise: nothing has started, the models are not down")
        XCTAssertEqual(madePlayers, 0)

        var flow = SetupFlowModel(defaults: scratchDefaults())
        session.practiceLater(&flow)
        session.end()

        source.send(percent: 100, isReady: true)

        XCTAssertEqual(flow.step, .account, "practice later leaves for step 5")
        XCTAssertEqual(pauses, 0, "and the download finishing starts no clip")
        XCTAssertNil(session.player)
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupPracticeModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
/// The session owns the download subscription: it starts with the step and ends with it. This is
/// the production wiring — nothing here reaches into a view.
final class SetupPracticeDownloadTests: XCTestCase {
    /// "Practice later" then the download finishing must not start the clip over step 5, pause the
    /// person's episode there, or install the handoff on the account screen.
    @MainActor
    func testTheDownloadFinishingAfterPracticeLaterStartsNothing() {
        let source = DownloadReadinessSourceStub()
        var pauses = 0
        var madePlayers = 0
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: false),
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: { pauses += 1 },
            makePlayer: { madePlayers += 1; return nil },
            downloadSource: source
        )

        session.begin(downloadPercent: 0)
        source.send(percent: 40, isReady: false)
        XCTAssertEqual(pauses, 0, "premise: nothing starts while the models are not down")
        XCTAssertEqual(madePlayers, 0)

        var flow = SetupFlowModel(defaults: scratchDefaults())
        session.practiceLater(&flow)
        session.end()

        source.send(percent: 100, isReady: true)

        XCTAssertEqual(flow.step, .account, "practice later leaves for step 5")
        XCTAssertEqual(pauses, 0, "and the download finishing starts no clip there")
        XCTAssertEqual(madePlayers, 0, "no player is even built")
        XCTAssertNil(session.player)
    }

    /// While the step is still open the same session does start when the models arrive.
    @MainActor
    func testTheDownloadFinishingOnTheStepStartsThePractice() {
        let source = DownloadReadinessSourceStub()
        var pauses = 0
        let session = PracticeSession(
            model: SetupPracticeModel(downloadReady: false),
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: { pauses += 1 },
            makePlayer: { PracticePlayerStub() },
            downloadSource: source
        )

        session.begin(downloadPercent: 10)
        XCTAssertEqual(pauses, 0, "premise: nothing to play yet")

        source.send(percent: 100, isReady: true)

        XCTAssertEqual(pauses, 1, "their episode stops for the clip, on the step they are on")
        session.end()
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupPracticeDownloadTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

/// A download the test drives by hand.
@MainActor
private final class DownloadReadinessSourceStub: DownloadReadinessSource {
    private let subject = PassthroughSubject<DownloadReadinessUpdate, Never>()

    var updates: AnyPublisher<DownloadReadinessUpdate, Never> { subject.eraseToAnyPublisher() }

    func send(percent: Int, isReady: Bool) {
        subject.send(DownloadReadinessUpdate(percent: percent, isReady: isReady))
    }
}

/// The smallest player the session can drive.
private final class PracticePlayerStub: SetupPracticePlayer {
    private var playing = false
    var isCurrentlyPlaying: Bool { playing }
    var currentPosition: TimeInterval { 0 }
    var isSeeking: Bool { false }

    func play() { playing = true }
    func pause() { playing = false }
    func skip(by seconds: Int) {}
    func end() { playing = false }
}
