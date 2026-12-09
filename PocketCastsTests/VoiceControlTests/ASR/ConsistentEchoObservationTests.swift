import XCTest
@testable import podcasts

/// PR50 review r4357901593 fix: the bleed-filter inputs (retained samples, audible-end offset,
/// render anchor) must come from ONE lock acquisition. Split reads straddling an append displace
/// the alignment by exactly the samples appended between the reads.
final class ConsistentEchoObservationTests: XCTestCase {

    /// THE SPLIT-READ DEFECT, pinned at the arithmetic level: the offset a SECOND acquisition
    /// returns no longer describes the SNAPSHOT the first acquisition took. The filter compared
    /// the mic segment against the stale samples but aligned it with the post-append offset —
    /// displaced by exactly the appended count — which is how the assistant's own voice passed
    /// the bleed filter while talking over a streaming answer.
    func test_splitReadsStraddlingAnAppendDisplaceTheAlignmentByTheAppend() {
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 0.05)
        let capacity = 16_000 * 5 / 100 // 800 samples retained
        reference.append([Float](repeating: 0.1, count: capacity))
        // Rendered position AT the snapshot's end: the audible end is the last retained sample.
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(capacity), sourceSampleRate: 16_000, hostTime: 0))

        let staleSamples = reference.snapshot()
        let correctOffsetForStaleSamples = capacity // rendered end == stale window end

        // The producer appends BETWEEN the two reads (what a streaming answer does continuously).
        let appended = 300
        reference.append([Float](repeating: 0.1, count: appended))
        let splitOffset = reference.audibleEndOffsetInRetainedWindow()

        let audible = try! XCTUnwrap(splitOffset)
        // The window slid forward by `appended`, so the recomputed offset is displaced by exactly
        // that much from the offset the stale snapshot required.
        XCTAssertEqual(audible, correctOffsetForStaleSamples - appended,
                       "premise: a second read after an append describes the NEW window")
        XCTAssertNotEqual(audible, correctOffsetForStaleSamples,
                          "premise: the split pair disagrees by the appended count")
        _ = staleSamples
    }

    /// THE FIX: `consistentObservation()` reads samples, offset and anchor under ONE lock, and
    /// the engine's filter path passes that observation onward. A producer appending
    /// concurrently can never make the returned pair disagree: every observation taken during
    /// the append storm satisfies 0 ≤ offset ≤ samples.count — the audible position is always
    /// inside the window the RETURNED samples index.
    func test_concurrentAppendsNeverSplitTheObservation() {
        // LARGE window + THROTTLED producer: the producer advances the anchor continuously for
        // the whole observation run (an append every ~150µs across ~150ms), so anchor advances
        // land inside any split read's inter-acquisition gaps at a high rate. The first version
        // of this control exhausted its headroom in ~9ms and the split mutant survived it.
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 10.0)
        let capacity = 16_000 * 10 // 160000
        let stride = 8
        let appended = Counter() // total samples the producer has appended
        reference.append([Float](repeating: 0.1, count: capacity / 2))
        appended.bump(by: capacity / 2)
        // NOTE: the producer below runs UNGATED (no sleep): an anchor advance every ~1µs is
        // what makes a nanosecond-scale inter-acquisition gap detectable at all. A throttled
        // producer never lands an advance inside a split read's gap and the mutant survives.

        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(capacity / 2), sourceSampleRate: 16_000, hostTime: 0))

        let producerStop = AtomicFlag()
        var producer: Thread? = nil
        producer = Thread { [appended] in
            var tick: Float = 0.1
            while !producerStop.load() {
                // Stay below capacity so the window never trims: count == tracked total.
                if appended.load() + stride > capacity * 9 / 10 { break }
                tick += 0.001
                reference.append([Float](repeating: tick, count: stride))
                let total = appended.bump(by: stride)
                reference.recordRenderPosition(PlaybackRenderAnchor(
                    renderedFrames: Double(total), sourceSampleRate: 16_000, hostTime: 0))
            }
        }
        producer?.start()
        for iteration in 0..<150_000 {
            let observation = reference.consistentObservation()
            if let offset = observation.audibleEndOffset {
                XCTAssertTrue(offset >= 0 && offset <= observation.samples.count,
                              "iteration \(iteration): the offset (\(offset)) must index the "
                                  + "returned window (\(observation.samples.count) samples) — a "
                                  + "violation means the observation was split across reads")
                if let anchor = observation.renderAnchor {
                    // The window never trims and the anchor IS the appended total the window
                    // ends at, so a consistent read's offset equals its own anchor.
                    XCTAssertEqual(offset, Int(anchor.renderedPipelineSamples),
                                   "iteration \(iteration): the offset must be computed from "
                                       + "the anchor read WITH it — a mismatch means the pair "
                                       + "was split across reads")
                }
            }
        }
        producerStop.store(true)
        // Join the producer (review nit): no busy loop contending into subsequent tests.
        let joinDeadline = Date().addingTimeInterval(5)
        while producer?.isFinished == false && Date() < joinDeadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    /// The engine consumes the OBSERVATION it took, not a fresh read: an append landing after the
    /// observation must not shift the offset the filter uses. A fresh re-read after the append
    /// returns an offset displaced by the append — this control fails on exactly that.
    func test_engineOffsetUsesTheObservationItTookNotAFreshRead() {
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 0.05)
        let capacity = 16_000 * 5 / 100
        reference.append([Float](repeating: 0.1, count: capacity))
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(capacity), sourceSampleRate: 16_000, hostTime: 0))

        let observation = reference.consistentObservation()
        let expected = try! XCTUnwrap(observation.audibleEndOffset)

        // The producer appends AFTER the observation was taken.
        reference.append([Float](repeating: 0.1, count: 300))

        let engine = VoiceAsrEngine(
            capture: ParkedCapture(),
            segmenter: NativeVadSegmenter(threshold: 0.020),
            backend: IdleBackend(),
            signalFilter: SignalFilter(),
            wakeWordDetector: QuietWake(),
            gracePeriodSignal: GracePeriodSignal())
        engine.setEchoReference(reference)
        let used = engine.engineOffsetFromObservationForTesting(observation: observation)
        XCTAssertEqual(used, expected,
                       "the filter must use the offset from the observation it took; a fresh "
                           + "re-read after an append is displaced and misaligns the correlation")
    }

    // MARK: - THE ONSET ECHO GATE (barge-in)

    /// Builds the engine with a REAL reference carrying the given PCM and a REAL segmenter, so
    /// the controls run the production subtraction path end to end.
    private func makeReference(_ samples: [Float]?) -> PlaybackEchoReference? {
        guard let samples else { return nil }
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 10.0)
        reference.append(samples)
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(samples.count), sourceSampleRate: 16_000, hostTime: 0))
        return reference
    }

    /// Returns the reference too: fixtures that drive per-frame anchors retain and advance
    /// it themselves — the engine exposes no getter.
    private func gateEngine(
        referenceSamples: [Float]?,
        route: VoiceAsrEngine.EchoFilterRoute = .builtInSpeaker,
        routeDelay: TimeInterval? = nil) -> (NativeVadSegmenter, VoiceAsrEngine, PlaybackEchoReference?) {
        let segmenter = NativeVadSegmenter(threshold: 0.020, silenceTimeoutMs: -1, minSpeechFrames: 2)
        // Always inject a DETERMINISTIC provider: the engine's production default returns a
        // cached live-session latency, and a simulator reports a real nonzero value that
        // would shift every search center by an environment-dependent amount.
        let engine = VoiceAsrEngine(
            capture: ParkedCapture(),
            segmenter: segmenter,
            backend: IdleBackend(),
            signalFilter: SignalFilter(),
            wakeWordDetector: QuietWake(),
            gracePeriodSignal: GracePeriodSignal(),
            routeDelayProvider: { routeDelay ?? 0.0 })
        engine.setEchoFilterRoute(route)
        let reference = makeReference(referenceSamples)
        if let reference { engine.setEchoReference(reference) }
        engine.installCaptureCallbacksForTesting()
        return (segmenter, engine, reference)
    }

    /// Feeds one 320-sample frame every 20 ms.
    private func feed(_ segmenter: NativeVadSegmenter, _ frames: [[Float]]) {
        for (index, frame) in frames.enumerated() {
            segmenter.process(frame, capturedAt: MonotonicTime(Double(index) * 0.02))
        }
    }

    /// ECHO ALONE: the mic hears only the answer. No frame may fire the hook, however long the
    /// echo segment runs — the answer must keep playing.
    func testOnsetCorrelatingWithThePlaybackReferenceDoesNotFireTheHook() {
        let referencePattern = [Float](repeating: 0.1, count: 16_000 / 2) // 0.5s of the answer
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 10.0)
        reference.append(referencePattern)
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(referencePattern.count), sourceSampleRate: 16_000, hostTime: 0))
        let segmenter = NativeVadSegmenter(threshold: 0.020, silenceTimeoutMs: -1, minSpeechFrames: 2)
        let engine = VoiceAsrEngine(
            capture: ParkedCapture(),
            segmenter: segmenter,
            backend: IdleBackend(),
            signalFilter: SignalFilter(),
            wakeWordDetector: QuietWake(),
            gracePeriodSignal: GracePeriodSignal())
        engine.setEchoFilterRoute(.builtInSpeaker)
        engine.setEchoReference(reference)
        engine.installCaptureCallbacksForTesting()
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        // The mic confirms speech whose content is the answer itself (echo of the speaker),
        // and keeps hearing only the answer for the whole segment.
        let echoFrame = [Float](repeating: 0.1, count: 320)
        feed(segmenter, (0..<6).map { _ in echoFrame })

        XCTAssertEqual(onsets, 0,
            "an onset the gate attributes to playback echo must not stop the answer")
    }

    /// The gate opens on genuine speech: mic content the filter cannot attribute to the
    /// reference fires the hook — a real user talking over the answer stops it.
    func testGenuineOnsetCorrelatingWithNothingFiresTheHook() {
        let referencePattern = [Float](repeating: 0.1, count: 16_000 / 2)
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 10.0)
        reference.append(referencePattern)
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(referencePattern.count), sourceSampleRate: 16_000, hostTime: 0))
        let segmenter = NativeVadSegmenter(threshold: 0.020, silenceTimeoutMs: -1, minSpeechFrames: 2)
        let engine = VoiceAsrEngine(
            capture: ParkedCapture(),
            segmenter: segmenter,
            backend: IdleBackend(),
            signalFilter: SignalFilter(),
            wakeWordDetector: QuietWake(),
            gracePeriodSignal: GracePeriodSignal())
        engine.setEchoFilterRoute(.builtInSpeaker)
        engine.setEchoReference(reference)
        engine.installCaptureCallbacksForTesting()
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        // The mic confirms speech that does not match the answer anywhere, sustained past the
        // run bound.
        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }
        feed(segmenter, (0..<6).map { _ in voice })

        XCTAssertEqual(onsets, 1, "genuine near-end speech fires exactly once")
    }

    /// SPEECH MIXED WITH THE ANSWER FROM THE FIRST FRAME: correlation with some output is not
    /// permission to drop the user's utterance. After the echo is subtracted, the speech is
    /// still there — the answer must stop.
    func testSpeechMixedWithTheEchoFromTheStartStillFiresTheHook() {
        // TIME-VARYING answer, so the mixture genuinely correlates with its playback window.
        let referenceSamples = (0..<16_000 / 2).map { i -> Float in
            0.1 * sin(Float(i) * 0.3)
        }
        let (segmenter, engine, _) = gateEngine(referenceSamples: referenceSamples)
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        // Near-end speech at HALF the echo's RMS, uncorrelated with it. The reviewer's red
        // condition: the OLD normalized-correlation verdict would have accepted this frame as
        // playback bleed (the mixture's correlation with the aligned window is well above the
        // old 0.7 cutoff — asserted below), so the user's speech would have been swallowed.
        // The residual gate must still see the speech after subtraction and fire.
        let echo = Array(referenceSamples.suffix(320))
        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.05 : -0.05) }
        let mixed = zip(voice, echo).map { $0 + $1 }

        // SUBSTANTIATING THE RED CLAIM in-suite: the same least-squares fit the gate uses,
        // normalized the way the old correlation verdict normalized it, must sit above 0.7.
        var echoEnergy: Float = 0, dot: Float = 0, micEnergy: Float = 0
        for i in 0..<320 {
            echoEnergy += echo[i] * echo[i]
            dot += mixed[i] * echo[i]
            micEnergy += mixed[i] * mixed[i]
        }
        let oldNormalized = dot / sqrt(micEnergy * echoEnergy)
        XCTAssertGreaterThan(oldNormalized, 0.7,
            "fixture must remain a mixture the OLD correlation gate would reject as bleed")

        feed(segmenter, (0..<6).map { _ in mixed })

        XCTAssertEqual(onsets, 1,
            "user speech mixed with the answer must stop it, echo or no echo")
    }

    /// SPEECH JOINING A SEGMENT THE ECHO OPENED: the echo's own frames must not fire (asserted
    /// frame by frame BEFORE the join), and the segment must stay barge-in-eligible — when the
    /// user's voice arrives, the answer stops before the endpoint. The reference PCM is
    /// TIME-VARYING and the segment keeps its pre-roll, so a gate that compared a frame against
    /// the wrong playback window, or double-processed the confirming frame, cannot pass by
    /// accident.
    func testSpeechJoiningAnEchoOpenedSegmentStillFiresTheHook() {
        // Time-varying answer: a slow sinusoid, so every playback window is distinct.
        let referenceSamples = (0..<16_000 / 2).map { i -> Float in
            0.05 * (1 + sin(Float(i) * 0.01))
        }
        let (segmenter, engine, reference) = gateEngine(referenceSamples: referenceSamples)
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        // Near-end speech, uncorrelated with the answer and of different shape than the echo.
        let voice = (0..<320).map { i -> Float in
            0.45 * sin(Float(i) * 0.21) + Float(i % 2 == 0 ? 0.15 : -0.15)
        }

        // EACH frame gets its OWN aligned, varying echo window: frame i hears reference
        // samples [320i, 320i+320), with the render anchor advanced to match, and timestamps
        // stay monotonic (20 ms per frame). A gate that pinned every frame to one static
        // window, or restarted timestamps, cannot pass this by accident.
        func feedFrame(_ index: Int, _ frame: [Float]) -> Void {
            reference!.recordRenderPosition(PlaybackRenderAnchor(
                renderedFrames: Double(320 * (index + 1)),
                sourceSampleRate: 16_000,
                hostTime: 0.02 * Double(index + 1)))
            segmenter.process(frame, capturedAt: MonotonicTime(0.02 * Double(index)))
        }

        // Three echo frames: assert zero after EACH, before any voice exists.
        for i in 0..<3 {
            feedFrame(i, Array(referenceSamples[(320 * i)..<(320 * i + 320)]))
            XCTAssertEqual(onsets, 0, "echo frame \(i) alone must not fire the hook")
        }
        // Three mixed frames: the residual run builds. Zero after the first two, then one.
        for i in 3..<5 {
            let echo = Array(referenceSamples[(320 * i)..<(320 * i + 320)])
            feedFrame(i, zip(echo, voice).map { $0 + $1 })
            XCTAssertEqual(onsets, 0, "mixed frame \(i) must not fire before the run completes")
        }
        let echo = Array(referenceSamples[(320 * 5)..<(320 * 5 + 320)])
        feedFrame(5, zip(echo, voice).map { $0 + $1 })
        XCTAssertEqual(onsets, 1,
            "speech joining an echo-opened segment must stop the answer before the endpoint")
    }

    /// EXTERNAL ROUTE WITH AN ACTIVE REFERENCE (spec, round 6/7): Bluetooth/AirPlay delay is
    /// the route's REPORTED latency, not the built-in speaker's acoustic window. The fixture
    /// ADVANCES the reference like real playback — nonrepeating PCM appended per frame, the
    /// render anchor moved with it, timestamps strictly monotonic — and the tracked lag must
    /// follow: echo arriving at the reported 150 ms delay cannot stop the answer for as long
    /// as it plays alone, and near-end speech joining the echo-opened segment still does.
    func testExternalRouteEchoAtReportedDelayDoesNotFireUntilSpeechJoins() {
        let (segmenter, engine, retained) = gateEngine(
            referenceSamples: [], route: .external, routeDelay: 0.15)
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }
        let reference = retained!

        // Nonrepeating answer PCM: a chirping sinusoid whose phase never repeats within the
        // fixture, so a stale or wrong reference slice cannot masquerade as the echo window.
        var phase: Float = 0
        var clock = 0.0
        func advancePlayback() {
            let chunk = (0..<320).map { _ -> Float in
                phase += 0.013
                return 0.1 * sin(phase)
            }
            reference.append(chunk)
            clock += 0.02
            reference.recordRenderPosition(PlaybackRenderAnchor(
                renderedFrames: Double(reference.consistentObservation().samples.count),
                sourceSampleRate: 16_000,
                hostTime: clock))
        }
        // The mic frame for playback moment `clock`: the echo heard now was emitted one
        // reported-delay (2400 samples) earlier.
        func echoNow() -> [Float] {
            let cursor = reference.consistentObservation().samples.count
            let lag = Int(0.15 * 16_000)
            return Array(reference.consistentObservation().samples[(cursor - lag - 320)..<cursor - lag])
        }
        func feedMic(_ frame: [Float]) {
            segmenter.process(frame, capturedAt: MonotonicTime(clock - 0.02))
        }

        // Prime the retained window (playback ran before the mic noticed speech), then five
        // pure echo frames as playback advances, then three mixed frames.
        for _ in 0..<9 { advancePlayback() }
        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.05 : -0.05) }
        for i in 0..<5 {
            advancePlayback()
            feedMic(echoNow())
            XCTAssertEqual(onsets, 0, "echo frame \(i) at the route's reported delay must not fire")
        }
        for i in 0..<2 {
            advancePlayback()
            feedMic(zip(echoNow(), voice).map { $0 + $1 })
            XCTAssertEqual(onsets, 0, "the residual run is not complete yet at mixed frame \(i)")
        }
        advancePlayback()
        feedMic(zip(echoNow(), voice).map { $0 + $1 })
        XCTAssertEqual(onsets, 1,
            "near-end speech joining on an external route must still stop the answer")
    }

    /// OFF-GRID, DRIFTING LAG (reviewer, round 8): the true route delay sits BETWEEN the
    /// 320-sample grid points, then shifts well outside the tracking neighborhood while
    /// staying inside the route window. The gate must refine below the coarse grid, recognize
    /// the shift by re-searching the route window, keep the answer playing through pure echo,
    /// and still stop when near-end speech joins. The PCM is deterministic nonperiodic, so no
    /// accidental alignment can pass this.
    func testOffGridDriftingLagTracksEchoUntilSpeechJoins() {
        let (segmenter, engine, retained) = gateEngine(
            referenceSamples: [], route: .external, routeDelay: 0.15)
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }
        let reference = retained!

        // Deterministic nonperiodic PCM: a LINEAR CHIRP (instantaneous frequency sweeping
        // 380 Hz → 1070 Hz across the fixture, so no period repeats anywhere) under a slow
        // envelope. Exact alignment is the only alignment that subtracts to silence: a few
        // samples off smears the sweep phase across the window, and a stale lag decorrelates
        // completely.
        var globalI = 0
        func echoSample() -> Float {
            let carrier = 0.1 * sin(Float(globalI) * (0.15 + 0.00004 * Float(globalI)))
            // Floor 0.5: the echo must stay above the segmenter's speech bar for the whole
            // fixture — a dip to silence would make the segmenter see silence, not echo.
            let envelope = 0.75 + 0.25 * sin(Float(globalI) * 2 * Float.pi * 3 / 16_000)
            globalI += 1
            return envelope * carrier
        }
        var clock = 0.0
        func advancePlayback() {
            let chunk = (0..<320).map { _ in echoSample() }
            reference.append(chunk)
            clock += 0.02
            reference.recordRenderPosition(PlaybackRenderAnchor(
                renderedFrames: Double(reference.consistentObservation().samples.count),
                sourceSampleRate: 16_000,
                hostTime: clock))
        }
        // The mic hears the answer at the route's delay PLUS an off-grid residue: 10.7 ms
        // past the 320-sample lattice in phase one; the shift in phase two moves it a further
        // 960 samples — outside the ±320 tracking neighborhood, inside the ±4800 window.
        func echoNow(offsetSamples: Int) -> [Float] {
            let cursor = reference.consistentObservation().samples.count
            return Array(reference.consistentObservation().samples[(cursor - offsetSamples - 320)..<cursor - offsetSamples])
        }
        func feedMic(_ frame: [Float]) {
            segmenter.process(frame, capturedAt: MonotonicTime(clock - 0.02))
        }
        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.05 : -0.05) }

        let gridLag = Int(0.15 * 16_000)
        // Prime the retained window, then echo at the OFF-GRID delay: refined subtraction
        // must hold it to ~nothing. Five frames.
        for _ in 0..<9 { advancePlayback() }
        for _ in 0..<5 {
            advancePlayback()
            feedMic(echoNow(offsetSamples: gridLag + 137))
            XCTAssertEqual(onsets, 0, "off-grid pure echo must not stop the answer")
        }
        // The route's delay SHIFTS by 960 samples mid-phrase: outside tracking, inside the
        // window. The full-window re-search must find it; echo alone still never fires.
        for _ in 0..<4 {
            advancePlayback()
            feedMic(echoNow(offsetSamples: gridLag + 137 + 960))
            XCTAssertEqual(onsets, 0, "echo at the shifted delay must not stop the answer")
        }
        // Near-end speech joins at the shifted delay: zero after two, one on the third.
        for _ in 0..<2 {
            advancePlayback()
            feedMic(zip(echoNow(offsetSamples: gridLag + 137 + 960), voice).map { $0 + $1 })
            XCTAssertEqual(onsets, 0, "the residual run is not complete yet")
        }
        advancePlayback()
        feedMic(zip(echoNow(offsetSamples: gridLag + 137 + 960), voice).map { $0 + $1 })
        XCTAssertEqual(onsets, 1, "speech joining at the shifted delay must stop the answer")
    }

    /// A WIDEBAND reference with the echo at a lag strictly between grid points.
    ///
    /// White-noise reference PCM has no autocorrelation: nothing except exact alignment
    /// subtracts anything, and a 16-sample LS grid can judge only noise wherever it lands. The
    /// search must therefore be seeded by correlation, not by a grid. Echo alone never fires;
    /// speech joining the echo-opened segment fires on the third mixed frame.
    func testWidebandEchoBetweenGridPointsNeverFiresUntilSpeechJoins() {
        let routeDelay: TimeInterval = 0.15
        let lag = (Int(routeDelay * PlaybackEchoReference.pipelineSampleRate) / 16) * 16 + 7
        var state: UInt32 = 0x5EED_1234
        func noise() -> Float {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: state)) / Float(Int32.max)
        }
        // Rendered while the capture runs: frames are appended one per capture frame (the
        // render anchor advances WITH the capture clock — never backwards), starting from an
        // empty reference so the fixture drives the real append path.
        let pcm: [Float] = (0..<(120 * 320)).map { _ in 0.12 * noise() }
        var clock: TimeInterval = 0
        let (segmenter, engine, reference) = gateEngine(referenceSamples: [], route: .external,
                                                        routeDelay: routeDelay)
        var played = 0
        func advancePlayback() {
            let end = min(played + 320, pcm.count)
            reference?.append(Array(pcm[played..<end]))
            played = end
            clock += 0.02
            // hostTime is in SECONDS (the engine compares it against the capture instant).
            reference?.recordRenderPosition(PlaybackRenderAnchor(
                renderedFrames: Double(played), sourceSampleRate: 16_000, hostTime: clock))
        }
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        func feed(_ frame: [Float]) {
            segmenter.process(frame, capturedAt: MonotonicTime(clock - 0.02))
        }
        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.05 : -0.05) }
        // Frame k's echo arrives at lag; the mic's first sample is frameIndex*320.
        func echoFrame(_ k: Int) -> [Float] {
            let start = k * 320 - lag
            return (0..<320).map { pcm[start + $0] }
        }
        // Pre-roll SILENCE (below the segmenter's energy bar, so no segment opens) while the
        // render position catches up: from k = 10 the mic's echo window lies fully inside the
        // rendered PCM, so judged frames always have their true echo in the reference.
        for k in 1..<10 {
            advancePlayback()
            feed([Float](repeating: 0.001, count: 320))
        }
        for k in 10..<14 {
            advancePlayback()
            feed(echoFrame(k))
            XCTAssertEqual(onsets, 0, "echo alone at an off-grid lag must never fire (frame \(k))")
        }
        for k in 14..<17 {
            advancePlayback()
            feed(zip(echoFrame(k), voice).map { $0 + $1 })
            if k < 16 {
                XCTAssertEqual(onsets, 0, "the residual run is not complete at mixed frame \(k)")
            }
        }
        XCTAssertEqual(onsets, 1, "speech joining wideband echo fires exactly once, on the third mixed frame")
    }

    /// THE PLATFORM ECHO CANCELLER ALREADY REMOVED THE ECHO (spec, round 7): the answer is
    /// playing — the reference is live — but nothing in it matches the mic at ANY lag. That
    /// is NO FIT, not unplaceable: the frame must be judged on its own energy (gain ≈ 0, so
    /// the residual is the mic itself), and the answer stops after three judged frames. RED
    /// on the parent commit: every candidate window came back unfittable, the gate called
    /// the frames unplaceable, broke the run each time, and the answer never stopped.
    func testFullyCancelledEchoWithNearEndSpeechStillStopsTheAnswer() {
        // The retained window is entirely silent — nothing to subtract at any lag. (The
        // pre-fix head blocked here; the energetic no-fit case, speech over a live audible
        // answer, was already judged normally because the search returns the best candidate.)
        let (segmenter, engine, _) = gateEngine(
            referenceSamples: [Float](repeating: 0, count: 16_000 / 2))
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        // Pure near-end speech, fitting the live reference at no lag.
        let voice = (0..<320).map { i -> Float in
            0.45 * sin(Float(i) * 0.21) + Float(i % 2 == 0 ? 0.15 : -0.15)
        }
        feed(segmenter, (0..<4).map { _ in voice })

        XCTAssertEqual(onsets, 1,
            "speech over an echo-cancelled answer is no fit, not unplaceable — the answer stops")
    }

    /// NOTHING PLAYING: no reference to subtract, so the onset fires immediately — the
    /// fail-open path (the sink's audible-output check makes it a no-op when nothing is
    /// audible).
    func testOnsetWithNoPlaybackReferenceFiresImmediately() {
        let (segmenter, engine, _) = gateEngine(referenceSamples: nil)
        var onsets = 0
        engine.onGenuineSpeechOnset = { _ in onsets += 1 }

        let voice = (0..<320).map { Float($0 % 2 == 0 ? 0.5 : -0.5) }
        feed(segmenter, (0..<2).map { _ in voice })

        XCTAssertEqual(onsets, 1, "no reference means no echo possible — fire at the onset")
    }

    /// r4366062986 disposition, DETERMINISTIC (reviewer 4a332d8d): the engine fires a test-only
    /// hook at the production-adjacent observation boundary — after the observation is taken,
    /// before the filter call. The control forces an append AND an anchor advance INSIDE that
    /// boundary. The filter must then receive the PRE-boundary observation: exactly 80000
    /// samples with offset exactly 80000. A split-read regression reads across the forced
    /// boundary — a fresh snapshot yields 80300 samples, a fresh offset 80300 — and fails on
    /// either member, with no timing involved. (CoW keeps the pre-boundary array intact; the
    /// earlier aliasing explanation was wrong — see the corrected production comment.)
    func test_processUtteranceFeedsTheFilterTheObservationItTook() async {
        let reference = PlaybackEchoReference(sampleRate: 16_000, retainedSeconds: 10.0)
        let capacity = 16_000 * 10
        let filter = RecordingFilter()
        let engine = VoiceAsrEngine(
            capture: ParkedCapture(),
            segmenter: NativeVadSegmenter(threshold: 0.020),
            backend: IdleBackend(),
            signalFilter: filter,
            wakeWordDetector: QuietWake(),
            gracePeriodSignal: GracePeriodSignal())
        // Route FIRST: a route transition retires the reference to its acoustic tail, so the
        // data appended below must land AFTER the route is settled.
        engine.setEchoFilterRoute(.builtInSpeaker)
        engine.setEchoReference(reference)
        reference.append([Float](repeating: 0.1, count: capacity / 2))
        reference.recordRenderPosition(PlaybackRenderAnchor(
            renderedFrames: Double(capacity / 2), sourceSampleRate: 16_000, hostTime: 0))

        let expectedCount = capacity / 2
        engine.echoObservationTakenForTesting = {
            // The forced boundary change: an append and its anchor advance, landing AFTER the
            // engine's observation and BEFORE the filter call.
            reference.append([Float](repeating: 0.2, count: 300))
            reference.recordRenderPosition(PlaybackRenderAnchor(
                renderedFrames: Double(expectedCount + 300), sourceSampleRate: 16_000,
                hostTime: 0))
        }

        let utterance = [Float](repeating: 0.05, count: 160)
        await engine.processUtterance(utterance, capturedAt: 0)

        XCTAssertEqual(filter.recordedObservations.count, 1, "premise: the filter ran once")
        let seen = filter.recordedObservations[0]
        XCTAssertEqual(seen.reference.count, expectedCount,
                       "the filter must receive the PRE-boundary observation (\(expectedCount) "
                           + "samples); a fresh post-boundary snapshot has \(expectedCount + 300)")
        XCTAssertEqual(seen.segmentEndOffset, expectedCount,
                       "the filter's offset must be the PRE-boundary observation's; a fresh "
                           + "post-boundary read is \(expectedCount + 300)")
        XCTAssertEqual(seen.reference, [Float](repeating: 0.1, count: expectedCount),
                       "the filter's window must be the observation's content")
    }

    /// THE HOOK CLOSURE RACE (r4357901105): `finishTurn()` must run the close hook EXACTLY ONCE
    /// even when two turn-end paths race — the hook is taken-and-cleared under `bindingLock`, so
    /// only one caller wins the non-nil swap. The old pattern (run, then nil, unsynchronized)
    /// closed the lifetime twice under this arrangement.
    func test_concurrentFinishTurnsCloseTheLifetimeExactlyOnce() {
        let socket = AppOperationResultSocket(requestId: "req-finish-race")
        // The hook bodies take a moment, so on the OLD unsynchronized pattern (run-then-nil)
        // both racing callers observe the hook non-nil before either clears it — the double run
        // is the defect, made wide enough to be caught.
        let closes = Counter()
        socket.closeHook = { Thread.sleep(forTimeInterval: 0.02); _ = closes.bump() }
        let claims = Counter()
        socket.claimHook = { Thread.sleep(forTimeInterval: 0.02); _ = claims.bump() }

        // All four turn-end paths arrive together and are RELEASED together, so on the old
        // unsynchronized pattern multiple callers could observe the hook non-nil.
        let ready = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        var threads: [Thread] = []
        let bodies: [() -> Void] = [{ socket.finishTurn() }, { socket.finishTurn() },
                                    { socket.claimConsumerOwnership() },
                                    { socket.claimConsumerOwnership() }]
        for body in bodies {
            let thread = Thread { [body] in
                ready.signal()
                go.wait()
                body()
            }
            threads.append(thread)
            thread.start()
        }
        for _ in threads { XCTAssertEqual(ready.wait(timeout: .now() + 5), .success, "premise") }
        go.signal(); go.signal(); go.signal(); go.signal()
        // Deterministic join: all four threads must finish before the assertions read.
        for t in threads { t.join() }
        XCTAssertEqual(closes.load(), 1, "the close hook must run exactly once across racing turn ends")
        XCTAssertEqual(claims.load(), 1, "the claim hook must run exactly once across racing consumers")
        XCTAssertTrue(socket.isTurnFinished, "the turn reads finished after its close hook was taken")
    }
}

