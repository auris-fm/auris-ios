import XCTest
@testable import podcasts

/// The five-step setup flow model: step order, progress counting, resume persistence and the
/// terminal state that reaching the player marks done.
final class SetupFlowModelTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "SetupFlowModelTests")
        defaults.removePersistentDomain(forName: "SetupFlowModelTests")
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: "SetupFlowModelTests")
        super.tearDown()
    }

    func testFreshInstallStartsAtTheHeadsetStep() {
        var model = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(model.step, .headset)
        XCTAssertEqual(model.stepNumber, 1)
        XCTAssertEqual(model.stepCount, 5)
    }

    func testEveryStepReportsItsOneBasedNumber() {
        XCTAssertEqual(SetupStep.allCases.map(\.number), [1, 2, 3, 4, 5])
        XCTAssertEqual(SetupStep.allCases, [.headset, .microphone, .wakeWord, .commands, .account])
    }

    func testAdvancingWalksTheStepsInOrder() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance()
        XCTAssertEqual(model.step, .microphone)
        model.advance()
        XCTAssertEqual(model.step, .wakeWord)
        model.advance()
        XCTAssertEqual(model.step, .commands)
        model.advance()
        XCTAssertEqual(model.step, .account)
    }

    func testAdvancingPastTheLastStepDoesNotCrash() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance(); model.advance(); model.advance(); model.advance()
        model.advance()
        XCTAssertEqual(model.step, .account)
    }

    func testJumpingToTheAccountStepIsHowListenWithoutVoiceSkipsVoiceSteps() {
        var model = SetupFlowModel(defaults: defaults)
        model.jumpTo(.account)
        XCTAssertEqual(model.step, .account)
    }

    func testTheCurrentStepSurvivesARestart() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance()
        model.advance()

        let reloaded = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(reloaded.step, .wakeWord)
    }

    func testReachingThePlayerMarksTheFlowDoneAndWipesTheResumePoint() {
        var model = SetupFlowModel(defaults: defaults)
        model.jumpTo(.account)
        model.markDone()

        XCTAssertTrue(model.isDone)
        let reloaded = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(reloaded.step, .headset, "a done flow must not resume")
        XCTAssertTrue(reloaded.isDone)
    }

    func testTheOpeningPlaysOnlyOncePerInstall() {
        var model = SetupFlowModel(defaults: defaults)
        XCTAssertTrue(model.shouldPlayOpening)

        model.markOpeningPlayed()
        XCTAssertFalse(model.shouldPlayOpening)

        let reloaded = SetupFlowModel(defaults: defaults)
        XCTAssertFalse(reloaded.shouldPlayOpening)
    }
}
