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

    // Step 1 — the unsupported-language offer

    /// A phone whose language has no voice support is offered the 8 supported languages on
    /// step 1; choosing one starts its download once and continues the flow at step 2.
    @MainActor
    func testStepOneOffersTheLanguagesOnAnUnsupportedPhone_andChoosingContinuesTheFlow() {
        let defaults = scratchDefaults()
        let store = OnboardingVoiceLanguageStore(defaults: defaults)
        var starts: [String] = []
        let offer = VoiceLanguageOfferModel(
            phoneLanguage: "it",
            store: store,
            startDownload: { starts.append($0) }
        )
        XCTAssertTrue(offer.showsOffer, "an Italian phone gets the offer on step 1")

        var advance = SetupAdvance(flow: SetupFlowModel(defaults: defaults), settings: VoiceSettings(defaults: defaults))
        XCTAssertEqual(advance.flow.step, .headset)
        offer.choose("en")
        advance.languageChosen()

        XCTAssertEqual(defaults.string(forKey: OnboardingVoiceLanguageStore.defaultsKey), "en", "the choice is written")
        XCTAssertEqual(starts, ["en"], "the chosen language's download starts, once")
        XCTAssertEqual(advance.flow.step, .microphone, "choosing a language continues the flow at step 2")
        XCTAssertTrue(advance.settings.isVoiceEnabled(), "voice stays on: a language is usable now")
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

    /// The pipeline posts `.onboardingWakeWordHeard` when it hears the name, and step 3 is its only
    /// reader: the post is what has to move the flow on, not a direct call.
    @MainActor
    func testHearingTheWakeWordAdvancesStepThree() async {
        let defaults = UserDefaults(suiteName: "SetupVoiceStepsModelTests-\(UUID().uuidString)")!
        defaults.set(SetupStep.wakeWord.rawValue, forKey: SetupFlowModel.resumeKey)
        var flow = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(flow.step, .wakeWord)

        let heard = expectation(description: "step 3 heard the wake word")
        var model = SetupWakeWordModel()
        let observer = NotificationCenter.default.addObserver(
            forName: .onboardingWakeWordHeard, object: nil, queue: .main
        ) { _ in
            model.heardWakeWord(in: &flow)
            heard.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        NotificationCenter.default.post(name: .onboardingWakeWordHeard, object: nil)
        await fulfillment(of: [heard], timeout: 2)

        XCTAssertEqual(flow.step, .commands, "hearing the name moves step 3 on")
        XCTAssertTrue(model.didHearYou)
    }
}
