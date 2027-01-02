import Combine
import XCTest
@testable import podcasts

/// Help & feedback releases the microphone while its feedback form is on screen
/// (voice-control-core.md `NotYieldingMic`): the form opens the yield request, the gate's
/// conflicts rule sees it and stops listening so keyboard dictation can use the mic, and
/// leaving the form (or the app going to the background) closes the request — listening
/// returns. Mirrors Android 288.
@MainActor
final class MicYieldTests: XCTestCase {
    // MARK: The request itself

    func test_aNewRequestIsClosed() {
        XCTAssertFalse(MicYieldRequest().open, "nothing has asked for the mic yet")
    }

    // MARK: The gate condition (Conflicts group)

    /// Red: a closed request must never block.
    func test_aClosedRequestDoesNotBlockTheGate() {
        let gate = Self.gate(notYieldingMic: .allowed)
        XCTAssertTrue(gate.state.isListening)
    }

    /// Red: an open request blocks the gate through the conflicts rule — the same path a call
    /// or another app's audio uses — so capture stops and the mic is released.
    func test_anOpenRequestBlocksTheGate() {
        let gate = Self.gate(notYieldingMic: .blocked(reason: "NotYieldingMic"))
        XCTAssertEqual(gate.state, .off(reason: .conflictBlocking))
    }

