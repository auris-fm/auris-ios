import AVFoundation
import XCTest
@testable import podcasts

final class NativeAudioCaptureTests: XCTestCase {

    func test_capture_engineConfiguration_sampleRate() {
        let capture = NativeAudioCapture()
        // Engine should not be running by default
        XCTAssertFalse(capture.engine.isRunning)
    }

    func test_capture_hasInputNode() {
        let capture = NativeAudioCapture()
        // AVAudioEngine should have an input node available
        XCTAssertTrue(capture.engine.inputNode.numberOfInputs > 0 || capture.engine.inputNode.numberOfOutputs > 0)
    }

    func test_vadSegmenter_energyBasedDetection() {
        let segmenter = NativeVadSegmenter()
        var utteranceReceived = false
        segmenter.onUtterance = { _, _, _, _, _ in utteranceReceived = true }

        // Send speech-like samples (high energy)
        let speech: [Float] = (0..<320).map { sin(Float($0) * 0.1) }
        segmenter.process(speech)

        // Send silence samples
        let silence: [Float] = Array(repeating: 0, count: 320)
        segmenter.process(silence)

        // The energy-based stub should detect speech from high-energy samples
        // But utterance won't fire until silence timeout, which won't happen synchronously
        XCTAssertFalse(utteranceReceived, "Utterance should not fire without silence timeout")
    }

    /// Confirmation still requires CONSECUTIVE speech frames, but the audio of an interrupted
    /// burst is no longer thrown away.
    ///
    /// The expectation here used to be `[[1, 1, 1, 1, 0, 0]]`: interrupted bursts discarded. That
    /// encoded the defect this change removes — dropping the frames before confirmation cost the
    /// start of every command (a measured 240 ms attack). Interrupted frames are now held as
    /// bounded pre-roll and prepended on confirmation, so the utterance also contains them while
    /// the CONSECUTIVE rule still decides when it activates.
    func test_vadSegmenter_requiresConsecutiveSpeechFrames_andKeepsThePreRollAudio() {
        let segmenter = NativeVadSegmenter(
            threshold: 0.5,
            silenceTimeoutMs: -1,
            minSpeechFrames: 2
        )
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        segmenter.process([1, 1])
        segmenter.process([0, 0])
        segmenter.process([1, 1])
        segmenter.process([0, 0])

        XCTAssertTrue(
            utterances.isEmpty,
            "interrupted bursts must not activate the VAD, however much audio they held"
        )

        segmenter.process([1, 1])
        segmenter.process([1, 1])
        segmenter.process([0, 0])

        // The two consecutive frames confirm; the held pre-roll precedes them in order, and the
        // trailing sub-threshold frame is retained as part of the utterance.
        XCTAssertEqual(
            utterances,
            [[1, 1, 0, 0, 1, 1, 0, 0, 1, 1, 1, 1, 0, 0]],
            "the confirmed utterance must carry the pre-roll audio in capture order"
        )
    }

    // MARK: - Retention contract (recognition-pipeline.md "Utterance lifecycle")
    //
    // The spec requires captured speech to be retained continuously through its natural
    // endpoint: an internal duration bound must not end an utterance, and must never
    // reach ASR as a truncated fragment. iOS has no duration bound wired today
    // (`maxUtteranceMs` defaults to nil and no call site passes it), so retention holds
    // by construction. These tests pin that property so a future caller cannot
    // reintroduce a bound silently.

    /// 30 seconds of continuous speech — twice the 15s bound the spec retires — must
    /// produce **no** utterance until real silence arrives. A duration bound would
    /// emit here, which is the defect the spec clause names.
    func test_continuousSpeechPastAnyDurationBound_isNotEmittedAsAFragment() {
        let segmenter = NativeVadSegmenter()
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        // 16 kHz * 30 s = 480_000 samples, fed in 320-sample frames (20 ms).
        // Constant amplitude 1.0 => RMS 1.0, well above the default 0.002 threshold.
        let frameCount = 480_000 / 320
        let speech = [Float](repeating: 1.0, count: 320)
        for _ in 0..<frameCount {
            segmenter.process(speech)
        }

        XCTAssertTrue(
            utterances.isEmpty,
            "30s of continuous speech was emitted as \(utterances.count) fragment(s); a duration bound is truncating audio into ASR"
        )
    }

