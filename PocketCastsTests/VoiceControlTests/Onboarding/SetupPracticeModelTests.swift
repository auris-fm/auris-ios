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
    /// person's episode there, or install the handoff on the account screen.
    @MainActor
    func testTheDownloadFinishingAfterPracticeLaterStartsNothing() {
        let defaults = scratchDefaults()
        var model = SetupPracticeModel(downloadReady: false, defaults: defaults)
        var flow = SetupFlowModel(defaults: defaults)
        var pauses = 0
        let session = PracticeSession(
            model: model,
            handoff: PracticePlaybackHandoff(),
            pauseTheirPlayback: { pauses += 1 },
            makePlayer: { nil }
        )
        session.begin(downloadPercent: 40)
        XCTAssertEqual(pauses, 0, "premise: the clip has not started, the models are not down")

        session.practiceLater(&flow)
        session.end()

        // The step is gone; the download finishing must not reach it.
        session.downloadBecameReady()
        session.updateDownload(percent: 100)
        session.tick()

        XCTAssertEqual(flow.step, .account, "practice later leaves for step 5")
        XCTAssertEqual(pauses, 0, "and nothing starts the clip afterwards")
        XCTAssertNil(session.player)
    }

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupPracticeModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
