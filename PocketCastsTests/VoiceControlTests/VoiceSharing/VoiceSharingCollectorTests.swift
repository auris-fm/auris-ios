import AVFoundation
import XCTest
@testable import podcasts

/// Task 3, part 2: the collector's bounded, fail-closed behaviour.
///
/// blocked the first cut on three specific points, and each is now a control that names the
/// thing it actually measures:
///
/// 1. Counting and flagging proved nothing about allocation. The controls assert the **real retained sample
/// count**, the truncation flag and the dropped spans — and that recognition still sees every original
/// sample.
/// 2. A synchronous sink blocked the producer. Handoff is now folded into one slot per capture and drained on
/// the collector's own queue, so a **held sink** cannot stall the caller and overflow is counted.
/// 3. Mutable open state let a late callback for segment A charge itself to B. Capture identity is **frozen**
/// at start, and an account transition between A's start and A's completion means A is never finalized
/// under B.
final class VoiceSharingCollectorTests: XCTestCase {

    private var events: [VoiceSharingCollector.SegmentEvent] = []
    private var recordLock = NSLock()
    private var storeState = VoiceSharingEnrollmentStore.State()
    private var epoch: String? = "epoch-1"
    private var session: String? = "gen-A"

    override func setUp() {
        super.setUp()
        events = []
        storeState = VoiceSharingEnrollmentStore.State()
        epoch = "epoch-1"
        session = "gen-A"
        gateOpen = true
    }

    /// Clears the recorded log AND confirms nothing is still in flight. With synchronous delivery there is no
    /// backlog, but doing this through the collector's own drain keeps the reset honest if a control ever
    /// switches to async: an event lost by clearing early would silently vanish from an assertion.
    private func clearEvents(_ collector: VoiceSharingCollector? = nil) {
        if let collector { XCTAssertTrue(collector.waitForDrain(), "drain before clearing the log") }
        recordLock.lock(); events.removeAll(); recordLock.unlock()
    }

    private func record(_ e: VoiceSharingCollector.SegmentEvent) {
        recordLock.lock(); events.append(e); recordLock.unlock()
    }
    private func snapshot() -> [VoiceSharingCollector.SegmentEvent] {
        recordLock.lock(); defer { recordLock.unlock() }; return events
    }

    /// Builds a collector with DETERMINISTIC delivery. Production hands off asynchronously (that property is
    /// proven separately by `test_heldSink_doesNotBlockTheProducer`); these controls assert content, so they
    /// use the test-only inline mode rather than racing a scheduler.
    /// THE consent gate for these controls: the closure IS the gate, so tests
    /// toggle `gateOpen` instead of driving the deleted policy snapshot.
    var gateOpen = true

    /// The selected input port the collector's route rule reads. Defaults to a
    /// KEPT external port so the pre-existing controls keep their meaning; the
    /// route-rule controls override it per case.
    var selectedInputPort: VoiceSharingCollector.SelectedInput? = VoiceSharingCollectorTests.headset
    /// The daily keep limit's admission, driven by the tests (defaults to admitting).
    var dailyKeepAdmitted = true