    /// The same 30 seconds, once real silence arrives, must be delivered as **one**
    /// utterance holding **all** the speech — retained, not restarted.
    func test_continuousSpeech_isRetainedAndDeliveredWholeAtTheNaturalEndpoint() {
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: -1)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        let frames = 480_000 / 320
        let speech = [Float](repeating: 1.0, count: 320)
        for _ in 0..<frames {
            segmenter.process(speech)
        }
        // Non-energetic frame; silenceTimeoutMs = -1 forces the natural-endpoint emit.
        segmenter.process([Float](repeating: 0, count: 320))

        XCTAssertEqual(utterances.count, 1, "Expected one retained utterance, got \(utterances.count)")
        // 480_000 speech samples + the trailing silence frame.
        XCTAssertEqual(utterances.first?.count, 480_000 + 320, "Utterance was truncated: a duration bound discarded words")
    }

    /// A follow-up spoken without an intervening transport-level restart is joined with
    /// what preceded it rather than executed as a fragment — the spec's
    /// "join retained audio across them" clause.
    func test_internalFramingBoundary_doesNotExecuteAFragment() {
        // A long silence timeout makes a single quiet frame a framing boundary rather
        // than an endpoint: the utterance stays open across it.
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: 10_000)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        // Two bursts separated by a single non-energetic frame: a framing boundary,
        // not an endpoint. Retention requires the two be delivered together.
        //
        // Each burst carries at least `minSpeechFrames` (default 5) so the utterance is
        // genuinely active at the boundary — the confirmation rule discards *pre-speech*
        // audio by design, which is a different behaviour from dropping retained words.
        let speech = [Float](repeating: 1.0, count: 320)
        let silence = [Float](repeating: 0, count: 320)
        for _ in 0..<6 { segmenter.process(speech) }
        segmenter.process(silence)
        for _ in 0..<6 { segmenter.process(speech) }

        // Nothing emitted: the quiet frame was treated as a boundary, and the words on
        // both sides are still retained in one open utterance.
        XCTAssertTrue(
            utterances.isEmpty,
            "A framing boundary emitted \(utterances.count) fragment(s) instead of joining retained audio"
        )
        // A further quiet frame still does not reach the 10s endpoint, so the utterance
        // remains open and un-emitted — the point being that no fragment was executed.
        segmenter.process(silence)
        XCTAssertTrue(utterances.isEmpty, "No endpoint was reached, so nothing may be emitted")
    }

    /// The retained utterance is delivered whole once the natural endpoint actually
    /// arrives, including the words spoken before the framing boundary.
    func test_wordsBeforeAFramingBoundaryAreNotDiscarded() {
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: -1)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        let speech = [Float](repeating: 1.0, count: 320)
        let silence = [Float](repeating: 0, count: 320)
        for _ in 0..<6 { segmenter.process(speech) }
        // Endpoint reached here by the -1 timeout; the emitted utterance must contain
        // all six speech frames, not a truncated remainder.
        segmenter.process(silence)

        XCTAssertEqual(utterances.count, 1)
        XCTAssertEqual(utterances.first?.count, 6 * 320 + 320, "Words spoken before the endpoint were discarded")
    }

    /// Verification of the absence itself: the wired production segmenter cannot bind a
    /// duration limit, so the force-emit branch is unreachable. If someone later wires
    /// `maxUtteranceMs`, this fails and the retention clause must be re-argued.
    func test_productionSegmenterWiresNoDurationBound() {
        let segmenter = NativeVadSegmenter(threshold: 0.020)  // exactly VoiceControlAssembly's construction
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        // 60 s of unbroken speech: far beyond any plausible bound.
        let speech = [Float](repeating: 1.0, count: 320)
        for _ in 0..<(960_000 / 320) {
            segmenter.process(speech)
        }
        XCTAssertTrue(utterances.isEmpty, "The production segmenter emitted on an internal bound")
    }

    /// The loss in the confirmation rule is the *interruption* branch, not the buffering.
    ///
    /// Pending frames are appended before `minSpeechFrames` is tested, so energy audio is
    /// not withheld while unconfirmed. What discards it is one non-energetic frame arriving
    /// before confirmation: that branch clears the buffer, and the pending audio goes with
    /// it. This is correct pre-speech rejection — the segmenter declining to treat
    /// sub-threshold energy as speech — and is **not** the retention defect, which concerns
    /// audio already accepted as speech. Pinned so it is not loosened while chasing that
    /// clause, which would trade a correct rejection for false triggers.
    /// Audio from an interrupted, unconfirmed run is RETAINED as bounded pre-roll.
    ///
    /// The previous expectation (5 * 320 + 320, the unconfirmed run discarded) asserted the very
    /// defect this change removes: discarding the frames before confirmation loses the opening of
    /// the command — measured at 240 ms of attack. The retention itself was never the defect; the
    /// UNBOUNDED retention was, and that is what the pre-roll bound now prevents.
    func test_interruptionBeforeConfirmation_keepsPendingFramesWithinThePreRollBound() {
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: -1)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        // Four energetic frames — one below the default minSpeechFrames of 5 — then an
        // interruption, then a confirmed utterance.
        for _ in 0..<4 { segmenter.process([Float](repeating: 1.0, count: 320)) }
        segmenter.process([Float](repeating: 0, count: 320))
        for _ in 0..<5 { segmenter.process([Float](repeating: 1.0, count: 320)) }
        segmenter.process([Float](repeating: 0, count: 320))

        XCTAssertEqual(utterances.count, 1)
        // The interrupted run, the interrupting frame and the confirmed run all precede the
        // command, so all of it is kept and the utterance starts when the audio did.
        let expected = 4 * 320 + 320 + 5 * 320 + 320
        XCTAssertEqual(
            utterances.first?.count, expected,
            "Expected the interrupted run to be retained as pre-roll; got \(utterances.first?.count ?? -1) samples"
        )
        XCTAssertLessThanOrEqual(
            utterances.first?.count ?? 0,
            NativeVadSegmenter.maxPreRollSamples + 6 * 320,
            "retained audio must stay within the pre-roll bound rather than growing without limit"
        )
    }
}

