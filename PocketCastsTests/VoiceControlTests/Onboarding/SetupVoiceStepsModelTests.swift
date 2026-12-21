import XCTest
@testable import podcasts

/// Steps 1–3 of setup: the headset check, the microphone permission hand-off and the wake-word
/// acknowledgement. These are the decisions; the screens are thin shells over them.
final class SetupVoiceStepsModelTests: XCTestCase {
    // Step 1 — headset / external microphone

    func testStepOneOffersContinueWhenAnExternalMicrophoneIsConnected() {
        let model = SetupHeadsetModel.hasExternalMicrophone(true)
        XCTAssertTrue(model.canContinue)
        XCTAssertFalse(model.showsListenWithoutVoiceHint)
    }

    func testStepOneKeepsListeningAndShowsTheHintWithoutAnExternalMicrophone() {
        let model = SetupHeadsetModel.hasExternalMicrophone(false)
        XCTAssertFalse(model.canContinue)
        XCTAssertTrue(model.showsListenWithoutVoiceHint)
    }

    func testListenWithoutVoiceTurnsVoiceOffAndGoesStraightToTheAccountStep() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.advance() // past the headset step's own position start
        flow.jumpTo(.headset)

        var model = SetupHeadsetModel.hasExternalMicrophone(false)
        model.listenWithoutVoice(in: &flow)

        XCTAssertTrue(model.didChooseNoVoice)
        XCTAssertEqual(flow.step, .account)
    }

    // Step 2 — microphone permission

    func testStepTwoAsksTheSystemOnlyWhenThePersonTapsAllow() {
        var model = SetupMicrophoneModel(permission: .notDetermined)
        XCTAssertFalse(model.didRequest)
        model.tappedAllow()
        XCTAssertTrue(model.didRequest)
    }

    func testGrantedMicrophoneAdvancesToTheWakeWordStep() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.microphone)
        var model = SetupMicrophoneModel(permission: .granted)
        model.resolve(in: &flow)
        XCTAssertEqual(flow.step, .wakeWord)
    }

    func testDeniedMicrophoneSkipsTheWakeWordByTurningVoiceOff() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.microphone)
        var model = SetupMicrophoneModel(permission: .denied)
        model.resolve(in: &flow)

        XCTAssertEqual(flow.step, .account)
        XCTAssertTrue(model.voiceTurnedOff)
    }

    func testStepTwoShowsTheSystemSheetOnlyOncePerInstall() {
        var model = SetupMicrophoneModel(permission: .notDetermined)
        let first = model.tappedAllow()
        XCTAssertTrue(first, "the first tap asks the system")
        XCTAssertFalse(model.tappedAllow(), "a second tap does not re-ask")
    }

    // Step 3 — wake word

    func testStepThreeAcknowledgesTheHeardWakeWordAndAdvances() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()
        XCTAssertFalse(model.didHearYou)

        model.heardWakeWord(in: &flow)
        XCTAssertTrue(model.didHearYou)
        XCTAssertEqual(flow.step, .commands)
    }

    func testTheRetryHintKeepsListeningInsteadOfAdvancing() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()

        model.showRetryHint()
        XCTAssertTrue(model.isListening)
        XCTAssertEqual(flow.step, .wakeWord)
    }

    // MARK: - helpers

    private func scratchDefaults() -> UserDefaults {
        let name = "SetupVoiceStepsModelTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}