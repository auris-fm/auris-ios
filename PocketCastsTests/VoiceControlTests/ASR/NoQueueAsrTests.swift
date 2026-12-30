import XCTest
@testable import PocketCastsUtils
@testable import podcasts

/// No-queue: an utterance that ends while another one's recognition is in flight
/// never starts ASR and is never processed later. Every utterance here is
/// emitted through the engine's PRODUCTION emission closure — the segmenter's
/// `onUtterance`, installed by `installCaptureCallbacksForTesting` — so the
/// boundary and busy-drop cases see exactly what a second spoken utterance sees
/// on device, including the Task spawn and the session-staleness guards.
final class NoQueueAsrTests: XCTestCase {

    /// Transcription suspends until the test releases it, so the first utterance's
    /// recognition is genuinely in flight when the second one arrives. Records
    /// exactly what each `transcribe` call received, so a build that prepends
    /// another utterance's audio is caught.
    private final class GatedAsrBackend: AsrBackend {
        let result: AsrResult
        private let lock = NSLock()
        /// Calls with a ticket above `openCount` park until enough gates open.
        private var openCount = 0
        private var waiters: [(ticket: Int, c: CheckedContinuation<Void, Never>)] = []
        private(set) var transcribeCalls = 0
        private(set) var receivedSampleCounts: [Int] = []

        init(result: AsrResult) { self.result = result }

        var requiredModel: ModelSpec { ModelSpec(id: "gated", files: [], targetDir: "gated") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func release() {}

        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            lock.lock()
            transcribeCalls += 1
            let ticket = transcribeCalls
            receivedSampleCounts.append(samples.count)
            if openCount >= ticket {
                lock.unlock()
                return result
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                self.waiters.append((ticket, c))
                self.lock.unlock()
            }
            return result
        }

        /// Opens ONE gate: the next parked (or future) transcription proceeds.
        func releaseNext() {
            lock.lock()
            openCount += 1
            let pending = waiters.filter { $0.ticket <= openCount }
            waiters.removeAll { $0.ticket <= openCount }
            lock.unlock()
            pending.forEach { $0.c.resume() }
        }

        /// Opens every gate, now and forever.
        func releaseAll() {
            lock.lock()
            openCount = .max
            let pending = waiters
            waiters = []
            lock.unlock()
            pending.forEach { $0.c.resume() }
        }
    }

    private func makeEngine(backend: AsrBackend, wake: WakeWordDetectorProtocol, segmenter: NativeVadSegmenter,
                            clock: MonotonicClock = SystemMonotonicClock()) -> VoiceAsrEngine {
        let grace = GracePeriodSignal()
        grace.onCommandRecognized()
        let engine = VoiceAsrEngine(
            capture: NativeAudioCapture(),
            segmenter: segmenter,
            backend: backend,
            signalFilter: SignalFilter(),
            wakeWordDetector: wake,
            gracePeriodSignal: grace,
            clock: clock,
            translationStage: nil
        )
        engine.listeningMode = .continuous
        return engine
    }

    /// Installs the engine's production capture callbacks and returns the
    /// emitter: the exact closure the segmenter calls when a segment ends.
    private func installProductionEmitter(engine: VoiceAsrEngine, segmenter: NativeVadSegmenter) -> ([Float]) -> Void {
        engine.installCaptureCallbacksForTesting()
        return { samples in
            segmenter.onUtterance?(samples, nil, nil, nil, 0)
        }
    }