// MARK: - Capture teardown ownership

/// Records the session calls `NativeAudioCapture` makes so a test can assert on
/// the ownership-sensitive teardown without touching the real `AVAudioSession`.
final class FakeCaptureAudioSession: CaptureAudioSession {
    private(set) var configureCount = 0
    private(set) var restorePlaybackCategoryCount = 0
    private(set) var setActiveCalls: [(active: Bool, notifyOthers: Bool)] = []

    func configureForCapture() throws {
        configureCount += 1
    }

    func restorePlaybackCategory() {
        restorePlaybackCategoryCount += 1
    }

    func setActive(_ active: Bool, notifyOthers: Bool) throws {
        setActiveCalls.append((active, notifyOthers))
    }

    var currentSampleRate: Double = 16_000
}

extension NativeAudioCaptureTests {

    /// SPEECH SPAN, not segment: `lastSpeechSeconds` is the span from the
    /// utterance's first speech frame to its first trailing silence — the
    /// leading NON-SPEECH run and the trailing hangover are excluded, and
    /// pauses inside the span ride along with it (bounded by the pre-roll).
    func test_leadingSilence_isNotCountedAsSpeech() {
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: -1)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        segmenter.process([Float](repeating: 0, count: 3 * 320))
        for _ in 0..<5 { segmenter.process([Float](repeating: 1.0, count: 320)) }
        segmenter.process([Float](repeating: 0, count: 320))