    /// The monitor republishes the conflicts with the request's state, so the gate chain
    /// re-resolves when the form opens or closes.
    func test_theMonitorCarriesTheRequestIntoTheConflicts() {
        let request = MicYieldRequest()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), micYieldRequest: request)

        request.open = true
        XCTAssertEqual(monitor.conflicts.notYieldingMic, .blocked(reason: "NotYieldingMic"))

        request.open = false
        XCTAssertEqual(monitor.conflicts.notYieldingMic, .allowed)
    }

    /// The backstop tick re-samples the conflicts from their live sources. That must never
    /// drop the yield: a few seconds into the form being open, capture must still be blocked.
    func test_recheckKeepsTheYieldBlockedWhileTheRequestIsOpen() {
        let request = MicYieldRequest()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), micYieldRequest: request)
        request.open = true
        XCTAssertEqual(monitor.conflicts.notYieldingMic, .blocked(reason: "NotYieldingMic"))

        monitor.recheck()

        XCTAssertEqual(monitor.conflicts.notYieldingMic, .blocked(reason: "NotYieldingMic"),
                       "the backstop tick must not wipe the yield")
    }

    /// A battery change rebuilds only its own conflict field; the yield survives it.
    func test_aBatteryChangeDoesNotWipeTheYield() {
        let request = MicYieldRequest()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), micYieldRequest: request)
        request.open = true

        NotificationCenter.default.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))

        XCTAssertEqual(monitor.conflicts.notYieldingMic, .blocked(reason: "NotYieldingMic"),
                       "a battery update must not drop the yield")
    }

    // MARK: Diagnostics

    /// Red: the blocked posture names the condition like every other conflict.
    func test_blockersNameTheCondition() {
        let posture = Self.posture(notYieldingMic: .blocked(reason: "NotYieldingMic"))
        XCTAssertTrue(MicLifecycleLogger.blockers(for: posture).contains("NotYieldingMic"))
    }

    /// Opening a screen that releases the mic is the user's own doing: the active-capture stop
    /// it causes logs INFO, not ERROR.
    func test_aMicYieldStopLogsInfo() {
        let sink = MicLifecycleLogSinkSpy()
        let logger = MicLifecycleLogger(sink: sink)

        logger.transition(
            posture: Self.posture(notYieldingMic: .blocked(reason: "NotYieldingMic")),
            route: Self.route,
            wasCapturing: true,
            isCapturing: false
        )

        XCTAssertEqual(sink.records.count, 1)
        XCTAssertEqual(sink.records[0].event, "mic_capture_stopped")
        XCTAssertEqual(sink.records[0].level, .info)
        XCTAssertEqual(sink.records[0].reasons, ["NotYieldingMic"])
    }

    // MARK: Settings status

    /// `NotYieldingMic` has no status row of its own: while the form is up the row behind it
    /// reads as if voice control were off (capture is not running), and returns to its usual
    /// status when the form closes.
    func test_theStatusRowReadsOffWhileTheRequestIsOpen() {
        let text = voiceControlStatusText(
            posture: Self.posture(notYieldingMic: .blocked(reason: "NotYieldingMic")),
            isListening: false
        )
        XCTAssertEqual(text, L10n.off)
    }

    // MARK: The feedback form's driver

    /// The form shows the mic is released while it is on screen and takes it back on leaving.
    func test_theDriverOpensAndClosesTheRequestWithTheFormVisibility() {
        let request = MicYieldRequest()
        let driver = MicYieldDriver(micYield: request)

        driver.formVisibilityChanged(true)
        XCTAssertTrue(request.open, "the form is on screen — the mic is released to the keyboard")

        driver.formVisibilityChanged(false)
        XCTAssertFalse(request.open, "leaving the form always gives the mic back")
    }

    /// Backgrounding ends the request; coming back with the form still on screen asks again.
    func test_backgroundEndsTheRequestAndReturningRestoresItWhileTheFormStaysUp() {
        let request = MicYieldRequest()
        let active = PassthroughSubject<Bool, Never>()
        let driver = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driver.formVisibilityChanged(true)

        active.send(false)
        XCTAssertFalse(request.open, "the app went to the background — the request ends")

        active.send(true)
        XCTAssertTrue(request.open, "the form is still on screen — the mic is asked for again")
    }

    /// The active state alone never opens the request: no form on screen, no mic yield.
    func test_theActiveStateAloneNeverOpensTheRequest() {
        let request = MicYieldRequest()
        let active = PassthroughSubject<Bool, Never>()
        let driver = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())

        active.send(false)
        active.send(true)

        XCTAssertFalse(request.open)
    }

    /// Safety reset: if the hosting controller is torn down without `onDisappear` (SwiftUI
    /// drops it on some hosting teardown paths), the driver's own teardown clears the
    /// request so the yield never latches open while the app stays foregrounded.
    func test_driverTeardownClearsAnOpenRequest() {
        let request = MicYieldRequest()
        let active = PassthroughSubject<Bool, Never>()
        var driver: MicYieldDriver? = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driver?.formVisibilityChanged(true)
        XCTAssertTrue(request.open, "precondition: the form is on screen")

        driver = nil

        XCTAssertFalse(request.open, "driver teardown must give the mic back")
    }

    /// A stale driver deallocating after a newer form opened the request must not close
    /// the newer form's request: the reset only clears what that driver opened.
    func test_aStaleDriverTeardownDoesNotCloseANewRequest() {
        let request = MicYieldRequest()
        let active = PassthroughSubject<Bool, Never>()
        var driverA: MicYieldDriver? = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driverA?.formVisibilityChanged(true)
        let driverB = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driverB.formVisibilityChanged(true)
        XCTAssertTrue(request.open, "precondition: B holds the request open")

        // A's hosting controller is torn down without `onDisappear` while B is the owner.
        driverA = nil

        XCTAssertTrue(request.open, "a stale driver's teardown must not close the newer form's request")
    }

    /// A stale driver's `resolve()` (form disappeared, or app went to the background)
    /// must not close a newer driver's open request: only the owner's release closes it.
    func test_aStaleDriverResolveDoesNotCloseANewRequest() {
        let request = MicYieldRequest()
        let active = PassthroughSubject<Bool, Never>()
        let driverA = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driverA.formVisibilityChanged(true)
        let driverB = MicYieldDriver(micYield: request, appActive: active.eraseToAnyPublisher())
        driverB.formVisibilityChanged(true)
        XCTAssertTrue(request.open, "precondition: B holds the request open")

        driverA.formVisibilityChanged(false)

        XCTAssertTrue(request.open, "a stale driver's release must not close the newer form's request")

        // B's own release still closes it.
        driverB.formVisibilityChanged(false)
        XCTAssertFalse(request.open, "the owner's release closes the request")
    }

    // MARK: Support

    private static let route = "builtInSpeaker:builtInMic"

    private static func gate(notYieldingMic: GateCondition) -> VoiceControlGate {
        VoiceControlGate(
            setup: GateSetup.allAllowed,
            conflicts: GateConflicts(
                notOnCall: .allowed,
                notCasting: .allowed,
                batteryOk: .allowed,
                otherAppPlaying: .allowed,
                notYieldingMic: notYieldingMic
            ),
            context: .appInForeground,
            micExposure: .isolated,
            gracePeriodActive: false
        )
    }

    private static func posture(notYieldingMic: GateCondition) -> GatePosture {
        // The real shape the gate produces for this conflict: any blocked conflict is
        // `.conflictBlocking` (VoiceControlGate.state), never `offReason: nil`.
        GatePosture(
            allowed: false,
            listeningMode: nil,
            setup: GateSetup.allAllowed,
            conflicts: GateConflicts(
                notOnCall: .allowed,
                notCasting: .allowed,
                batteryOk: .allowed,
                otherAppPlaying: .allowed,
                notYieldingMic: notYieldingMic
            ),
            context: .appInForeground,
            micExposure: .isolated,
            gracePeriodActive: false,
            offReason: .conflictBlocking
        )
    }
}

/// Captures the structured mic-lifecycle records for assertions.
private final class MicLifecycleLogSinkSpy: MicLifecycleLogSink {
    private(set) var records: [MicLifecycleLogRecord] = []

    func write(_ record: MicLifecycleLogRecord) {
        records.append(record)
    }
}
