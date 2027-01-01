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

    /// onboarding.md, step 3: hearing the name ends listening; "Continue" — not the detection —
    /// is what goes to step 4. The flow must not move on the event alone.
    func testStepThreeAcknowledgesTheHeardWakeWordWithoutAdvancing() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()
        XCTAssertFalse(model.didHearYou)

        model.heardWakeWord()
        XCTAssertTrue(model.didHearYou)
        XCTAssertEqual(flow.step, .wakeWord, "the detection alone does not move the flow on")

        flow.advance()
        XCTAssertEqual(flow.step, .account, "Continue goes to step 4")
    }

    /// Step 3 listens as it opens (onboarding.md: "The screen shows a wave while it listens"),
    /// a miss keeps listening, and hearing the name ends listening — the view draws the wave in
    /// its listening branch and the heard panel once `didHearYou`.
    func testListeningEndsOnlyWhenTheNameIsHeard() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()
        XCTAssertTrue(model.isListening, "step 3 listens as it opens")
        XCTAssertFalse(model.didHearYou, "the heard panel is not shown yet")

        model.showRetryHint()
        XCTAssertTrue(model.isListening, "a miss keeps listening")
        XCTAssertFalse(model.didHearYou)

        model.heardWakeWord()
        XCTAssertFalse(model.isListening, "hearing the name ends listening")
        XCTAssertTrue(model.didHearYou, "the heard panel replaces the wave")
    }

    func testTheRetryHintKeepsListeningInsteadOfAdvancing() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var model = SetupWakeWordModel()

        model.showRetryHint()
        XCTAssertTrue(model.isListening)
        XCTAssertEqual(flow.step, .wakeWord)
    }

    // Step 3 — the miss hint (onboarding.md: "If nothing is detected, it suggests moving the mic
    // closer and keeps listening"; a miss is 8 seconds of active listening with no detection).

    func testEightSecondsOfActiveListeningWithoutDetectionShowsTheHintAndKeepsListening() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })

        model.captureChanged(running: true)
        clock.advance(by: 7.9)
        model.tick()
        XCTAssertFalse(model.retryHintShown, "7.9 s of listening is not a miss")

        clock.advance(by: 0.1)
        model.tick()
        XCTAssertTrue(model.retryHintShown, "8 s of active listening with no detection is a miss")
        XCTAssertTrue(model.isListening, "a miss keeps listening")
        XCTAssertEqual(flow.step, .wakeWord)
    }

    func testTimeWhileCaptureIsBlockedDoesNotCountTowardTheMiss() {
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })

        // 5 s listening, then the gate blocks capture for 20 s of wall time.
        model.captureChanged(running: true)
        clock.advance(by: 5)
        model.tick()
        model.captureChanged(running: false)

        clock.advance(by: 20)
        model.tick()
        XCTAssertFalse(model.retryHintShown, "blocked time is not active listening")

        // Capture resumes: the remaining 3 s of active listening make the miss.
        model.captureChanged(running: true)
        clock.advance(by: 2.9)
        model.tick()
        XCTAssertFalse(model.retryHintShown)
        clock.advance(by: 0.1)
        model.tick()
        XCTAssertTrue(model.retryHintShown, "5 s + 3 s of active listening is the miss")
    }

    func testTheHintShownOnceStaysAndLaterListeningDoesNotResetIt() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })

        model.captureChanged(running: true)
        clock.advance(by: 8)
        model.tick()
        XCTAssertTrue(model.retryHintShown)

        // More listening, a blocked stretch, and a later detection: the hint stays as it was.
        clock.advance(by: 30)
        model.tick()
        XCTAssertTrue(model.retryHintShown)
        model.captureChanged(running: false)
        clock.advance(by: 10)
        model.captureChanged(running: true)
        clock.advance(by: 20)
        model.tick()
        XCTAssertTrue(model.retryHintShown, "a later miss does not reset or clear the hint")

        model.heardWakeWord()
        XCTAssertTrue(model.didHearYou)
        XCTAssertEqual(flow.step, .wakeWord, "hearing the name does not move the flow on")
    }

    func testNoHintBeforeCaptureRunsOrOnceTheNameWasHeard() {
        var flow = SetupFlowModel(defaults: scratchDefaults())
        flow.jumpTo(.wakeWord)
        var clock = TestClock()
        var model = SetupWakeWordModel(now: { clock.now })

        // Capture is not running yet: ticks count nothing.
        clock.advance(by: 60)
        model.tick()
        XCTAssertFalse(model.retryHintShown)

        model.captureChanged(running: true)
        clock.advance(by: 8)
        model.tick()
        XCTAssertTrue(model.retryHintShown)

        // Once the name was heard the miss clock is dead: more ticks show nothing new.
        model.heardWakeWord()
        XCTAssertFalse(model.isListening)

        var freshModel = SetupWakeWordModel(now: { clock.now })
        freshModel.heardWakeWord()
        clock.advance(by: 600)
        freshModel.tick()
        XCTAssertFalse(freshModel.retryHintShown, "a heard name ends the miss clock for good")
    }

    // MARK: - helpers

    private final class TestClock {
        private(set) var now: TimeInterval = 1_000
        func advance(by seconds: TimeInterval) { now += seconds }
    }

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
            model.heardWakeWord()
            heard.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        NotificationCenter.default.post(name: .onboardingWakeWordHeard, object: nil)
        await fulfillment(of: [heard], timeout: 2)

        XCTAssertTrue(model.didHearYou)
        XCTAssertEqual(flow.step, .wakeWord, "the detection alone does not move step 3 on; Continue does")
    }

    /// A miss hint belongs to listening: once the wake word is detected it must be gone.
    func testHearingTheWakeWordClearsTheMissHint() {
        var model = SetupWakeWordModel()
        model.showRetryHint()
        model.heardWakeWord()
        XCTAssertFalse(model.retryHintShown, "the heard state has no miss hint")
    }

    /// The heard-state footnote under the panel belongs to the downloading state only: with the
    /// voice ready the screen shows nothing under the panel.
    func testTheGoOnFootlineIsAbsentOnceTheVoiceIsReady() {
        var model = SetupWakeWordModel()
        model.heardWakeWord()
        XCTAssertNotNil(model.heardFootline(downloadPercent: 62), "downloading: the go-on line shows")
        XCTAssertNil(model.heardFootline(downloadPercent: nil), "voice ready: nothing under the panel")
    }
}
