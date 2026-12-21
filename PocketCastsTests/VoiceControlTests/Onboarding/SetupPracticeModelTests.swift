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