        XCTAssertEqual(utterances.count, 1)
        XCTAssertEqual(
            segmenter.lastSpeechSeconds, 5.0 * 320.0 / 16000.0, accuracy: 0.001,
            "the 0.96 s of leading silence is pre-roll, not speech; got \(segmenter.lastSpeechSeconds)"
        )
    }

    /// An unconfirmed run interrupted before confirmation starts the speech
    /// span where the classifier first said speech: the interrupting silence
    /// frame rides along inside the span (as pauses after confirmation do), so
    /// the 1.2 s threshold calibrates on the real span.
    func test_anInterruptedRun_keepsItsPlaceInTheSpeechSpan() {
        let segmenter = NativeVadSegmenter(silenceTimeoutMs: -1)
        var utterances: [[Float]] = []
        segmenter.onUtterance = { utterance, _, _, _, _ in utterances.append(utterance) }

        segmenter.process([Float](repeating: 0, count: 3 * 320))
        for _ in 0..<4 { segmenter.process([Float](repeating: 1.0, count: 320)) }
        segmenter.process([Float](repeating: 0, count: 320))
        for _ in 0..<5 { segmenter.process([Float](repeating: 1.0, count: 320)) }
        segmenter.process([Float](repeating: 0, count: 320))

        XCTAssertEqual(utterances.count, 1)
        // 9 speech frames plus the one interrupting silence inside the span:
        // 4480 - 960 leading - 320 trailing = 3200.
        XCTAssertEqual(
            segmenter.lastSpeechSeconds, 3200.0 / 16000.0, accuracy: 0.001,
            "the span opens at the interrupted run's first speech frame; got \(segmenter.lastSpeechSeconds)"
        )
    }

    /// Critical: stopping capture reached the real shared `AVAudioSession` and
    /// unconditionally called `setActive(false, ...)`, so stopping listening
    /// could stop the user's podcast. With playback owning the session, teardown
    /// must restore the category but must not deactivate.
    func test_stop_whenPlaybackOwnsSession_restoresCategoryButDoesNotDeactivate() {
        let session = FakeCaptureAudioSession()
        let capture = NativeAudioCapture(session: session, isPlaybackActive: { true })

        capture.stop(keepSession: false)

        XCTAssertEqual(session.restorePlaybackCategoryCount, 1,
                       "capture still restores the playback-friendly category")
        XCTAssertFalse(session.setActiveCalls.contains { !$0.active },
                       "a playback-owned session must never be deactivated (that stops the podcast)")
    }

    /// `stop(keepSession: true)` is the device-change restart path: the owner keeps
    /// the session acquisition it made, because tearing it down here would strip the
    /// input route the restart still needs. Capture must therefore leave the session
    /// EXACTLY as it is — no category restore, no deactivation. `stop(keepSession:
    /// false)` is the control that proves the same real class does tear down when
    /// asked. Fails if the keep branch tears the session down.
    func test_stop_keepSession_leavesTheSessionExactlyAsItIs() {
        let session = FakeCaptureAudioSession()
        let capture = NativeAudioCapture(session: session, isPlaybackActive: { false })

        capture.stop(keepSession: true)

        XCTAssertEqual(session.restorePlaybackCategoryCount, 0,
                       "keepSession must not touch the category — the restart still needs the route")
        XCTAssertTrue(session.setActiveCalls.isEmpty,
                      "keepSession must not deactivate (or activate) — the session stays as the owner left it")
    }

    /// Control: with playback inactive, capture owns the session and may release it.
    func test_stop_whenPlaybackInactive_deactivatesCaptureOwnedSession() {
        let session = FakeCaptureAudioSession()
        let capture = NativeAudioCapture(session: session, isPlaybackActive: { false })

        capture.stop(keepSession: false)

        XCTAssertEqual(session.restorePlaybackCategoryCount, 1)
        XCTAssertTrue(session.setActiveCalls.contains { !$0.active && $0.notifyOthers },
                      "with playback inactive, the session capture activated is deactivated")
    }

    /// The ownership signal is read at teardown time, not sampled when capture
    /// started: playback can begin while listening.
    func test_stop_rechecksPlaybackOwnershipAtTeardownTime() {
        var playbackActive = false
        let session = FakeCaptureAudioSession()
        let capture = NativeAudioCapture(session: session, isPlaybackActive: { playbackActive })

        // Playback starts after the capture object was built.
        playbackActive = true
        capture.stop(keepSession: false)

        XCTAssertFalse(session.setActiveCalls.contains { !$0.active },
                       "playback began during capture; teardown must observe it and leave the session active")
    }
}

