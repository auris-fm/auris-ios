import XCTest
@testable import podcasts

/// Help & feedback releases the microphone while it is on screen (voice-control-core.md
/// `NotYieldingMic`): the screen opens the yield request, the gate's conflicts rule sees it
/// and stops listening so keyboard dictation can use the mic, and leaving the screen (or the
/// app going to the background) closes the request — listening returns. Mirrors Android 288.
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
    /// re-resolves when the screen opens or closes.
    @MainActor
    func test_theMonitorCarriesTheRequestIntoTheConflicts() {
        let request = MicYieldRequest()
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal(), micYieldRequest: request)

        request.open = true
        XCTAssertEqual(monitor.conflicts.notYieldingMic, .blocked(reason: "NotYieldingMic"))

        request.open = false
        XCTAssertEqual(monitor.conflicts.notYieldingMic, .allowed)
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

    /// `NotYieldingMic` has no status row of its own: while the sheet is up the row behind it
    /// reads as if voice control were off (capture is not running), and returns to its usual
    /// status when the sheet closes.
    func test_theStatusRowReadsOffWhileTheRequestIsOpen() {
        let text = voiceControlStatusText(
            posture: Self.posture(notYieldingMic: .blocked(reason: "NotYieldingMic")),
            isListening: false
        )
        XCTAssertEqual(text, L10n.off)
    }

    // MARK: Help & feedback wiring

    /// The sheet opens the request when it appears and closes it when it leaves the screen.
    func test_theHelpSheetOpensAndClosesTheRequestWithItsVisibility() {
        let request = MicYieldRequest()
        let sheet = OnlineSupportController(source: .settings, micYield: request)

        sheet.viewWillAppear(false)
        XCTAssertTrue(request.open, "the sheet is on screen — the mic is released to the keyboard")

        sheet.viewWillDisappear(false)
        XCTAssertFalse(request.open, "leaving the sheet always gives the mic back")
    }

    /// Backgrounding ends the request; coming back with the sheet still on screen asks again.
    func test_backgroundEndsTheRequestAndForegroundRestoresItWhileTheSheetStaysUp() {
        let request = MicYieldRequest()
        let sheet = OnlineSupportController(source: .settings, micYield: request)
        sheet.viewWillAppear(false)

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        drainMainQueue()
        XCTAssertFalse(request.open, "the app is in the background — the request ends")

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        drainMainQueue()
        XCTAssertTrue(request.open, "the sheet is still on screen — the mic is asked for again")
    }

    /// The lifecycle observers run on the main queue; let posted notifications deliver.
    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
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
            offReason: nil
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
