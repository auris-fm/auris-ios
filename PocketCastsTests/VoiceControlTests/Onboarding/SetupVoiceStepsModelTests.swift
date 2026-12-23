import AVFoundation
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

    /// Spec: step 1 "shows its name when one connects". The name is the connected input's
    /// `portName` from the current route's inputs; the generic label when the route names no
    /// external input.
    func testStepOneConnectedLine_takesTheInputsPortNameFromTheRoute() {
        let airpods = [AudioPort(portType: .bluetoothHFP, uid: "a", portName: "AirPods")]
        XCTAssertEqual(ExternalMicrophoneProbe.connectedTitle(for: airpods), "AirPods · Connected")

        let route = [
            AudioPort(portType: .builtInMic, uid: "b", portName: "iPhone Microphone"),
            AudioPort(portType: .headsetMic, uid: "h", portName: "  Wired Headset  "),
        ]
        XCTAssertEqual(ExternalMicrophoneProbe.connectedTitle(for: route), "Wired Headset · Connected",
                       "the external input's name, trimmed, not the built-in microphone's")

        XCTAssertEqual(ExternalMicrophoneProbe.connectedTitle(for: [AudioPort(portType: .headsetMic, uid: "h")]),
                       L10n.onboardingSetupHeadsetConnected, "a blank port name falls back to the generic label")
        XCTAssertEqual(ExternalMicrophoneProbe.connectedTitle(for: [AudioPort(portType: .bluetoothHFP, uid: "a", portName: "  ")]),
                       L10n.onboardingSetupHeadsetConnected)
        XCTAssertEqual(ExternalMicrophoneProbe.connectedTitle(for: []), L10n.onboardingSetupHeadsetConnected)
        XCTAssertEqual(L10n.onboardingSetupHeadsetConnected, "External microphone · Connected")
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
    /// step 1; choosing one writes the choice, starts its download once, and the offer hides so
    /// step 1 shows the headset check. The flow stays on step 1: step 2 is shown only once an
    /// external microphone connects (spec, "Microphone": "Shown only with an external
    /// microphone connected").
    @MainActor
    func testStepOneOffersTheLanguagesOnAnUnsupportedPhone_andChoosingShowsTheHeadsetCheck() {
        let defaults = scratchDefaults()
        let store = OnboardingVoiceLanguageStore(defaults: defaults)
        var starts: [String] = []
        let offer = VoiceLanguageOfferModel(
            phoneLanguage: "it",
            store: store,
            startDownload: { starts.append($0) }
        )
        XCTAssertTrue(offer.showsOffer, "an Italian phone gets the offer on step 1")

        var flow = SetupFlowModel(defaults: defaults)
        XCTAssertEqual(flow.step, .headset)
        offer.choose("en")

        XCTAssertEqual(defaults.string(forKey: OnboardingVoiceLanguageStore.defaultsKey), "en", "the choice is written")
        XCTAssertEqual(starts, ["en"], "the chosen language's download starts, once")
        XCTAssertFalse(offer.showsOffer, "the offer hides after the choice; step 1 shows the headset check")
        XCTAssertEqual(flow.step, .headset, "choosing a language does not skip the headset check")

        // The headset check is step 1's own way on: with an external mic connected, Continue
        // goes to step 2.
        let headset = SetupHeadsetModel.hasExternalMicrophone(true)
        if headset.canContinue { flow.advance() }
        XCTAssertEqual(flow.step, .microphone, "step 2 follows once an external microphone is connected")
        XCTAssertTrue(VoiceSettings(defaults: defaults).isVoiceEnabled(), "voice stays on: a language is usable now")
        XCTAssertTrue(offer.showsOffer == false)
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

    /// onboarding.md, step 3: "The screen shows a wave while it listens". The wave is up while
    /// the model is listening and goes away once the name is heard.
    func testTheWaveShowsWhileListeningAndGoesAwayOnceTheNameIsHeard() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()
        XCTAssertTrue(model.showsListeningWave, "the wave is up while step 3 listens")

        model.showRetryHint()
        XCTAssertTrue(model.showsListeningWave, "a miss keeps listening, so the wave stays")

        model.heardWakeWord(in: &flow)
        XCTAssertFalse(model.isListening, "hearing the name ends listening")
        XCTAssertFalse(model.showsListeningWave, "the wave is gone once the name is heard")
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