/// Pins the SUBSCRIBED capture-instant callback boundary: the control calls the same
/// delivery function the production tap calls and observes what a real
/// `onCapturedSamples` subscriber receives.
extension NativeAudioCaptureTests {
    func test_validHostTime_deliversTheHardwareCaptureInstantToASubscriber() throws {
        let capture = NativeAudioCapture()
        var received: [([Float], MonotonicTime?)] = []
        capture.onCapturedSamples = { samples, instant, _ in received.append((samples, instant)) }

        let hostTime: UInt64 = 987_654_321
        let when = AVAudioTime(hostTime: hostTime, sampleTime: 0, atRate: 16_000)
        XCTAssertTrue(when.isHostTimeValid, "fixture must carry a valid host time")

        // The SAME function the tap calls — not a parallel copy of its arithmetic.
        capture.deliver([0.25, -0.25], when: when, tapSession: 0)

        XCTAssertEqual(received.count, 1, "the subscriber must observe the tap's delivery")
        XCTAssertEqual(received.first?.0, [0.25, -0.25], "the samples must reach the subscriber")
        let instant = try XCTUnwrap(received.first?.1, "a valid host time must deliver an instant")
        XCTAssertEqual(instant, AVAudioTime.seconds(forHostTime: hostTime),
                       "the delivered instant must be the buffer's own host time, not arrival time")
    }

    /// `deliver` must report the session it is GIVEN, not whatever is current at delivery.
    ///
    /// This is the wire the fake capture concealed: production passed the mutable property
    /// instead of the value captured when the tap was installed, so a buffer queued before a
    /// restart would report the new session and pass the fence.
    func test_deliverCarriesTheSessionItIsGivenRatherThanTheCurrentTapSession() {
        let capture = NativeAudioCapture()
        var deliveredSession: Int?
        capture.onCapturedSamples = { _, _, session in deliveredSession = session }

        // The current tap has moved on, as it would after a restart.
        capture.tapSession = 2
        let when = AVAudioTime(hostTime: 987_654_321, sampleTime: 0, atRate: 16_000)

        // A buffer from the OLD tap is released.
        capture.deliver([0.1], when: when, tapSession: 1)

        XCTAssertEqual(
            deliveredSession, 1,
            "deliver reported the current tap's session instead of the session the buffer was "
                + "captured in, so stale audio passes as new-session audio"
        )
    }

    func test_invalidHostTime_deliversNilToASubscriberSoTheConsumerDoesNotGuess() {
        let capture = NativeAudioCapture()
        var received: [([Float], MonotonicTime?)] = []
        capture.onCapturedSamples = { samples, instant, _ in received.append((samples, instant)) }

        // A sample-time-only AVAudioTime has no valid host time — the shape the tap
        // sees on routes where the hardware clock is unavailable.
        let when = AVAudioTime(sampleTime: 512, atRate: 16_000)
        XCTAssertFalse(when.isHostTimeValid, "fixture must carry an INVALID host time")

        capture.deliver([0.25], when: when, tapSession: 0)

        XCTAssertEqual(received.count, 1, "the subscriber must observe the delivery")
        XCTAssertNil(received.first?.1,
                     "an invalid host time must deliver nil, never fall back to arrival time")
    }
}
