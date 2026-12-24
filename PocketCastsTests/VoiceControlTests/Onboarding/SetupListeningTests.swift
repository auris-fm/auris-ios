import XCTest
@testable import podcasts

/// What first-run setup lets the microphone do (voice-control-core.md: `SetupAllowsListening`
/// and the step-3 `ModelsReady` exception; onboarding.md "Listening during setup"), read from
/// the setup flow the app stores.
final class SetupListeningTests: XCTestCase {
    private let suite = "SetupListeningTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func listening(firstRunRequested: Bool = false, isSignedIn: Bool = false) -> SetupListening {
        SetupListening.current(defaults: defaults, firstRunRequested: firstRunRequested, isSignedIn: isSignedIn)
    }

    func testAFinishedSetupLeavesListeningToTheGatesOwnConditions() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.markDone()
        XCTAssertEqual(listening(), .finished)
        XCTAssertTrue(SetupListening.finished.allowsListening)
    }

    func testAnInstallThatNeverRanSetupIsTreatedAsFinished() {
        // An upgraded install has no setup keys: it must not be silenced by the onboarding rule.
        XCTAssertEqual(listening(firstRunRequested: false), .finished)
    }

    func testABegunSetupAtStepOneDoesNotAllowListening() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted()
        XCTAssertEqual(listening(), .notAllowed)
        XCTAssertFalse(SetupListening.notAllowed.allowsListening)
        XCTAssertEqual(SetupListening.notAllowed.setupAllowsListeningCondition,
                       .blocked(reason: "setup_not_finished"))
    }

    func testTheOpeningBeforeTheFlowIsPresentedDoesNotAllowListening() {
        // First run, before `willPresent` records the step: the opening never listens.
        XCTAssertEqual(listening(firstRunRequested: true), .notAllowed)
    }

    func testStepsTwoAndFiveDoNotAllowListening() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted()
        flow.jumpTo(.microphone)
        XCTAssertEqual(listening(), .notAllowed, "step 2 (microphone permission) never listens")
        flow.jumpTo(.account)
        XCTAssertEqual(listening(), .notAllowed, "step 5 (account) never listens")
    }

    func testStepThreeAllowsListeningBeforeTheModels_andRunsOnlyTheWakeWordStage() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted()
        flow.jumpTo(.wakeWord)
        let atWakeWord = listening()
        XCTAssertEqual(atWakeWord, .wakeWord)
        XCTAssertTrue(atWakeWord.allowsListening)
        XCTAssertTrue(atWakeWord.allowsListeningBeforeModels,
                      "the bundled wake-word stage works before the download finishes")
        XCTAssertTrue(atWakeWord.runsWakeWordStageOnly,
                      "nothing past the wake word runs on step 3")
        XCTAssertEqual(atWakeWord.setupAllowsListeningCondition, .allowed)
    }

    /// Step 3 is the only step that listens; steps 1, 2 and 4 never do.
    func testOnlyStepThreeListens() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted()
        for step in [SetupStep.headset, .microphone, .account] {
            flow.jumpTo(step)
            let atStep = listening()
            XCTAssertEqual(atStep, .notAllowed, "\(step) never listens")
            XCTAssertFalse(atStep.allowsListening)
        }
    }

    /// Setup is never presented to a signed-in user, so a stored step is not "setup in progress"
    /// for them: `SetupAllowsListening` stays allowed and voice works.
    func testAStoredStepPlusSignedIn_allowsListening() {
        var flow = SetupFlowModel(defaults: defaults)
        flow.recordStarted() // stored step 1 (.headset), not done

        let signedIn = listening(isSignedIn: true)
        XCTAssertEqual(signedIn, .finished)
        XCTAssertTrue(signedIn.allowsListening)
        XCTAssertEqual(signedIn.setupAllowsListeningCondition, .allowed)

        let setup = GateSetup.resolved(enabledByUser: .allowed, deviceSupported: .allowed,
                                       modelsReady: .allowed, setupListening: signedIn)
        XCTAssertTrue(setup.setupAllowsListening.isAllowed)
        XCTAssertTrue(setup.isReady)

        // Signed out again, the stored step counts again.
        XCTAssertEqual(listening(isSignedIn: false), .notAllowed)
    }

    /// The gate's setup question with the onboarding rules applied: step 3's exception makes
    /// `ModelsReady` allowed without the models, every other step keeps it.
    func testResolvedSetup_appliesTheModelsExceptionOnlyOnStepThree() {
        let blockedModels = GateCondition.blocked(reason: "router_not_ready")

        let wake = GateSetup.resolved(enabledByUser: .allowed, deviceSupported: .allowed,
                                      modelsReady: blockedModels, setupListening: .wakeWord)
        XCTAssertTrue(wake.modelsReady.isAllowed)
        XCTAssertTrue(wake.setupAllowsListening.isAllowed)
        XCTAssertTrue(wake.isReady)

        let account = GateSetup.resolved(enabledByUser: .allowed, deviceSupported: .allowed,
                                         modelsReady: blockedModels, setupListening: .notAllowed)
        XCTAssertEqual(account.modelsReady, blockedModels)
        XCTAssertFalse(account.isReady)

        let headset = GateSetup.resolved(enabledByUser: .allowed, deviceSupported: .allowed,
                                         modelsReady: .allowed, setupListening: .notAllowed)
        XCTAssertFalse(headset.setupAllowsListening.isAllowed)
        XCTAssertFalse(headset.isReady)
    }
}