    private func waitUntil(_ deadline: Date, _ condition: () -> Bool) -> Bool {
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func append(_ event: String) { lock.lock(); events.append(event); lock.unlock() }
        var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return events }
    }

    /// Observes the lines this test logs, by reading the rotating log file from the
    /// offset the test started at: the file is what every `FileLog` line reaches, and
    /// the offset isolates the test from lines earlier runs left there. Each read
    /// forces the logger's buffer to flush first.
    private final class LoggedLines {
        private let startOffset: Int

        init() {
            startOffset = Self.currentSize()
        }

        private static func currentSize() -> Int {
            (try? FileManager.default.attributesOfItem(atPath: LogFilePaths.mainLogFilePath)[.size] as? Int) ?? 0
        }

        /// Blocking flush through the completion API (the async variant needs an
        /// async context, which these assertions lack).
        private static func flush() {
            let done = LockedBox<Bool>(false)
            FileLog.shared.loadLogFileAsString { _ in done.set(true) }
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !done.value {
                usleep(20_000)
            }
        }

        private func newLines() -> String {
            Self.flush()
            guard let data = FileManager.default.contents(atPath: LogFilePaths.mainLogFilePath) else { return "" }
            let start = min(startOffset, data.count)
            return String(decoding: data.dropFirst(start), as: UTF8.self)
        }

        func tail(_ n: Int = 40) -> String {
            let lines = newLines().split(separator: "\n", omittingEmptySubsequences: false)
            return lines.suffix(n).joined(separator: " | ")
        }
        func contains(_ needle: String) -> Bool {
            newLines().contains(needle)
        }

        private final class LockedBox<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: Value
            init(_ initial: Value) { stored = initial }
            var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
            func set(_ v: Value) { lock.lock(); stored = v; lock.unlock() }
        }
    }
    /// BOUNDARY BUSY-DROP: the second utterance ends while the first is still in
    /// recognition. It is dropped — never transcribed, never routed — and because
    /// it is wake-positive it renders exactly one ERROR, AFTER the WAKE_WORD cue
    /// its own segment already played. The drop is logged. When the gate opens,
    /// a THIRD utterance is processed normally and carries none of the second's
    /// audio.
    func test_secondUtterance_whileRecognitionInFlight_droppedWithError() async throws {
        let log = LoggedLines()
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let events = EventLog()
        engine.onWakeWordDetected = { events.append("wake") }
        let lock = NSLock()
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in
            // The production chain calls this on the router's terminal result;
            // this fake returns immediately, so routing "returns" here — BEFORE
            // the route is recorded, so an observed route implies the slot is
            // already free.
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }
        engine.onUnroutable = {
            events.append("error")
            lock.lock(); unroutable += 1; lock.unlock()
        }

        emit([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be in recognition before the second arrives"
        )

        // Ends while recognition is in flight.
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) { events.snapshot.contains("error") },
            "the wake-positive drop must render exactly one ERROR"
        )
        // Both segments fire their WAKE_WORD (the cue plays during the segment);
        // only the DROPPED one is followed by an ERROR, and only one.
        XCTAssertEqual(Array(events.snapshot.prefix(3)), ["wake", "wake", "error"], "WAKE_WORD fires before the one ERROR")
        XCTAssertTrue(log.contains("recognition busy"), "the drop must leave a log entry")

        // The gate opens; a third utterance is processed normally, carrying none
        // of the second's audio.
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed.count == 1
            },
            "the first utterance must complete routing"
        )
        emit([Float](repeating: 0.03, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed.count == 2
            },
            "the first and third utterances must both route"
        )
        backend.releaseAll()

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(unroutable, 1, "exactly one ERROR for the dropped wake-positive capture")
        XCTAssertEqual(backend.transcribeCalls, 2, "the second utterance must never start ASR")
        XCTAssertEqual(backend.receivedSampleCounts, [1600, 1600], "each recognition sees exactly its own audio")
        XCTAssertEqual(routed, ["pause", "pause"])
    }

    /// BARGE-IN BUSY-DROP: a wake-negative follow-up (grace active) that ends
    /// while recognition is in flight is dropped SILENTLY — nothing was asked,
    /// so no ERROR.
    func test_wakeNegativeUtterance_whileRecognitionInFlight_droppedSilently() async throws {
        let log = LoggedLines()
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: ContinuousWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let lock = NSLock()
        var routed: [String] = []
        var unroutable = 0
        // The routing TERMINAL is held until the test releases it. `onRoutingInput` runs only
        // after recognition completes, so releasing there — as the original fake did — frees the
        // slot as a side effect of a callback the test cannot time, which is what made this case
        // a race: the second utterance is emitted asynchronously and the first could finish first.
        var heldUtteranceId: String?
        engine.onRoutingInput = { input in
            lock.lock()
            routed.append(input.routerTranscript)
            heldUtteranceId = input.utteranceId
            lock.unlock()
            return true
        }
        engine.onUnroutable = { lock.lock(); unroutable += 1; lock.unlock() }

        emit([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be in recognition before the second arrives"
        )

        // The follow-up arrives WHILE the first utterance is still in recognition. Nothing here
        // releases the slot, so its drop below is decided under the premise the test names.
        emit([Float](repeating: 0.02, count: 1600))
        // Let recognition finish so the first utterance reaches routing and parks on its held
        // terminal; the slot stays claimed until this test releases it.
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }
                return heldUtteranceId != nil
            },
            "the first utterance must reach routing while its terminal is held"
        )
        // The drop's ORDER, not just its outcome, is what this control is about: the follow-up
        // must have reached its slot check and been dropped BEFORE the first utterance's terminal
        // frees the slot. The engine logs that drop, so the test waits for the line and the
        // release below cannot overtake it.
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) { log.contains("drop (recognition busy, no wake)") },
            "the follow-up must be dropped while the slot is still claimed"
        )
        lock.lock(); let terminal = heldUtteranceId; lock.unlock()
        // Now let the first utterance's routing return, as the router would.
        if let terminal { engine.recognitionRoutingReturned(utteranceId: terminal) }
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must complete routing"
        )
        await Task.yield()

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(unroutable, 0, "a wake-negative drop is silent — nothing was asked")
        XCTAssertEqual(backend.transcribeCalls, 1, "the follow-up must never start ASR")
        XCTAssertEqual(routed, ["pause"], "only the first utterance reaches the router")
    }

    /// STOP DURING RECOGNITION: the slot is released (the next session's first
    /// utterance reaches ASR), the stopped utterance renders NO intent and NO
    /// ERROR, and a routing result arriving after the stop frees nothing in the
    /// new session — the release belongs to the session that claimed it.
    func test_stopDuringRecognition_releasesSlot_andFencesTheResult() async {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let lock = NSLock()
        var routed: [String] = []
        var unroutable = 0
        engine.onRoutingInput = { [weak engine] input in
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }
        engine.onUnroutable = { lock.lock(); unroutable += 1; lock.unlock() }

        emit([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be in recognition before the stop"
        )

        // The engine stops mid-recognition: the slot frees, the result is fenced.
        engine.stop(keepSession: false)
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return backend.transcribeCalls >= 1 && backend.receivedSampleCounts.count == 1
            },
            "the first utterance's transcription must complete"
        )
        // Give the fenced result every chance to (wrongly) route.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        // The first utterance of the NEXT session reaches ASR normally.
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the next session's first utterance must reach ASR and route"
        )

        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(unroutable, 0, "no ERROR after a stop — neither for the stopped capture nor the new one")
        XCTAssertEqual(backend.transcribeCalls, 2, "the stopped capture ran ASR but never blocked the next session")
        XCTAssertEqual(routed, ["pause"], "only the next session's utterance routes")
    }

    /// The release is keyed to the utterance's identity: a STALE routing result
    /// (a task from before a stop, or a dialog continuation's exit) must not free
    /// the LIVE slot. The stale result lands while the next utterance holds the
    /// slot; only its own result frees it.
    func test_routingReturn_isKeyedToUtteranceIdentity() async {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let lock = NSLock()
        var routed: [String] = []
        // The SECOND handover parks INSIDE the routing handover: the slot is held and the
        // keyed-release handler is ARMED — exactly the window a stale chain terminal can hit.
        let parkedInHandover = DispatchSemaphore(value: 0)
        let releaseHandover = DispatchSemaphore(value: 0)
        engine.onRoutingInput = { [weak engine] input in
            if routed.count >= 1 {
                parkedInHandover.signal()
                releaseHandover.wait()
            }
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }

        // u1 routes and releases its own slot normally.
        emit([Float](repeating: 0.01, count: 1600))
        backend.releaseNext()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "premise: u1 routed"
        )

        // u2 is parked INSIDE the routing handover (slot held, handler armed) when a STALE
        // routing result — an id from a task that predates this session — lands. The identity
        // check must ignore it: freeing the live slot here would let u3 transcribe while u2's
        // routing is still in flight.
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) { backend.transcribeCalls == 2 },
            "premise: u2 is mid-recognition"
        )
        backend.releaseNext()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) { parkedInHandover.wait(timeout: .now()) == .success },
            "premise: u2 is parked inside the handover"
        )
        engine.recognitionRoutingReturned(utteranceId: "stale-from-a-previous-session")

        emit([Float](repeating: 0.03, count: 1600))
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(backend.transcribeCalls, 2, "a stale routing return must not free the live slot: u3 must busy-drop")
        lock.lock(); let routedAfterStale = routed; lock.unlock()
        XCTAssertEqual(routedAfterStale.count, 1, "u3 must not have routed")

        // u2's own result releases the slot; the next utterance proceeds normally.
        releaseHandover.signal()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause", "pause"]
            },
            "premise: u2 routed once its handover resumed"
        )
        emit([Float](repeating: 0.04, count: 1600))
        backend.releaseNext()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) { backend.transcribeCalls == 3 },
            "the slot is free after u2's live result released it (u1, u2, u4 transcribed; u3 was dropped)"
        )
    }

    /// The slot release is a COMPARE-AND-CLEAR against its owner: a stale utterance's exit
    /// must not free the slot a NEW utterance has since claimed. The stale exit is the REAL
    /// deferred release of an earlier `processUtterance` task, parked after it claimed, then
    /// evicted by a stop; the successor claims the slot itself.
    func test_staleUtteranceExit_doesNotFreeTheSuccessorSlot() async {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let lock = NSLock()
        var routed: [String] = []
        // The successor's handover parks: its slot is held and the keyed-release handler is
        // armed when the stale utterance's deferred exit lands.
        let successorHandover = DispatchSemaphore(value: 0)
        let successorResume = DispatchSemaphore(value: 0)
        engine.onRoutingInput = { [weak engine] input in
            successorHandover.signal()
            successorResume.wait()
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }

        // u1 is parked mid-recognition when the engine stops: the slot frees NOW, and u1's
        // result will come back fenced by its claimed session.
        emit([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "premise: u1 is in recognition"
        )
        engine.stop(keepSession: false)

        // The restarted capture re-registers its callbacks with the new session; u2 is the
        // first utterance of that session and claims the slot.
        engine.installCaptureCallbacksForTesting()
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 2 },
            "premise: u2 is mid-recognition"
        )
        // Open BOTH gates: ticket 1 is u1, whose fenced result returns and unwinds its body —
        // the STALE EXIT — while u2 owns the slot; ticket 2 is u2, which then parks inside its
        // handover. The serial routing chain delivers u2's handover only after u1 has unwound,
        // so the stale release has already fired by the time u2 parks.
        backend.releaseNext()
        backend.releaseNext()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { successorHandover.wait(timeout: .now()) == .success },
            "premise: u2 is parked inside its handover"
        )
        try? await Task.sleep(nanoseconds: 200_000_000)

        // u3 must busy-drop: the slot is still u2's.
        emit([Float](repeating: 0.03, count: 1600))
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(backend.transcribeCalls, 2, "a stale exit must not free the successor's slot: u3 must busy-drop")
        lock.lock(); let routedSoFar = routed; lock.unlock()
        XCTAssertEqual(routedSoFar.count, 0, "u3 must not have routed")

        // u2's own routing return releases the slot; it routes and the next utterance proceeds.
        successorResume.signal()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(3)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "premise: u2 routed once its handover resumed"
        )
        emit([Float](repeating: 0.04, count: 1600))
        backend.releaseNext()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(3)) { backend.transcribeCalls == 3 },
            "the slot frees once its OWN owner released it (u1, u2, u4 transcribed; u3 was dropped)"
        )
    }

    /// BOUNDARY: an utterance that ends just AFTER the first's routing returns is
    /// transcribed and routed normally — the busy window ends at the router's
    /// result, and a build with a fixed cooldown after recognition would fail
    /// here.
    func test_boundary_utteranceAfterRoutingReturns_reachesAsr() async {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter)
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)

        let lock = NSLock()
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in
            // The production chain calls this on the router's terminal result;
            // this fake returns immediately, so routing "returns" here — BEFORE
            // the route is recorded, so an observed route implies the slot is
            // already free.
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }

        emit([Float](repeating: 0.01, count: 1600))
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must have handed off to routing and returned"
        )

        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(2)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause", "pause"]
            },
            "the boundary utterance must reach ASR and the router"
        )
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(backend.transcribeCalls, 2)
    }
    /// A clock whose readings strictly advance: durations stay positive, and
    /// each utterance's timing carries its own marks' values.
    private final class AdvancingClock: MonotonicClock, @unchecked Sendable {
        private let lock = NSLock()
        private var t: CFTimeInterval = 0
        func now() -> CFTimeInterval {
            lock.lock(); defer { lock.unlock() }
            t += 0.001
            return t
        }
    }

    /// ORDER-DRIVEN, red on main every run: on main the engine's ONE
    /// `RecognitionStageTimer` is never reset and `build` needs exactly 4
    /// marks, so stage timing emitted at most once per engine lifetime — the
    /// first utterance emitted, every later one built nil. With the fix each
    /// utterance owns its timer, so BOTH sequential utterances emit a timing.
    func test_twoSequentialUtterances_eachEmitsItsOwnStageTiming() async throws {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter, clock: AdvancingClock())
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)
        let box = LockedStageTimings()
        engine.onStageTiming = { box.append($0) }
        let log = LoggedLines()
        // Routing consumes the input and returns the slot, as the service's chain
        // does; wait on the route so utterance 2 is never a busy drop.
        let lock = NSLock()
        var routed: [String] = []
        engine.onRoutingInput = { [weak engine] input in
            engine?.recognitionRoutingReturned(utteranceId: input.utteranceId)
            lock.lock(); routed.append(input.routerTranscript); lock.unlock()
            return true
        }

        emit([Float](repeating: 0.01, count: 1600))
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { box.snapshot().count == 1 },
            "the first utterance must emit its own stage timing; log tail: \(log.tail())")
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) {
                lock.lock(); defer { lock.unlock() }; return routed == ["pause"]
            },
            "the first utterance must finish routing and release the recognition slot before the second is emitted")
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { box.snapshot().count == 2 },
            "the SECOND utterance must emit its own timing too — on main the shared timer never resets, so only the first ever emits")
        let timings = box.snapshot()
        XCTAssertEqual(timings[0].wakeResult, "detected")
        XCTAssertEqual(timings[1].wakeResult, "detected")
        XCTAssertGreaterThan(timings[1].segmentToAsrResultMs, 0, "the second timing carries the second utterance's own marks")
        engine.stop(keepSession: false)
    }

    /// ORDER-DRIVEN, red on main every run: the first utterance is held in
    /// ASR while a second is admitted and dropped for a busy slot. The drop
    /// still marks segment+wake on the SHARED timer (6 marks by the time the
    /// first reaches its build), so on main the first emits NOTHING. With the
    /// fix the first's timer holds only its own four marks and its timing
    /// comes out from its own four marks.
    func test_stageTiming_survivesADropThatMarkedTheSharedTimer() async throws {
        let backend = GatedAsrBackend(result: AsrResult(text: "pause", detectedLanguage: "en"))
        defer { backend.releaseAll() }
        let segmenter = NativeVadSegmenter()
        let engine = makeEngine(backend: backend, wake: DetectingWakeStub(), segmenter: segmenter, clock: AdvancingClock())
        let emit = installProductionEmitter(engine: engine, segmenter: segmenter)
        let box = LockedStageTimings()
        engine.onStageTiming = { box.append($0) }
        let dropLock = NSLock()
        var dropped = 0
        engine.onUnroutable = {
            dropLock.lock(); dropped += 1; dropLock.unlock()
        }

        emit([Float](repeating: 0.01, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { backend.transcribeCalls == 1 },
            "the first utterance must be parked inside ASR")
        emit([Float](repeating: 0.02, count: 1600))
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) {
                dropLock.lock(); defer { dropLock.unlock() }
                return dropped == 1 && backend.transcribeCalls == 1 && box.snapshot().isEmpty
            },
            "the second utterance must be dropped (busy slot) while the first is in ASR, with no timing emitted yet")
        backend.releaseAll()
        XCTAssertTrue(
            waitUntil(Date().addingTimeInterval(5)) { box.snapshot().count == 1 },
            "the FIRST utterance's timing must survive the second's drop — on main the dropped marks poisoned the shared array (6 marks → nil)")
        let timing = box.snapshot().first
        XCTAssertEqual(timing?.wakeResult, "detected", "the timing is the first utterance's, not a blend")
        XCTAssertGreaterThan(timing?.segmentToAsrResultMs ?? -1, 0)
        engine.stop(keepSession: false)
    }
}

/// Thread-safe collector for stage timings in engine tests.
private final class LockedStageTimings: @unchecked Sendable {
    private let lock = NSLock()
    private var timings: [PipelineStageTiming] = []
    func append(_ timing: PipelineStageTiming) {
        lock.lock(); timings.append(timing); lock.unlock()
    }
    func snapshot() -> [PipelineStageTiming] {
        lock.lock(); defer { lock.unlock() }
        return timings
    }
}

private final class DetectingWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .detected(confidence: 0.9, completionSample: 250 * 16)
    }
    func release() {}
}

private final class ContinuousWakeStub: WakeWordDetectorProtocol {
    func detect(samples: [Float], sampleRate: Int) -> WakeWordResult {
        .notDetected(confidence: 0.1)
    }
    func release() {}
}