/// Stand-ins so the offset-arithmetic seam can run without audio or network.
private final class ParkedCapture: NativeAudioCapture { }
private final class IdleBackend: AsrBackend {
    var requiredModel: ModelSpec { ModelSpec(id: "test", files: [], targetDir: "/tmp/test") }
    var capabilities: AsrCapabilities {
        AsrCapabilities(canTranslateToEnglish: false)
    }
    func ensureReady() async -> Result<Void, Error> { .success(()) }
    func release() {}
    func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
        AsrResult(text: "test", detectedLanguage: "en")
    }
}
/// Recording SignalFilter stand-in: never decides bleed; just reports what it was handed.
private final class RecordingFilter: SignalFilter {
    struct Observed { let reference: [Float]; let segmentEndOffset: Int }
    private var observedReferences: [Observed] = []
    private let lock = NSLock()
    override func isPlaybackBleed(mic: [Float], reference: [Float], segmentEndOffset: Int) -> Bool {
        lock.lock()
        observedReferences.append(Observed(reference: reference, segmentEndOffset: segmentEndOffset))
        lock.unlock()
        return false
    }
    var recordedObservations: [Observed] {
        lock.lock(); defer { lock.unlock() }; return observedReferences
    }
}

private final class QuietWake: WakeWordDetectorProtocol {
    func release() {}
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .notDetected(confidence: 0)
    }
}

/// Minimal primitives so the controls need no framework beyond XCTest.
private final class Counter {
    private let lock = NSLock()
    private var value = 0
    func load() -> Int { lock.lock(); defer { lock.unlock() }; return value }
    @discardableResult
    func bump() -> Int { bump(by: 1) }
    func bump(by delta: Int) -> Int { lock.lock(); value += delta; lock.unlock(); return value }
}

private extension Thread {
    /// Bounded join for a thread whose body is known to terminate.
    func join(timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !isFinished && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
    }
}

/// Minimal atomic flag so the controls need no framework beyond XCTest.
private final class AtomicFlag {
    private let lock = NSLock()
    private var value = false
    func load() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    func store(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
}
