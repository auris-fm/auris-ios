import XCTest
@testable import podcasts

/// The four-step setup flow model: step order, progress counting, resume persistence and the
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
        XCTAssertEqual(model.stepCount, 4)
    }

    func testEveryStepReportsItsOneBasedNumber() {
        XCTAssertEqual(SetupStep.allCases.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(SetupStep.allCases, [.headset, .microphone, .wakeWord, .account])
    }

    func testAdvancingWalksTheStepsInOrder() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance()
        XCTAssertEqual(model.step, .microphone)
        model.advance()
        XCTAssertEqual(model.step, .wakeWord)
        model.advance()
        XCTAssertEqual(model.step, .account)
    }

    func testAdvancingPastTheLastStepDoesNotCrash() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance(); model.advance(); model.advance()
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

    /// Step 2 is shown only with an external microphone connected (spec, "Microphone"): a headset
    /// unplugged while step 2 is up, and a resume at step 2 with no headset in, both go back to
    /// step 1 — its waiting state says what is missing.
    func testStepTwoIsLeftForStepOneWhenTheExternalMicrophoneIsGone() {
        var model = SetupFlowModel(defaults: defaults)
        model.advance()
        XCTAssertEqual(model.step, .microphone)

        // Unplugged while step 2 is up.
        model.ensureExternalMicrophone(hasExternalMicrophone: false)
        XCTAssertEqual(model.step, .headset)
        XCTAssertEqual(SetupFlowModel(defaults: defaults).step, .headset,
                       "the move back to step 1 is persisted")

        // A resume at step 2 with no headset in.
        model.jumpTo(.microphone)
        var resumed = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(resumed.step, .microphone)
        resumed.ensureExternalMicrophone(hasExternalMicrophone: false)
        XCTAssertEqual(resumed.step, .headset)
    }

    func testStepTwoStaysWithAnExternalMicrophone_andOtherStepsDoNotDependOnIt() {
        var model = SetupFlowModel(defaults: defaults)
        model.jumpTo(.microphone)
        model.ensureExternalMicrophone(hasExternalMicrophone: true)
        XCTAssertEqual(model.step, .microphone)

        model.jumpTo(.wakeWord)
        model.ensureExternalMicrophone(hasExternalMicrophone: false)
        XCTAssertEqual(model.step, .wakeWord, "step 3 is not left when the headset goes")

        model.jumpTo(.account)
        model.ensureExternalMicrophone(hasExternalMicrophone: false)
        XCTAssertEqual(model.step, .account)
    }

    func testTheOpeningPlaysOnlyOncePerInstall() {
        var model = SetupFlowModel(defaults: defaults)
        XCTAssertTrue(model.shouldPlayOpening)

        model.markOpeningPlayed()
        XCTAssertFalse(model.shouldPlayOpening)

        let reloaded = SetupFlowModel(defaults: defaults)
        XCTAssertFalse(reloaded.shouldPlayOpening)
    }

    /// Developer replay: a done flow opens again from step 1; the account and all data stay.
    func testReplayReopensADoneFlowAtTheHeadsetStep() {
        var model = SetupFlowModel(defaults: defaults)
        model.jumpTo(.account)
        model.markDone()
        XCTAssertTrue(model.isDone)

        SetupFlowModel.replay(defaults: defaults)

        let replayed = SetupFlowModel(defaults: defaults)
        XCTAssertFalse(replayed.isDone)
        XCTAssertEqual(replayed.step, .headset)
    }
}
