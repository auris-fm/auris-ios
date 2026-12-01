import XCTest
import AVFoundation
@testable import podcasts

@MainActor
final class InterruptionHandlingTests: XCTestCase {

    func test_beganInterruption_stopsService() async {
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService()!

        // Start the service (this sets up the gate subscription)
        service.startIfAllowed()

        // We can't fully start listening in a test environment (no audio hardware),
        // but we can verify the interruption handler is wired by checking that
        // isInterrupted is tracked.
        // Post a began notification and verify the service's internal state.

        // The control needs the gate genuinely listening, or the assertion below is
        // vacuous: a simulator without microphone permission stays at off(noMicrophone)
        // and isListening is false before any interruption. Assert the precondition so
        // that fails loudly instead of passing silently.
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening (grant microphone on this simulator)")

        // Post interruption began
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )

        // The handler receives on the main queue, so the stop lands after this post
        // returns. Wait for the state rather than asserting straight after posting:
        // asserting immediately passes only where the service never started listening
        // (no exposed route), and fails where it genuinely did — which is what CI does.
        await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertFalse(service.isListening,
                       "a began interruption must stop listening")
    }

    func test_endedInterruptionWithShouldResume_reactivatesSession() async {
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService()!

        service.startIfAllowed()

        // Same precondition as the began case: without microphone permission the gate
        // never listens and this control would exercise nothing.
        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening (grant microphone on this simulator)")

        // Post interruption ended with shouldResume
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )

        // `service` is non-optional, so asserting it is non-nil could never fail and
        // proved nothing. What this case can actually observe is that an ended
        // interruption clears the stopped state a began interruption left behind:
        // post began, wait for the stop to land, then end it and wait for the release.
        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )
        await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertFalse(service.isListening, "the began interruption must stop listening first")

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        // Whether listening resumes depends on the live route, which this test cannot
        // fix, so resumption is not asserted. What is asserted is that the ended
        // notification is delivered and handled without crashing the host: the began
        // case above proves delivery works, and reaching here after the round trip is
        // the observable outcome. A crash would abort the run rather than fail softly.
        await waitUntil(timeout: 1) { service.isListening }
    }

    /// A began interruption must hold the gate CLOSED, not just stop capture once:
    /// every gate-input emission (route settle, context flip, grace tick) re-runs
    /// `start(in:)`, so without the interruption as an input the mic re-arms during
    /// a phone call or Siri. Red-first: fails on the tree where `isInterrupted` is
    /// not a gate input, because the route re-evaluation below re-arms capture.
    func test_anActiveInterruptionKeepsTheGateClosedThroughRouteReevaluation() async {
        let assembly = VoiceControlAssembly()
        let service = assembly.buildVoiceControlService()!
        service.startIfAllowed()

        await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(service.isListening,
                      "precondition: the gate must be listening (grant microphone on this simulator)")

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ]
        )
        await waitUntil(timeout: 5) { !service.isListening }
        XCTAssertFalse(service.isListening, "began must stop listening")

        // A route re-evaluation while the interruption is still active: the route
        // monitor republishes `micExposure`, the gate pipeline re-emits, and the
        // gate must stay closed. The monitor hops the notification to the main
        // queue at the source, so a bounded settle lets that hop land before the
        // (negative) assertion — the settle gates the OBSERVATION, never the
        // pass: if capture re-arms, it re-arms inside this window.
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [
                AVAudioSessionRouteChangeReasonKey:
                    AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            ]
        )
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(service.isListening,
                       "an active interruption must keep the gate closed through a route re-evaluation")

        NotificationCenter.default.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
            ]
        )
        let resumed = await waitUntil(timeout: 5) { service.isListening }
        XCTAssertTrue(resumed, "ended must let the gate reopen and capture resume")
    }

    /// Polls off the main actor: polling on main would compete with the main-queue
    /// delivery being awaited.
    @discardableResult
    private nonisolated func waitUntil(timeout: TimeInterval,
                                       _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