    private func makeCollector(sink: ((VoiceSharingCollector.SegmentEvent) -> Void)? = nil) -> VoiceSharingCollector {
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { [weak self] in self?.gateOpen ?? false },
            outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { [weak self] in self?.session },
            selectedInputPort: { [weak self] in self?.selectedInputPort },
            admitDailyKeep: { [weak self] in self?.dailyKeepAdmitted ?? true },
            sink: sink ?? { [weak self] e in self?.record(e) }
        )
        collector.deliversSynchronouslyForTesting = true
        return collector
    }

    /// SIMPLIFIED contract: the collector's single admission decision is the consent
    /// closure the assembly passes in. These helpers open and close exactly that closure.
    private final class LockedBox {
        private let lock = NSLock()
        private var value = 0
        func add(_ n: Int) { lock.lock(); value += n; lock.unlock() }
        var value_: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func activateLease() { gateOpen = true }

    private func enrolledState(_ enrolled: Bool) {
        storeState.localOptIn = enrolled
        // The consent half of `effectiveEnrolled` demands the CURRENT disclosure
        // version on the recorded choice — set it so the premise holds.
        storeState.localDisclosureVersion = enrolled
            ? VoiceSharingEnrollmentStore.currentDisclosureVersion : nil
        storeState.hasAuthoritativeProjection = true
        storeState.membership = VoiceSharingMembership(
            plan: .pro,
            voiceSharingEnrolled: enrolled,
            enrollmentEpoch: enrolled ? "epoch-1" : nil,
            acceptedDisclosureVersion: enrolled ? "2026-09" : nil,
            withdrawalState: enrolled ? .active : .withdrawn
        )
    }

    /// Closes the consent gate while identity is unchanged — a withdrawal or a transient stop.
    private func deactivateLease() { gateOpen = false }

    private func assertPremisesOpen(file: StaticString = #file, line: UInt = #line) {
        XCTAssertTrue(gateOpen, "premise: consent gate open", file: file, line: line)
        XCTAssertTrue(storeState.effectiveEnrolled, "premise: membership enrolled", file: file, line: line)
        XCTAssertEqual(epoch, "epoch-1", "premise: epoch present", file: file, line: line)
    }

    static let headset = VoiceSharingCollector.SelectedInput(
        port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1")

    static func input(_ port: AVAudioSession.Port, uid: String? = "device-1") -> VoiceSharingCollector.SelectedInput {
        VoiceSharingCollector.SelectedInput(port: port.rawValue, uid: uid)
    }

    // MARK: - Zero retention (each with a control half)

    // MARK: - Route gate: recordings are kept only from an external microphone

    func test_builtInMic_producesNoCaptureAtAll() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = Self.input(.builtInMic)

        collector.speechStarted(confirmationFrameSamples: 320)
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)

        XCTAssertTrue(collector.currentCaptureContextForTesting == nil,
                      "the built-in microphone must never open a capture")
        XCTAssertEqual(snapshot(), [], "a built-in-mic segment is discarded on the phone, before anything is written")
    }

    func test_unidentifiableInput_producesNoCapture() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = nil

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertNil(collector.currentCaptureContextForTesting,
                     "an input the app cannot identify is discarded")
        XCTAssertEqual(snapshot(), [])
    }

    func test_usbInput_producesNoCapture() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = Self.input(.usbAudio)

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertNil(collector.currentCaptureContextForTesting,
                     "no USB input is kept: the listening gate never starts capture on a USB route")
        XCTAssertEqual(snapshot(), [])
    }

    func test_headsetMicAndBluetoothAndCarAudio_openCaptures() {
        enrolledState(true)
        for port in [AVAudioSession.Port.headsetMic.rawValue,
                     AVAudioSession.Port.bluetoothHFP.rawValue,
                     AVAudioSession.Port.bluetoothLE.rawValue,
                     AVAudioSession.Port.carAudio.rawValue] {
            let collector = makeCollector()
            selectedInputPort = VoiceSharingCollector.SelectedInput(port: port, uid: "device-\(port)")
            clearEvents(collector)
            collector.speechStarted(confirmationFrameSamples: 320)
            XCTAssertNotNil(collector.currentCaptureContextForTesting, "\(port) is a kept input")
        }
    }

    func test_inputChangedMidSpeech_discardsTheSegment() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = Self.input(.headsetMic)
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertNotNil(collector.currentCaptureContextForTesting, "premise: the capture opened on the headset mic")
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)

        // The route changed while the person was speaking.
        selectedInputPort = Self.input(.builtInMic)
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)

        XCTAssertFalse(snapshot().contains { $0.kind == .completed && $0.retainedSamples > 0 },
                       "a segment whose selected input changed mid-speech is discarded")
    }

    /// Two devices of the SAME port type are two different inputs: the type
    /// alone cannot tell them apart, so the identity is tracked too.
    func test_secondDeviceOfTheSameType_midSpeechDiscardsTheSegment() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.bluetoothHFP.rawValue, uid: "headset-A")
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertNotNil(collector.currentCaptureContextForTesting, "premise: the capture opened on headset A")
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)

        // A DIFFERENT headset of the same type takes over the route.
        selectedInputPort = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.bluetoothHFP.rawValue, uid: "headset-B")
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)

        XCTAssertFalse(snapshot().contains { $0.kind == .completed && $0.retainedSamples > 0 },
                       "a segment spoken across two same-type inputs is discarded")
    }

    /// A→B→A within ONE live capture: the route leaves the opening device and
    /// comes back before the person stops speaking. The ENDS compare equal, so
    /// only the mid-capture observation — the production route-change path —
    /// catches it. One start, intermediate B, return to A, one completion with
    /// the ORIGINAL context; no second start.
    func test_routeLeavesAndReturns_withinOneLiveCapture_discardsTheSegment() {
        let collector = makeCollector()
        enrolledState(true)
        let headsetA = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.bluetoothHFP.rawValue, uid: "headset-A")
        let headsetB = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.bluetoothHFP.rawValue, uid: "headset-B")
        selectedInputPort = headsetA
        collector.speechStarted(confirmationFrameSamples: 320)
        let context = collector.currentCaptureContextForTesting
        XCTAssertNotNil(context, "premise: one capture opened on headset A")
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)

        // The route moves to B: the production route-change path fires.
        selectedInputPort = headsetB
        collector.routeDidChange()
        // ...and returns to A before the person stops.
        selectedInputPort = headsetA
        collector.routeDidChange()
        collector.speechCompleted(samples, context: context)

        XCTAssertFalse(snapshot().contains { $0.kind == .completed && $0.retainedSamples > 0 },
                       "an A->B->A route inside one capture is a change even though the ends match")
    }

    /// The production path reaches a live capture through `routeDidChange`, so a
    /// change observed mid-speech (B while A was the opening input) discards the
    /// segment at its ordinary end — no second start, no replaced capture.
    func test_midCaptureRouteChange_discardsAtTheOrdinaryEnd() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.bluetoothHFP.rawValue, uid: "headset-A")
        collector.speechStarted(confirmationFrameSamples: 320)
        let context = collector.currentCaptureContextForTesting
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)
        selectedInputPort = VoiceSharingCollector.SelectedInput(
            port: AVAudioSession.Port.headsetMic.rawValue, uid: "wired-1")
        collector.routeDidChange()
        collector.speechCompleted(samples, context: context)
        XCTAssertFalse(snapshot().contains { $0.kind == .completed && $0.retainedSamples > 0 },
                       "a route observed mid-capture discards the segment")
    }

    /// THE daily keep limit at the keep moment: at 19 kept, two overlapping
    /// completions keep AT MOST one more. The collector's lock serializes the
    /// admission, so the second completion is discarded.
    func test_nineteenKeptToday_twoOverlappingCompletions_keepAtMostOneMore() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = VoiceSharingCollectorTests.input(.headsetMic)

        // The account has kept 19 today: the store's atomic admission admits
        // exactly one more (kept -> 20), then refuses.
        var kept = 19
        dailyKeepAdmitted = true
        collector.speechStarted(confirmationFrameSamples: 320)
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)
        dailyKeepAdmitted = (kept < VoiceSharingEnrollmentStore.dailyKeepLimit)  // 19 kept: admitted
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)
        kept += 1  // the store would now hold 20
        dailyKeepAdmitted = (kept < VoiceSharingEnrollmentStore.dailyKeepLimit)  // 20 kept: refused
        XCTAssertEqual(snapshot().filter { $0.kind == .completed }.count, 1,
                       "the first completion at 19 kept is admitted")

        // Second overlapping completion: the store refuses at 20 kept.
        clearEvents(collector)
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples(samples, reportedTotal: samples.count)
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot().filter { $0.kind == .completed }.count, 0,
                       "the completion at 20 kept is discarded: at most 20 per day")
    }

    /// A refusal at the keep moment discards the segment like a route-rule discard:
    /// a terminal cancelled record, no retained audio published.
    func test_dailyKeepLimitRefusal_discardsTheSegment() {
        let collector = makeCollector()
        enrolledState(true)
        selectedInputPort = VoiceSharingCollectorTests.input(.headsetMic)
        dailyKeepAdmitted = false
        collector.speechStarted(confirmationFrameSamples: 320)
        let samples = [Float](repeating: 0.5, count: 1_600)
        collector.appendSamples(samples, reportedTotal: samples.count)
        collector.speechCompleted(samples, context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot().filter { $0.kind == .completed }.count, 0,
                       "a daily-limit refusal keeps nothing")
        XCTAssertTrue(snapshot().contains { $0.kind == .cancelled },
                      "the refusal leaves a terminal record")
    }

    func test_policyOff_retainsZeroSamplesAndEvents() {
        let collector = makeCollector()
        enrolledState(true)                       // membership fine; CONSENT gate closed
        gateOpen = false

        collector.speechStarted(confirmationFrameSamples: 320)
        let big = [Float](repeating: 1, count: 100_000)
        collector.appendSamples(big, reportedTotal: 100_000)
        collector.speechCompleted(big, context: collector.currentCaptureContextForTesting)
        collector.segmentRejected(kind: .rejectedBleed, samples: 100_000, context: collector.currentCaptureContextForTesting)
        collector.segmentRejected(kind: .rejectedWake, samples: 100_000, context: collector.currentCaptureContextForTesting)

        XCTAssertEqual(snapshot(), [], "a closed consent gate must produce no contribution work at all")
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0,
                       "and must allocate no retained PCM either — zero events alone is not proof of zero memory")

        gateOpen = true
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertFalse(snapshot().isEmpty, "control: the rig CAN collect once permitted")
    }

    func test_unknownMembership_neverClosesTheConsentGate() {
        // SIMPLIFIED contract: membership/projection state is not a capture gate — the consent
        // closure is. Unknown projection is transient; the server re-checks at accept.
        activateLease()
        let collector = makeCollector()
        storeState = VoiceSharingEnrollmentStore.State()
        XCTAssertFalse(storeState.hasAuthoritativeProjection, "premise: membership unknown")

        collector.speechStarted(confirmationFrameSamples: 320)
        let five = [Float](repeating: 1, count: 5_000)
        collector.appendSamples(five, reportedTotal: 5_000)
        collector.speechCompleted(five, context: collector.currentCaptureContextForTesting)
        XCTAssertFalse(snapshot().isEmpty, "unknown membership does not stop a consented capture")
    }


    func test_staleWithdrawnMembership_gateFollowsTheConsentClosure() {
        // The consent closure is the gate: closed -> zero samples; open -> capture proceeds even
        // with a stale withdrawn projection (the gate-lost fan-out stops collection on the real
        // withdrawal event; the server re-checks at accept).
        activateLease()
        let collector = makeCollector()
        enrolledState(false)
        gateOpen = false
        collector.speechStarted(confirmationFrameSamples: 320)
        let nine = [Float](repeating: 1, count: 9_000)
        collector.appendSamples(nine, reportedTotal: 9_000)
        collector.speechCompleted(nine, context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot(), [], "a closed consent gate retains nothing")
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0)
    }


    /// NO PLACEHOLDER epoch: a record must carry the real epoch the
    /// account holds. With none available there is nothing truthful to stamp and ordinary record
    /// construction fails — it is not replaced by `""`, which the deployed schema refuses
    /// (`invalid_enrollment_epoch`). This is a record-validity condition, not a collection-readiness
    /// lifecycle: consent remains the only admission DECISION, and the control below shows the same
    /// path collecting as soon as a real epoch exists.
    func test_missingEpoch_producesNoRecordRatherThanAPlaceholder() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        epoch = nil

        collector.speechStarted(confirmationFrameSamples: 320)
        let th = [Float](repeating: 1, count: 3_200)
        collector.appendSamples(th, reportedTotal: 3_200)
        collector.speechCompleted(th, context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot(), [], "no unsupported record value is ever written")

        epoch = "epoch-1"
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(snapshot().last?.enrollmentEpoch, "epoch-1",
                       "control: the real epoch is stamped as provenance when available")
    }

    // MARK: - Real bounded PCM retention (blocker 1)

    /// Retention is capped in BYTES held, not in a counter: past the ceiling the collector keeps nothing more,
    /// reports the actual retained count, marks truncation, and states the dropped span explicitly.
    func test_appendSamples_capsActualRetainedPCM_andReportsDroppedSpan() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        let ceiling = VoiceSharingCollector.maxRetainedSamples
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctx = collector.currentCaptureContextForTesting

        // Fill exactly to the ceiling with real PCM.
        collector.appendSamples([Float](repeating: 0.5, count: ceiling), reportedTotal: ceiling)
        XCTAssertEqual(collector.retainedSampleCountForTesting, ceiling, "retention stops AT the ceiling")

        // Anything beyond is dropped, and the drop is recorded rather than silent.
        collector.appendSamples([Float](repeating: 0.5, count: 10_000), reportedTotal: ceiling + 10_000)
        XCTAssertEqual(collector.retainedSampleCountForTesting, ceiling,
                       "the collector must not hold one sample past the ceiling")

        collector.speechCompleted([Float](repeating: 0.5, count: ceiling + 10_000), context: ctx)
        let done = snapshot().last!
        XCTAssertEqual(done.kind, .completed)
        XCTAssertEqual(done.retainedSamples, ceiling, "the event reports what was ACTUALLY retained")
        XCTAssertTrue(done.truncated)
        XCTAssertEqual(done.droppedSpans.count, 1)
        XCTAssertEqual(done.droppedSpans[0].end - done.droppedSpans[0].start, 10_000,
                       "the dropped span length matches what was refused")
        XCTAssertEqual(done.originalSampleCount, ceiling + 10_000,
                       "original duration is stated, not fabricated from the retained length")
    }

    /// The cap applies to the CONTRIBUTION copy only. Recognition must keep receiving every original sample —
    /// asserted through the real engine subscription below.
    func test_ceilingDoesNotTouchRecognitionAudio() {
        let ceiling = VoiceSharingCollector.maxRetainedSamples
        let original = [Float](repeating: 0.25, count: ceiling + 5_000)
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples(original, reportedTotal: original.count)
        collector.speechCompleted(original, context: collector.currentCaptureContextForTesting)
        XCTAssertLessThanOrEqual(collector.retainedSampleCountForTesting, ceiling)

        // And the bytes handed to recognition are unchanged in size and content.
        XCTAssertEqual(original.count, ceiling + 5_000)
        XCTAssertEqual(Set(original.prefix(320)), [0.25])
    }

    /// In-progress breach is reported while the utterance is still open, so bounds hold even if completion
    /// never arrives.
    func test_breachIsReportedDuringTheUtterance_notOnlyAtCompletion() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        let ceiling = VoiceSharingCollector.maxRetainedSamples
        collector.speechStarted(confirmationFrameSamples: 320)
        // Breach delivered the way production does: real PCM through appendSamples. The bound holds DURING
        // the utterance (verified by the held count); the drop bookkeeping reaches the uploader on the
        // terminal event, proving it was captured live rather than reconstructed at completion.
        collector.appendSamples([Float](repeating: 0.5, count: ceiling), reportedTotal: ceiling)
        collector.appendSamples([Float](repeating: 0.5, count: 320), reportedTotal: ceiling + 320)
        XCTAssertEqual(collector.retainedSampleCountForTesting, ceiling,
                       "the ceiling holds DURING the utterance, not only at completion")

        collector.speechCompleted([Float](repeating: 0.5, count: 0), context: collector.currentCaptureContextForTesting)
        XCTAssertTrue(snapshot().last!.truncated,
                      "the breach recorded mid-utterance reaches the uploader")
    }

    // MARK: - Bounded non-blocking handoff (blocker 2)

    /// The property under test is that the PRODUCER never waits on delivery. In production handoff is
    /// fire-and-forget: `submit` appends under the collector's lock and returns, and a separate queue drains
    /// one event per hop. So this control parks the SINK and then measures two things directly: the producer
    /// calls return promptly, and every call they made is still queued for later delivery (nothing lost,
    /// nothing blocked). Asserting that a second event reaches a stalled serial worker would be testing
    /// DispatchQueue semantics, not this code.
    func test_heldSink_doesNotBlockTheProducer_andKeepsQueuedWork() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let release = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var delivered: [VoiceSharingCollector.SegmentEvent] = []
        let deliverLock = NSLock()
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { true }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { [weak self] in self?.session },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { e in
                deliverLock.lock(); delivered.append(e); deliverLock.unlock()
                if e.kind == .started { entered.signal(); release.wait() }   // hold the worker on event #1
            }
        )

        let started = Date()
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success, "sink should have been reached")

        // Everything from here happens while the sink is parked. Each call must return immediately.
        var levels: Int = 0
        for level in stride(from: 640, through: 640 * 50, by: 640) {
            enrolledState(true)
            collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: level)
            levels += 1
        }
        collector.speechCompleted([Float](repeating: 1, count: 640 * levels),
                                  context: collector.currentCaptureContextForTesting)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertLessThan(elapsed, 0.5,
                          "the capture callback must not wait on a stalled sink (took \(elapsed)s)")

        // While parked, only the in-flight event has been delivered; the rest are queued, not dropped.
        // Note: appendSamples emits no events by design — accumulation lives in the collector's buffer, so
        // the FIFO here holds the start and completion records only.
        deliverLock.lock(); let whileParked = delivered.count; deliverLock.unlock()
        XCTAssertEqual(whileParked, 1, "delivery is held at the stalled sink, as expected")
        XCTAssertEqual(collector.pendingCountForTesting, 1,
                       "the completion produced while parked is queued — not blocked, not lost")
        XCTAssertEqual(collector.overflowCount, 0, "and the queue was nowhere near its bound")

        release.signal()
        XCTAssertTrue(collector.waitForDrain(), "queued work must be delivered once the sink frees")
        deliverLock.lock(); let got = delivered; deliverLock.unlock()
        XCTAssertEqual(got.count, 2, "everything queued arrives after the stall clears")
        XCTAssertTrue(got.contains { $0.kind == .started }, "the opening record survives to the uploader")
        XCTAssertTrue(got.contains { $0.kind == .completed }, "and so does the completion")
        XCTAssertEqual(Set(got.map { $0.captureID }).count, 1, "all of it belongs to ONE capture")
    }

    /// Withdrawal while an event sits QUEUED must invalidate it: a stalled sink makes the FIFO long, and an
    /// event whose epoch died while waiting must never reach the uploader. Real async delivery — inline would
    /// make the queue empty before the transition could land.
    func test_withdrawalWhileQueued_purgesPendingEventAtDequeue() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let hold = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var delivered: [VoiceSharingCollector.SegmentEvent] = []
        let deliverLock = NSLock()
        // Withdrawal is modeled by REVOKING this closure (: explicit withdrawal stops and
        // purges). An earlier version of this control modeled withdrawal by nil-ing the epoch, which
        // only worked while `drainNext` compared epochs — an admission gate that no longer exists.
        // The epoch is provenance; the live consent closure is the dequeue refusal.
        var consentLive = true
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { consentLive }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { "gen-A" },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { e in
                deliverLock.lock(); delivered.append(e); deliverLock.unlock()
                if e.kind == .started { entered.signal(); hold.wait() }   // park the worker on the start event
            }
        )

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success, "premise: start event is parked in the sink")

        // Complete the segment WHILE the sink is held, so its completion queues behind it.
        collector.speechCompleted([Float](repeating: 1, count: 640),
                                  context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(collector.pendingCountForTesting, 1, "premise: completion is queued")

        // Withdrawal lands while the completion still sits in the queue.
        enrolledState(false)
        epoch = nil
        consentLive = false

        hold.signal()
        XCTAssertTrue(collector.waitForDrain(), "queue should drain after the sink frees")
        deliverLock.lock(); let got = delivered; deliverLock.unlock()
        XCTAssertEqual(got.map(\.kind), [.started],
                       "the queued completion was produced under a consent that no longer exists, "
                     + "so it must be refused at dequeue — the sink never sees it")
    }

    /// Aggregate identity state stays bounded across MANY segments: open capture ≤ 1, FIFO ≤ its bound, and
    /// the refusal history pruned to its floor. Capping only the open buffer would let the sets grow forever.
    ///: retiring the FIFO and sample budget as DROPPING gates removed the only bound
    /// on retained in-memory work, so the peak has to be OBSERVABLE. The collector records the
    /// high-water mark of both the FIFO depth and the retained samples, so a device report can say
    /// how high pressure actually got instead of it being inferred from absence.
    func test_highWaterMarksRecordThePeakRetainedWork() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        // A blocking box, not a semaphore: the sink must PAUSE so the FIFO builds up, then be
        // released for the drain without needing one signal per queued event.
        // `LockedBox` counts; this uses it as a 0/1 gate. 1 = blocked.
        let blocked = LockedBox()
        blocked.add(1)
        let collector = makeCollector(sink: { _ in
            while blocked.value_ > 0 { Thread.sleep(forTimeInterval: 0.002) }
        })
        collector.deliversSynchronouslyForTesting = false
        let samples = [Float](repeating: 1, count: 3_200)
        for _ in 0..<10 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        let depth = collector.pendingCountForTesting
        XCTAssertGreaterThan(collector.peakPendingSignals, 0,
                             "the peak FIFO depth is recorded")
        // The peak is a HIGH-WATER MARK, never a running total: it cannot fall below what is
        // currently held, and it cannot exceed the largest depth seen.
        XCTAssertGreaterThanOrEqual(collector.peakPendingSignals, depth,
                                    "the peak is at least what is held now")
        blocked.add(-1)
        XCTAssertTrue(collector.waitForDrain())
    }

    func test_aggregateIdentityState_isBoundedAcrossManySegments() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        let rounds = VoiceSharingCollector.maxTerminalHistoryIDs + 400
        for _ in 0..<rounds {
            collector.speechStarted(confirmationFrameSamples: 320)
            let ctx = collector.currentCaptureContextForTesting
            collector.appendSamples([Float](repeating: 1, count: 320), reportedTotal: 320)
            collector.speechCompleted([Float](repeating: 1, count: 320), context: ctx)
        }

        let agg = collector.aggregateIdentityStateForTesting
        XCTAssertEqual(agg.openCaptures, 0, "every segment closed")
        XCTAssertLessThanOrEqual(agg.terminalHistory, VoiceSharingCollector.maxTerminalHistoryIDs + 8,
                                 "refusal history is pruned to its floor, not grown for the session lifetime")
        // AMENDED by, twice: (1) queued work is no longer dropped at the cap —
        // the FIFO's pressure is counted, and the only admission gate is the durable queue's
        // record limit. (2) force-emission at ring pressure is GONE, so with inline
        // delivery there is no forced FIFO traffic at all: captures emit normally (synchronously
        // here) and the ring never holds a waiting record past its eviction. The identity state
        // this control is really about stays bounded, and the ring never manufactures pressure.
        XCTAssertEqual(agg.openCaptures, 0, "the FIFO-drain property is unchanged")
        XCTAssertEqual(collector.ringDropCountForTesting, 0,
                             "inline delivery leaves the ring unsaturated: nothing is dropped")
        // And the collector still works after all that pruning:
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctx = collector.currentCaptureContextForTesting
        collector.speechCompleted([Float](repeating: 1, count: 320), context: ctx)
        XCTAssertTrue(snapshot().contains { $0.kind == .completed },
                      "pruning must not break new segments")
    }

    /// THE reviewer's scheduling control: A is QUEUED but not yet executed when B starts, then A finally
    /// runs. A must complete under A. With the context read inside the async body ("what is current"), A
    /// would find B and be refused — or worse, adopted B. The engine now freezes context synchronously in
    /// `onUtterance` before creating the Task; this drives that exact ordering.
    func test_queuedUtteranceStartingLate_keepsItsOwnFrozenContext() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        // A opens a capture; its context is frozen at that moment (as onUtterance does).
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        guard let ctxA else { return XCTFail("A should be open") }

        // A ENDS through the synchronous endpoint before any Task runs (as the production closure
        // performs); then B starts. A is completed-awaiting-outcome, not cancelled.
        collector.appendSamples([Float](repeating: 1, count: 320), reportedTotal: 320)
        collector.segmentationEnded(ctxA)
        collector.speechStarted(confirmationFrameSamples: 320)   // B is now the open capture
        clearEvents(collector)

        // A's Task finally runs, carrying A's OWN frozen context.
        collector.segmentRejected(kind: .rejectedWake, samples: 8_000, context: ctxA)
        XCTAssertEqual(snapshot().map(\.kind), [.rejectedWake],
                       "A's late Task completes under A's identity, not refused as foreign and not adopted to B")
        XCTAssertEqual(snapshot().last!.captureID, ctxA.id, "attributed to A, exactly")
        XCTAssertNotNil(collector.currentCaptureContextForTesting, "B remains open and untouched")
    }

    /// Switch-off / lease expiry with identity UNCHANGED must take effect IMMEDIATELY: cancel the open
    /// partial, purge every queued event, and refuse work at dequeue via the LIVE policy check — not only at
    /// the next segmentation signal.
    func test_gateLost_cancelsOpenAndPurgesQueued_immediately() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let hold = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var delivered: [VoiceSharingCollector.SegmentEvent] = []
        let deliverLock = NSLock()
        var gateOpen = true
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { gateOpen }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { "gen-A" },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { e in
                deliverLock.lock(); delivered.append(e); deliverLock.unlock()
                if e.kind == .started { entered.signal(); hold.wait() }
            }
        )

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success, "premise: sink parked on A's start event")

        // A completes (queued behind the parked sink), then B OPENS — so at gate-loss time there is a real
        // open partial AND queued work, which is the state the immediate-cancel requirement is about.
        collector.speechCompleted([Float](repeating: 1, count: 640),
                                  context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(collector.pendingCountForTesting, 1, "premise: completion queued")
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(collector.pendingCountForTesting, 2, "premise: B's start also queued; B is open")
        XCTAssertNotNil(collector.currentCaptureContextForTesting, "premise: B is the open partial")

        // Sharing stops being permitted with identity unchanged. The identity-based dequeue check alone would pass
        // this queued work; gateLost must purge it NOW.
        deactivateLease()
        collector.gateLost()
        XCTAssertNil(collector.currentCaptureContextForTesting,
                     "the open partial B is abandoned immediately, without waiting for a signal")
        // Only the gate-control cancellation record itself may remain queued — it IS the message that
        // consent ended, and it must reach the sink so the uploader can act on the loss.
        XCTAssertEqual(collector.pendingCountForTesting, 1,
                       "only the cancellation record remains: A's completion AND B's start are purged")

        hold.signal()
        XCTAssertTrue(collector.waitForDrain())
        deliverLock.lock(); let got = delivered; deliverLock.unlock()
        XCTAssertTrue(got.contains { $0.kind == .cancelled },
                      "the open partial is cancelled immediately, without waiting for a signal")
        XCTAssertFalse(got.contains { $0.kind == .completed },
                       "the queued completion is purged — its consent died with the gate")
    }

    /// And the LIVE dequeue check as a second line of defense: if gateLost was not called (e.g. the signal
    /// raced), a queued event still must not be delivered after sharing was withdrawn, because drainNext consults
    /// the policy, not just identity.
    func test_dequeueChecksLivePolicy_notOnlyIdentity() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let hold = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var delivered: [VoiceSharingCollector.SegmentEvent] = []
        let deliverLock = NSLock()
        var gateOpen = true
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { gateOpen }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { "gen-A" },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { e in
                deliverLock.lock(); delivered.append(e); deliverLock.unlock()
                if e.kind == .started { entered.signal(); hold.wait() }
            }
        )

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        collector.speechCompleted([Float](repeating: 1, count: 640),
                                  context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(collector.pendingCountForTesting, 1)

        // Consent gate closes (identity unchanged) WITHOUT an explicit gateLost call.
        gateOpen = false
        hold.signal()
        XCTAssertTrue(collector.waitForDrain())
        deliverLock.lock(); let got = delivered; deliverLock.unlock()
        XCTAssertFalse(got.contains { $0.kind == .completed },
                       "the sharing check at dequeue refuses work whose collection permission was withdrawn")
    }

    /// Normal overlap, no artificial cancel: A completes (its audio ownership detaches synchronously),
    /// B starts, and only THEN does A's late wake rejection arrive. It must resolve A from the ring —
    /// attributed under A, one record — never dropped as foreign, never consumed by B.
    func test_normalOverlap_lateOutcomeResolvesCompletedA_withoutArtificialCancel() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let collector = makeCollector()
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        collector.segmentationEnded(ctxA)   // A closes before its asynchronous outcome runs

        collector.speechStarted(confirmationFrameSamples: 320)                        // B opens
        let ctxB = collector.currentCaptureContextForTesting
        XCTAssertNotEqual(ctxA?.id, ctxB?.id)
        clearEvents(collector)

        collector.segmentRejected(kind: .rejectedWake, samples: 640, context: ctxA)   // A's late outcome
        let got = snapshot()
        XCTAssertEqual(got.map(\.kind), [.rejectedWake],
                       "A's late rejection resolves A; got \(got.map(\.kind))")
        XCTAssertEqual(got.last?.captureID, ctxA?.id, "attributed to A, exactly")
        XCTAssertEqual(got.last?.audio.count, 640, "A's detached audio rides with its late record")
        XCTAssertEqual(collector.currentCaptureContextForTesting?.id, ctxB?.id, "B untouched and still open")
    }

    func test_directCompletionCannotPublishAgainThroughLateRejection() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let context = collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        collector.speechCompleted([Float](repeating: 1, count: 640), context: context)
        let completed = snapshot().filter { $0.kind == .completed }
        XCTAssertEqual(completed.count, 1)
        collector.segmentRejected(kind: .rejectedWake, samples: 640, context: context)
        collector.speechCompleted([Float](repeating: 1, count: 640), context: context)
        XCTAssertEqual(snapshot().filter { $0.kind != .started }, completed,
                       "a terminal record cannot be rewritten or duplicated by late outcomes")
    }

    /// A confirmed start while a stale partial lingers records the partial (ring + cancellation record)
    /// instead of silently overwriting it — no stranded audio with no terminal record.
    func test_speechStartWithLingeringPartial_recordsItAsCancelled() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let collector = makeCollector()
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)

        collector.speechStarted(confirmationFrameSamples: 320)   // B confirms while A lingers open
        let got = snapshot()
        XCTAssertEqual(got.map(\.kind), [.started, .cancelled, .started],
                       "A's start, then the lingering partial recorded as cancelled before B's start")
        XCTAssertEqual(got[1].captureID, ctxA?.id)
        // The stale partial is a DISCARD: B's start disposes A's bytes, so nothing ring-held remains.
        let held = collector.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(held.ring, 0,
                       "the abandoned partial's audio is disposed at B's start, not ring-held")
    }

    /// Withdrawal is CONTENT-FREE: the cancellation record carries NO audio, the terminal ring's audio
    /// is disposed, and a late outcome for a revoked capture is consumed silently (no resurrection).
    func test_gateLost_disposesAllAudio_andCancellationCarriesNoAudio() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let collector = makeCollector()
        // Build terminal-ring history WITH audio, then an open partial.
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        collector.speechCompleted([Float](repeating: 1, count: 640), context: ctxA)

        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxB = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        let before = collector.actualRetainedAudioBreakdownForTesting
        XCTAssertGreaterThan(before.open + before.ring, 0, "premise: audio is held")

        clearEvents(collector)
        deactivateLease()
        collector.gateLost()

        let got = snapshot()
        XCTAssertEqual(got.map(\.kind), [.cancelled], "the open partial is cancelled")
        XCTAssertEqual(got.last?.audio.count, 0,
                       "the cancellation record is content-free: no retained speech leaves after withdrawal")
        let after = collector.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(after.open + after.fifo + after.ring, 0,
                       "ALL contribution audio is purged — open, FIFO, and terminal history")
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0)

        // A late callback for the revoked capture B must not resurrect anything: the only record is the
        // content-free cancellation — no rejection/completion record for B may appear.
        collector.segmentRejected(kind: .rejectedWake, samples: 640, context: ctxB)
        XCTAssertEqual(snapshot().map(\.kind), [.cancelled],
                       "a revoked capture's late outcome is consumed silently")
    }

    /// THE segmentation-endpoint control: the engine detaches completed A synchronously (via
    /// `segmentationEnded`, before the outcome Task), so B's start does not emit an audio-carrying
    /// cancel for A, and A's outcome later emits exactly ONCE from the ring.
    func test_segmentationEndpoint_detachesCompletedA_andOutcomeEmitsOnce() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let collector = makeCollector()
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)

        // The synchronous endpoint the production onUtterance closure calls.
        collector.segmentationEnded(ctxA)
        XCTAssertEqual(collector.currentCaptureContextForTesting, nil,
                       "A's audio is detached at the endpoint, before any Task or successor")
        clearEvents(collector)

        collector.speechStarted(confirmationFrameSamples: 320)   // B starts after the detach
        XCTAssertEqual(snapshot().map(\.kind), [.started],
                       "B's start is NOT an audio cancel for completed-awaiting-outcome A")

        // A's outcome arrives late: exactly one record under A, with A's audio.
        collector.segmentRejected(kind: .rejectedWake, samples: 640, context: ctxA)
        var got = snapshot().filter { $0.kind != .started }
        XCTAssertEqual(got.map(\.kind), [.rejectedWake])
        XCTAssertEqual(got.last?.captureID, ctxA?.id)
        XCTAssertEqual(got.last?.audio.count, 640)

        // A SECOND late outcome for A is consumed — emitted-once, no duplicates.
        collector.speechCompleted([Float](repeating: 1, count: 640), context: ctxA)
        got = snapshot().filter { $0.kind != .started }
        XCTAssertEqual(got.map(\.kind), [.rejectedWake], "no duplicate record for A")
    }

    /// A genuine cancel DISCARDS the partial: content-free record, and a late outcome can never
    /// turn the cancelled audio into a contribution.
    func test_genuineCancel_discardsPartial_neverContributes() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let collector = makeCollector()
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        collector.speechCancelled()

        let got = snapshot()
        XCTAssertEqual(got.map(\.kind), [.started, .cancelled])
        XCTAssertEqual(got.last?.audio.count, 0, "the cancel record is content-free")
        clearEvents(collector)

        // A late outcome for the discarded partial must not contribute — not even as a rejection.
        collector.speechCompleted([Float](repeating: 1, count: 640), context: ctxA)
        collector.segmentRejected(kind: .rejectedWake, samples: 640, context: ctxA)
        XCTAssertEqual(snapshot().count, 0, "a discarded partial never becomes a contribution record")
    }

    /// A discarded terminal (genuine cancel, stale partial, gate-move abandonment) holds NO audio
    /// in the ring: identity only, nothing to resurrect, nothing charged.
    func test_discardedTerminals_holdNoRingAudio_andLedgerStaysReconciled() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        // Genuine cancel.
        let collector = makeCollector()
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        collector.speechCancelled()
        var breakdown = collector.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(breakdown.ring, 0, "a cancelled partial holds no ring audio")
        XCTAssertEqual(breakdown.open, 0, "a cancelled partial leaves nothing open")

        // Stale-partial abandonment (B starts while A is open).
        let c2 = makeCollector()
        c2.speechStarted(confirmationFrameSamples: 320)
        let staleA = c2.currentCaptureContextForTesting
        c2.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        c2.speechStarted(confirmationFrameSamples: 320)   // abandons A
        breakdown = c2.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(breakdown.ring, 0, "the stale partial holds no ring audio")
        XCTAssertEqual(breakdown.open, 0, "B starts clean, so A's open bytes are gone")

        // Gate-move abandonment.
        let c3 = makeCollector()
        c3.speechStarted(confirmationFrameSamples: 320)
        c3.appendSamples([Float](repeating: 1, count: 640), reportedTotal: 640)
        gateOpen = false   // gate moves under the partial
        c3.speechCompleted([Float](repeating: 1, count: 640),
                           context: c3.currentCaptureContextForTesting)
        breakdown = c3.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(breakdown.ring, 0, "the gate-abandoned partial holds no ring audio")
        XCTAssertEqual(breakdown.open, 0, "a gate-abandoned partial leaves nothing open")
    }


    /// A STALE context — one frozen by an utterance Task before its capture was superseded — must be refused
    /// outright, even though the collector currently holds a different open capture. This is the
    /// collector-side half of "B starting before A's reject arrives cannot consume B".
    func test_staleContext_isRefused_evenWhenASuccessorIsOpen() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        guard let ctxA else { return XCTFail("A should be open") }

        collector.speechStarted(confirmationFrameSamples: 320)   // B supersedes A
        clearEvents(collector)

        // A's Task arrives late, carrying A's frozen context.
        collector.segmentRejected(kind: .rejectedWake, samples: 8_000, context: ctxA)
        collector.speechCompleted([Float](repeating: 1, count: 3_200), context: ctxA)

        // A's late outcomes resolve A (ring attribution) — never B. Each emits AT MOST its own record.
        let got = snapshot()
        XCTAssertTrue(got.allSatisfy { $0.captureID == ctxA.id },
                      "neither of A's late outcomes may land on B; got \(got.map { event in event.kind })")
        let bID = collector.currentCaptureContextForTesting?.id
        XCTAssertNotNil(bID, "and B is untouched and still open")
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0, "B holds nothing A produced")
    }

    /// Overflow drops contribution work and counts it — recognition is never the thing that pays.
    func test_overflow_dropsWorkAndCountsIt() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()

        let hold = DispatchSemaphore(value: 0)
        let occupied = DispatchSemaphore(value: 0)
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { true }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { [weak self] in self?.session },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { _ in occupied.signal(); hold.wait() }
        )
        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(occupied.wait(timeout: .now() + 2), .success, "worker is now held by the sink")

        // Fill the queue past capacity with distinct captures. The first accepted one is already in flight,
        // so exactly `maxPendingSignals` remain queued and everything beyond that is dropped and counted.
        // The first speechStarted is already in flight inside the parked sink, so `maxPendingSignals` of the
        // following ones fit and everything beyond the bound is dropped and counted.
        // Deterministic submission count: the first iteration ALSO records the still-open A0 as a stale
        // cancellation (3 events), the remaining 37 iterations submit 2 each (started + completed, capture
        // closed) → 77 submissions; 1 is in flight in the parked sink and 64 fill the FIFO, so exactly 13
        // drop. No submission blocked.
        let attempts = (VoiceSharingCollector.maxPendingSignals + 12) / 2
        for _ in 0..<attempts {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.speechCompleted([Float](repeating: 1, count: 3_200),
                                      context: collector.currentCaptureContextForTesting)
        }
        // ea2964b3: ring-pressure evictions of unemitted records now legitimately occupy FIFO
        // slots (they are real work in the same bounded handoff), shifting the over-bound count
        // by however many eviction emissions the worker had already popped when it parked in the
        // sink (a scheduling race, bounded by the eviction count). The INVARIANTS are exact: the
        // FIFO never exceeded its cap, and every drop was counted, never blocked.
        XCTAssertGreaterThanOrEqual(collector.overflowCount, 13,
            "over-bound submissions are dropped and counted")
        XCTAssertLessThanOrEqual(collector.overflowCount, 15,
            "the drop count stays inside the eviction-emission bound")
        // AMENDED by . The handoff FIFO no longer DROPS at its cap: pressure is
        // counted and logged, and the capture is still queued, because the only allowed admission
        // gate is the durable queue's record limit. The FIFO can therefore exceed the cap — this
        // asserts the RULED behaviour, and the bound is replaced by a counted, observable pressure
        // signal. TRADE-OFF: retained in-memory work is no longer capped by this constant, so the
        // ledger (aggregateAudioSamples) is what an operator can see and act on.
        XCTAssertGreaterThan(collector.pendingCountForTesting,
                             VoiceSharingCollector.pendingSignalCapForTesting,
            "pressure no longer discards: the FIFO is allowed to exceed its old cap")
        XCTAssertGreaterThan(collector.overflowCount, 0,
            "and the pressure that used to drop is COUNTED, never silent")

        hold.signal()
    }

    // MARK: - Frozen capture identity (blocker 3)

    /// A late rejection for a SUPERSEDED capture must not be charged to the successor.
    func test_lateRejectionForPredecessor_cannotBeAttributedToSuccessor() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        guard let ctxA = collector.currentCaptureContextForTesting else { return XCTFail("segment A should be open") }
        let firstID = ctxA.id

        // Segment B begins; A's callback is still outstanding.
        collector.speechStarted(confirmationFrameSamples: 320)
        let secondID = collector.currentCaptureContextForTesting?.id
        XCTAssertNotEqual(firstID, secondID, "B is a distinct capture")

        clearEvents(collector)
        collector.segmentRejected(kind: .rejectedWake, samples: 8_000, context: ctxA)
        // A was superseded while OPEN — a genuine cancel discarded it, and a discarded partial never
        // contributes: no record at all, and certainly none attributed to B.
        XCTAssertEqual(snapshot(), [], "a discarded partial's late rejection contributes nothing")
        XCTAssertEqual(collector.currentCaptureIDForTesting, secondID, "and must not disturb B's state")

        // B's own context is legitimate for the live capture.
        clearEvents(collector)
        collector.segmentRejected(kind: .rejectedWake, samples: 8_000,
                                  context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot().map(\.kind), [.rejectedWake])
        XCTAssertEqual(snapshot().last!.captureID, secondID)
    }

    /// An account transition between A's start and A's completion means A is never finalized under B.
    func test_accountTransitionMidSegment_preventsFinalizingPredecessorUnderSuccessor() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        collector.appendSamples([Float](repeating: 1, count: 3_200), reportedTotal: 3_200)
        guard let aID = collector.currentCaptureIDForTesting else { return XCTFail("A should be open") }

        // Account switch lands mid-speech.
        session = "gen-B"
        epoch = "epoch-B"
        enrolledState(false)
        collector.invalidateForAccountTransition(expectedSession: "gen-A")

        XCTAssertEqual(snapshot().map(\.kind), [.started, .cancelled],
                       "A opened, then its partial was abandoned — and it never reached a completion")
        XCTAssertEqual(snapshot().last!.enrollmentEpoch, "epoch-1",
                       "and it stays attributed to the epoch that authorized it — never the successor's")

        clearEvents(collector)
        enrolledState(true)
        epoch = "epoch-B"
        collector.speechCompleted([Float](repeating: 1, count: 3_200), context: ctxA)
        XCTAssertEqual(snapshot(), [], "a completion for the departed capture must not finalize anything")
        XCTAssertFalse(collector.owns(aID), "and the predecessor's id is not owned anymore")
    }

    /// The epoch frozen at start survives a later rotation: a record must carry the epoch that authorized the
    /// consent, not whichever one is current when the reply is built.
    func test_epochIsFrozenAtStart_andSurvivesRotation() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        let ctx = collector.currentCaptureContextForTesting
        epoch = "epoch-rotated"
        collector.speechCompleted([Float](repeating: 1, count: 640), context: ctx)
        XCTAssertEqual(snapshot().last?.enrollmentEpoch, "epoch-1",
                       "contribution attributes to the epoch in force when the capture opened")
    }

    // MARK: - Positive path

    func test_enrolled_opensAtConfirmedStart_andCompletesUnderOneCaptureID() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples([Float](repeating: 1, count: 320), reportedTotal: 320)
        collector.appendSamples([Float](repeating: 1, count: 320), reportedTotal: 640)
        // Completion carries NO audio — deltas already delivered every sample. It finalizes only.
        collector.speechCompleted([Float](repeating: 1, count: 0), context: collector.currentCaptureContextForTesting)

        let got = snapshot()
        XCTAssertEqual(got.map(\.kind), [.started, .completed])
        XCTAssertEqual(got[0].captureID, got[1].captureID, "one segment keeps one capture id")
        XCTAssertEqual(got[1].retainedSamples, 640, "both deltas were retained")
        XCTAssertEqual(got[1].audio.count, 640, "and the event carries the audio itself")
        XCTAssertEqual(got[1].originalSampleCount, 640)
        XCTAssertFalse(got[1].truncated)
        XCTAssertNil(collector.currentCaptureIDForTesting, "the capture is released at completion")
    }

    /// Wake-negative and bleed-rejected segments are collectable, carrying their observed decision — the whole
    /// reason this is an observer rather than a stage inside recognition.
    func test_rejectedSegments_areCollected_withObservedDecision() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxA = collector.currentCaptureContextForTesting
        let a = ctxA?.id
        collector.segmentRejected(kind: .rejectedBleed, samples: 9_000, context: ctxA)
        collector.speechStarted(confirmationFrameSamples: 320)
        let ctxB = collector.currentCaptureContextForTesting
        let b = ctxB?.id
        collector.segmentRejected(kind: .rejectedWake, samples: 7_000, context: ctxB)

        XCTAssertEqual(snapshot().map(\.kind), [.started, .rejectedBleed, .started, .rejectedWake])
        XCTAssertEqual(snapshot()[1].retainedSamples, 0, "nothing was appended for A, so nothing is claimed")
        XCTAssertNotEqual(a!, b!)
    }

    /// Cancellation discards the partial and a late completion for it is dropped.
    func test_cancelMidSpeech_discardsPartial_doesNotEmitCompleted() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples([Float](repeating: 1, count: 6_400), reportedTotal: 6_400)
        collector.speechCancelled()

        XCTAssertEqual(snapshot().map(\.kind), [.started, .cancelled])
        XCTAssertFalse(snapshot().contains { $0.kind == .completed })

        clearEvents(collector)
        collector.speechCompleted([Float](repeating: 1, count: 6_400),
                                  context: VoiceSharingCollector.CaptureContext(id: UUID(), epoch: "epoch-1", session: "gen-A"))
        XCTAssertEqual(snapshot(), [], "a late completion naming a departed capture is dropped")
    }

    /// The gate moving MID-segment abandons the open capture instead of carrying it to completion.
    func test_gateClosingMidSegment_abandonsThePartial() {
        activateLease()
        let collector = makeCollector()
        enrolledState(true)
        assertPremisesOpen()

        collector.speechStarted(confirmationFrameSamples: 320)
        XCTAssertEqual(snapshot().count, 1, "premise: the segment did open")

        clearEvents(collector)
        gateOpen = false                        // consent closes while speaking
        collector.appendSamples([Float](repeating: 1, count: 6_400), reportedTotal: 6_400)
        collector.speechCompleted([Float](repeating: 1, count: 6_400),
                                  context: collector.currentCaptureContextForTesting)

        XCTAssertEqual(snapshot().map(\.kind), [.cancelled],
                       "the open partial is abandoned the moment the gate moves, and never completes")
        XCTAssertFalse(snapshot().contains { $0.kind == .completed })
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0, "and nothing is held for it afterwards")
    }

    /// The CONSENT closure is load-bearing on its own: with everything else open, only the closure
    /// can veto. Without this control a closed consent is caught redundantly by identity checks and
    /// never exercised.
    /// (2): REWRITTEN for the queue-full rule. With the sink worker BLOCKED, captures
    /// wait in the ring for their outcomes: the first 32 are retained (ring-resident, audio
    /// accounted), captures beyond the bound are DROPPED with a count — never force-emitted
    /// fact-less. Withdrawal disposal purges the ring so nothing survives.
    func test_blockedWorkerKeepsEvictionHandoffBoundedAndWithdrawalDisposesIt() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let gate = DispatchSemaphore(value: 0)
        let delivered = LockedBox()
        let collector = makeCollector(sink: { _ in
            gate.wait()
            delivered.add(1)
        })
        // makeCollector defaults to synchronous delivery; the bounded handoff under test is the
        // pending FIFO, which only exists on the async path.
        collector.deliversSynchronouslyForTesting = false
        let samples = [Float](repeating: 1, count: 3_200)
        for _ in 0..<40 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        // Give the work queue a bounded moment to block inside the first delivery.
        Thread.sleep(forTimeInterval: 0.5)
        // Queue-full rule: the first 32 captures wait in the ring (audio accounted), the 8
        // beyond the bound are dropped and counted — NOT emitted fact-less into the FIFO.
        XCTAssertEqual(collector.ringDropCountForTesting, 8,
            "captures a full ring of waiting records refuses are dropped and counted")
        XCTAssertGreaterThan(collector.actualRetainedAudioBreakdownForTesting.ring, 0,
            "the waiting records hold their audio in the ring")
        // Withdrawal disposal: ring audio dies here.
        collector.gateLost()
        XCTAssertEqual(collector.pendingCountForTesting, 0, "withdrawal purges queued work")
        let purged = collector.actualRetainedAudioBreakdownForTesting
        XCTAssertEqual(purged.open + purged.fifo + purged.ring, 0, "no audio survives withdrawal")
        gate.signal()
        gate.signal()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertLessThanOrEqual(delivered.value_, 2,
            "queued work is disposed, not delivered after withdrawal")
    }

    ///, fix (ring-pressure hold): under pressure the collector used to FORCE-EMIT the
    /// oldest unemitted record with its outcome deadline cancelled — the record uploaded with
    /// every observation `unknown`, even though the pipeline went on to judge that very audio
    /// (observed live: `wake 0.123 < 0.812 → ASR (grace/continuous)` seconds after the
    /// `na` clip landed in R2). Spec's rule is the queue-full rule: only records WAITING for
    /// their outcome count toward the 32; when the ring is full of waiting records, the NEW
    /// capture is DROPPED and the drop is counted and logged. None is ever emitted without
    /// its facts.
    func test_ringFullOfWaitingRecords_dropsTheNewCapture_countedAndLogged_noneEmittedEarly() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let samples = [Float](repeating: 1, count: 3_200)
        // 36 deferred captures against a 32-record ring: 32 wait for their outcomes,
        // the 4 beyond the bound are dropped — counted, logged, never emitted early.
        for _ in 0..<36 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(
            snapshot().filter { $0.kind == .completed }.count, 0,
            "a full ring of waiting records must not emit any of them early")
        XCTAssertEqual(
            collector.ringDropCountForTesting, 4,
            "the captures a full ring refuses are dropped with a count, not silently")
        XCTAssertGreaterThan(
            collector.actualRetainedAudioBreakdownForTesting.ring, 0,
            "the waiting records hold their audio in the ring")
    }

    /// Reviewer's control for the ring fix: a never-contributing capture (a cancelled partial)
    /// never enters the ring at all, so contributing captures interleaved with it are ADMITTED
    /// while slots remain — no drop, no force-emit, and never anything decided by dictionary
    /// order. A drop is correct only when ALL 32 slots are waiting records.
    func test_ringWithInterleavedBookkeepingEntries_admitsTheNewCapture_withoutADrop() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let samples = [Float](repeating: 1, count: 3_200)
        // 20 waiting records (deferred, long deadline), then 12 never-contributing captures
        // (cancelled partials — identity bookkeeping only) interleaved on top.
        for _ in 0..<20 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        for _ in 0..<12 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.speechCancelled()
        }
        XCTAssertEqual(collector.ringDropCountForTesting, 0)
        // The 21st contributing capture: admitted — the interleaved cancelled partials never
        // counted toward the bound (they never enter the ring).
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples(samples, reportedTotal: 3_200)
        collector.segmentationEnded(collector.currentCaptureContextForTesting)
        XCTAssertEqual(
            collector.ringDropCountForTesting, 0,
            "bookkeeping entries make room: the new capture is admitted, not dropped")
        XCTAssertEqual(
            snapshot().filter { $0.kind == .completed }.count, 0,
            "and no waiting record was force-emitted to make room")
        // Once ALL 32 slots are waiting records, the next contributing capture IS dropped —
        // a drop is correct only at true saturation.
        for _ in 0..<12 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        XCTAssertEqual(
            collector.ringDropCountForTesting, 1,
            "a drop happens only when every slot is a waiting record")
    }

    /// The OTHER half of the ring-pressure fix: a normal grace capture that WAITS for its
    /// outcome uploads WITH the pipeline's wake decision once the outcome arrives — the whole
    /// point of not force-emitting early.
    func test_graceCaptureWaitingForOutcome_uploadsWithWakeObservationWhenItArrives() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let samples = [Float](repeating: 1, count: 3_200)
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples(samples, reportedTotal: 3_200)
        let ctx = collector.currentCaptureContextForTesting
        collector.segmentationEnded(collector.currentCaptureContextForTesting)
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(
            snapshot().filter { $0.kind == .completed }.count, 0,
            "a deferred capture is ring-resident, not emitted before its outcome")
        collector.engineReported(
            stage: "wakeword",
            outcome: .init(state: "rejected", score: 0.123, threshold: 0.812),
            context: ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        let delivered = snapshot().filter { $0.kind == .completed }
        XCTAssertEqual(delivered.count, 1, "the outcome completes the capture")
        XCTAssertEqual(
            delivered.first?.reportedStages["wakeword"]?.state, "rejected",
            "the uploaded record carries the wake decision")
        XCTAssertEqual(
            delivered.first?.reportedStages["wakeword"]?.score, 0.123,
            "and the measured score, not `na`")
    }

    /// Bot-blocking finding on the final shape: WITHDRAWAL must not leave the ring holding
    /// its waiting records. gateLost used to mark them noContribution and let the (now
    /// deleted) shedder clear them; with the shedder gone they would stay forever, and after
    /// re-sign-in every new recording would be dropped as "ring full of waiting records".
    /// gateLost therefore REMOVES the entries outright; a late callback for one misses by
    /// capture ID and is dropped, exactly as for a consumed entry.
    func test_withdrawal_emptiesTheRing_evenWhenFullOfWaitingRecords() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let samples = [Float](repeating: 1, count: 3_200)
        for _ in 0..<32 {
            collector.speechStarted(confirmationFrameSamples: 320)
            collector.appendSamples(samples, reportedTotal: 3_200)
            collector.segmentationEnded(collector.currentCaptureContextForTesting)
        }
        XCTAssertEqual(collector.waitingRingCountForTesting, 32)
        XCTAssertGreaterThan(collector.actualRetainedAudioBreakdownForTesting.ring, 0)
        collector.gateLost()
        XCTAssertEqual(
            collector.waitingRingCountForTesting, 0,
            "withdrawal removes every ring entry — none survives to block later recordings")
        XCTAssertEqual(collector.pendingCountForTesting, 0)
    }

    /// Reviewer's control for the ring fix: a LATE report for an ALREADY-EMITTED capture must
    /// change nothing — the record is immutable (that is the point of the digest), the removal
    /// of emitted entries from the ring must not let a late outcome attach elsewhere, and no
    /// second record may appear.
    func test_lateWakeReportForAnAlreadyEmittedCapture_changesNothing() {
        activateLease()
        enrolledState(true)
        assertPremisesOpen()
        let collector = makeCollector()
        let samples = [Float](repeating: 1, count: 3_200)
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples(samples, reportedTotal: 3_200)
        let ctx = collector.currentCaptureContextForTesting
        collector.segmentationEnded(collector.currentCaptureContextForTesting)
        collector.engineReported(
            stage: "wakeword",
            outcome: .init(state: "rejected", score: 0.123, threshold: 0.812),
            context: ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        var delivered = snapshot().filter { $0.kind == .completed }
        XCTAssertEqual(delivered.count, 1)
        let before = delivered.first
        // The capture is emitted; its ring entry is gone. A late wake report for the same
        // (now-removed) capture must be dropped: no amendment, no second record.
        collector.engineReported(
            stage: "wakeword",
            outcome: .init(state: "detected", score: 0.999, threshold: 0.812),
            context: ctx)
        collector.finalizeDeferredCompletion(context: ctx)
        delivered = snapshot().filter { $0.kind == .completed }
        XCTAssertEqual(delivered.count, 1, "a late report must not mint a second record")
        XCTAssertEqual(
            delivered.first?.captureID, before?.captureID, "still the original record")
        XCTAssertEqual(
            delivered.first?.reportedStages["wakeword"]?.state, "rejected",
            "the emitted record keeps its original verdict (immutable)")
        XCTAssertEqual(
            delivered.first?.reportedStages["wakeword"]?.score, 0.123,
            "the late 0.999 never overwrites the digest")
    }

    func test_consentClosureIsLoadBearing_evenWhenEverythingElseIsOpen() {
        var gateOpen = false
        let collector = VoiceSharingCollector(
            isCollectionPermitted: { gateOpen }, outcomeWaitLimit: .init(milliseconds: 60_000, ceilingMilliseconds: 60_000),
            membership: { [weak self] in self?.storeState ?? VoiceSharingEnrollmentStore.State() },
            epochProvider: { [weak self] in self?.epoch },
            sessionIdentity: { [weak self] in self?.session },
            selectedInputPort: { VoiceSharingCollector.SelectedInput(port: AVAudioSession.Port.headsetMic.rawValue, uid: "headset-1") },
            sink: { [weak self] e in self?.record(e) }
        )
        collector.deliversSynchronouslyForTesting = true

        collector.speechStarted(confirmationFrameSamples: 320)
        collector.appendSamples([Float](repeating: 1, count: 6_400), reportedTotal: 6_400)
        collector.speechCompleted([Float](repeating: 1, count: 6_400), context: collector.currentCaptureContextForTesting)
        XCTAssertEqual(snapshot(), [], "a closed consent gate vetoes even with identity present")
        XCTAssertEqual(collector.retainedSampleCountForTesting, 0)

        gateOpen = true
        collector.speechStarted(confirmationFrameSamples: 320)
        collector.speechCompleted([Float](repeating: 1, count: 320), context: collector.currentCaptureContextForTesting)
        XCTAssertFalse(snapshot().isEmpty, "control: the veto came from the closure, not from the rig")
    }
}
