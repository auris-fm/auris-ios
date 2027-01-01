import AVFoundation
import os
import XCTest
@testable import PocketCastsUtils
@testable import podcasts

/// SERVICE-LEVEL INTERRUPTION BRIDGE CONTROL
/// (`docs/specs/cloud-assistant.md` → Interruption at pinned `9e309cc1`; spec 4162e87f/bdebbe2f;
/// reviewer ff00457c/cf5017be).
///
/// WHY THIS EXISTS. `InterruptionOrderingControl` drives `CloudRouteSink` DIRECTLY. That proves the
/// sink's own ordering but NOT the bridge from "the acknowledgement released the follow-up" to "the
/// service submitted it": the sink control never executes `VoiceControlService`'s call sites. Both
/// @spec and @reviewer require this control separately, and it already earned its keep — the sink
/// controls could not see that `submitRetainedFollowUpIfAny` was wired into only one of three
/// `executor.execute` paths.
///
/// WHAT MAKES IT DETERMINISTIC. The service runs routing inputs through a SERIAL CHAIN
/// (`enqueueRoutingInput` → `transcriptSerialTask`) and reports `onInputTerminal` for every turn.
/// So:
///   - turn 1 is parked in its OWN receive, which keeps it in flight;
///   - turn 2 is enqueued behind it and cannot race it;
///   - the test delivers turn 1's terminal deliberately, then awaits the terminal signal.
/// No polls decide correctness; the bounded waits only bound FAILURE.
///
/// EVERY CASE ASSERTS THE BRIDGE WAS REACHED. An earlier version of this file passed five times
/// while the bridge never ran at all (gate never listening; then both turns ran to completion; then
/// the park woke only on retirement and the prior turn ended in a REFUSAL; then the park swallowed
/// the terminal; then the interrupt stopped firing). The premises below are hard failures, never
/// skips, so "zero submissions" cannot be satisfied by never reaching the service.
@MainActor
final class ServiceInterruptionBridgeControl: XCTestCase {
    /// Touched from the client factory (`@Sendable`, not main-isolated), so a lock-guarded box.
    private final class SocketRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var sockets: [StubWebSocketTask] = []
        private var built = 0
        func record(_ task: StubWebSocketTask) -> Int {
            lock.lock(); defer { lock.unlock() }
            sockets.append(task)
            built += 1
            return built
        }
        var all: [StubWebSocketTask] {
            lock.lock(); defer { lock.unlock() }
            return sockets
        }
    }

    private let recorder = SocketRecorder()
    /// Releases the FIRST turn's parked receive exactly once, delivering its real terminal.
    ///
    /// Recreated per test: a shared latch was RELEASED by the previous case's `tearDown`, so the
    /// next case's park was already open and its "still in flight" premise was really "already
    /// settled" — the acknowledgement fired before the test released anything.
    private var firstTurnLatch = HoldLatch()
    /// The ASR engine the assembly built. `onRoutingInput` is the service's REAL admission entry —
    /// the seam a capture actually crosses — so the control drives turns through it.
    private var asr: VoiceAsrEngine?
    private var defaultsSuite: String!
    /// Terminal signals recorded from the assembly's `@Sendable` hook, so a lock-guarded box.
    private final class TerminalRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(id: String, outcome: VoiceControlService.InputTerminalOutcome)] = []
        func record(_ id: String, _ outcome: VoiceControlService.InputTerminalOutcome) {
            lock.lock(); entries.append((id, outcome)); lock.unlock()
        }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return entries.map(\.id) }
        /// HOW EACH LINK ENDED, per utterance. Two tasks can carry the same utterance id (the
        /// queued link and the bridge's recursive dispatch), so a count of ids alone cannot say
        /// whether both settled — the dispositions can.
        func outcomes(for id: String) -> [VoiceControlService.InputTerminalOutcome] {
            lock.lock(); defer { lock.unlock() }
            return entries.filter { $0.id == id }.map(\.outcome)
        }
        func contains(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return entries.contains { $0.id == id } }
    }

    private let terminals = TerminalRecorder()
    /// Bridge takes, recorded by the service via `onFollowUpTakenForTesting`.
    private let bridgeTakes = TerminalRecorder()
    /// Dispatch ownership decisions, recorded by the executor: "utterance:owner|duplicate".
    private let dispatches = TerminalRecorder()
    /// Records that the bridge actually ran, with the utterance it carried.
    private let bridgeEntries = TerminalRecorder()

    override func setUp() {
        super.setUp()
        // The signed-out predicate is read LIVE at route time, so the account is
        // installed for the whole test and removed in tearDown — an install around
        // a single call ends before the turn's async hop and the route reads a
        // signed-out host.
        installHostAccount(for: self)
        VoiceControlTestObservers.dispatchOwnership = { [dispatches] value in dispatches.record(value, .routed) }
        VoiceControlTestObservers.followUpTaken = { [bridgeTakes] value in bridgeTakes.record(value, .routed) }
        firstTurnLatch = HoldLatch()
        defaultsSuite = "bridge_\(UUID().uuidString)"
        UserDefaults(suiteName: defaultsSuite)!
            .set("https://cloud.test", forKey: CloudConfig.baseURLKey)
    }

    /// Every service started by this class, stopped in teardown. The real `AVAudioSession` is one
    /// process-wide object, so a leaked `VoiceControlService` keeps its route monitor subscribed
    /// and keeps reacting to later route notifications — measured as an `isolated -> noMic`
    /// oscillation inside a LATER test's premise, which is how `testBargeInReachesTheWire…`
    /// failed only in full-suite runs.
    private static var startedServices: [VoiceControlService] = []

    override func tearDown() {
        for service in Self.startedServices { service.stop() }
        Self.startedServices.removeAll()
        VoiceControlTestObservers.dispatchOwnership = nil
        VoiceControlTestObservers.followUpTaken = nil
        // UNCONDITIONAL RELEASE: a case that fails mid-way must not leave a turn parked forever
        // and wedge later cases in this file.
        firstTurnLatch.release()
        CloudRouteTestURLProtocol.reset()
        UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
        super.tearDown()
    }

    // MARK: - Fixtures

    private var doneFixture: String {
        """
        event: done
        data: {"usage":{"input_tokens":1,"output_tokens":1}}

        """
    }

    private var refusalFixture: String {
        """
        event: error
        data: {"code":"invalid_request","message":"interrupt does not reference the active turn"}

        """
    }

    /// A confirmed external route keeps these dispatch controls independent of acquisition retries.
    private func gatedSession() -> FakeAudioSessionControlling {
        let session = FakeAudioSessionControlling()
        session.outputs = [AudioPort(portType: .bluetoothA2DP, uid: "bridge-bt-out")]
        session.inputs = [AudioPort(portType: .bluetoothHFP, uid: "bridge-bt-mic")]
        session.available = session.inputs
        session.availableAfterConfigure = [AudioPort(portType: .bluetoothHFP, uid: "bridge-bt-mic")]
        session.selectionTakesEffect = true
        return session
    }

    private func permissiveMonitor() -> LiveConditionMonitor {
        let monitor = LiveConditionMonitor(gracePeriodSignal: GracePeriodSignal())
        monitor.conflicts = GateConflicts(
            notOnCall: .allowed, notCasting: .allowed,
            batteryOk: .allowed, otherAppPlaying: .allowed
        )
        return monitor
    }

    /// The NEXT turn's transport payloads (nil = no audio), consumed by the client factory so
    /// one service can play an audible turn and later silent turns.
    private var nextTurnAudio: [Data]?
    /// The inference the last build created, so a test can switch classification between turns.
    private var bridgeInference: FakeLfmInference?
    /// A player a build should inject (the LOCAL-COMMAND control passes one).
    private var pendingAudioPlayer: CloudAudioPlayer?
    private var pendingFeedbackRenderer: AudioFeedbackRenderer?

    /// Offline playback sink: the class observes the injected audio player and the wire, not
    /// host playback, and the real PlaybackManagerSink reaches the network (artwork) on its
    /// own paths.
    private struct UnusedPlaybackSink: VoicePlaybackSink {
        var isPlaying: Bool { false }
        var currentTime: TimeInterval = 0
        func pause() -> VoiceResponse { .silent }
        func resume() -> VoiceResponse { .silent }
        func seekRelative(deltaSeconds: Int?, direction: SeekDirection) -> VoiceResponse { .silent }
        func seekTo(positionSeconds: Int) -> VoiceResponse { .silent }
        func seekTo(positionSeconds: Int, episodeDurationSeconds: Int) -> VoiceResponse { .silent }
        func nextEpisode() -> VoiceResponse { .silent }
        func pauseWithFact() -> (response: VoiceResponse, fact: SinkActionFact?) { (.silent, nil) }
        func nextEpisodeWithFact() -> (response: VoiceResponse, fact: SinkActionFact?) { (.silent, nil) }
    }

    /// A build-specific ASR backend (default: the silent FakeAsrBackend). Tests that drive the
    /// ENGINE's production recognition path (busy window, barge-in reachability) need a backend
    /// that returns a routable transcript.
    private var pendingAsrBackend: AsrBackend?
    /// A build-specific executor decorator (default: none). Tests that must park INSIDE
    /// execution — a slow cloud dial, a long local action — supply one.
    private var pendingExecutorDecorator: ((any VoiceIntentExecuting) -> any VoiceIntentExecuting)?

    private func buildService(fixture: @escaping () -> String) -> VoiceControlService? {
        let inference = FakeLfmInference()
        bridgeInference = inference
        inference.classifyLabel = "cloud_route:"
        let modelManager = ModelManager(
            storageDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("lfm_bridge_\(UUID().uuidString)")
        )
        seedLfmAssetsForTestingForPositive(manager: modelManager)

        let built = VoiceControlAssembly().buildVoiceControlService(
            ttsEngine: StubTtsEngine(),
            audioSession: gatedSession(),
            conditionMonitor: permissiveMonitor(),
            capture: FakeAudioCapture(),
            inference: inference,
            modelManager: modelManager,
            clientFactory: { [recorder, firstTurnLatch, firstTurnReceivePark] in
                let built = CloudRouteClient.stubbed(
                    baseURL: "https://cloud.test",
                    fixture: fixture(),
                    audioPayloads: self.nextTurnAudio ?? [],
                    prepareTask: { task in
                        let index = recorder.record(task)
                        // ONE-SHOT on the FIRST turn only: park its first receive so the turn is
                        // genuinely IN FLIGHT. Every later receive (and every later turn) runs
                        // normally, so releasing the latch lets the scripted `done` be served and
                        // the turn settles through its REAL terminal rather than a cancellation.
                        //
                        // Two traps measured here, both of which produced green-but-vacuous runs:
                        // `holdUntilReleased(_ gate:)` wakes only when the socket is RETIRED, so
                        // the turn ended `connection_lost` (a refusal, never the acknowledgement);
                        // `holdUntilReleased(_ latch:)` parks EVERY receive, so the terminal was
                        // never reached.
                        if index == 1 {
                            task.holdFirstReceiveUntilReleased(firstTurnLatch)
                            if let park = firstTurnReceivePark {
                                task.armedReceivePark = park.latch
                                task.declaredParkAfterFrames = park.afterFrames
                            }
                        }
                    }
                )
                return built.client
            },
            audioPlayer: self.pendingAudioPlayer,
            audioFeedbackRenderer: self.pendingFeedbackRenderer,
            speechEpochOfSpeechInFlight: { [weak self] in self?.speechEpochCounter ?? 0 },
            playbackSink: UnusedPlaybackSink(),
            cloudConfig: CloudConfig(defaults: UserDefaults(suiteName: self.defaultsSuite)!),
            asrBackend: { [pendingAsrBackend] in pendingAsrBackend ?? FakeAsrBackend() },
            onInputTerminal: { [terminals] input, outcome in
                terminals.record(input.utteranceId, outcome)
            },
            executorDecorator: pendingExecutorDecorator,
            isPlaybackActive: { false }
        )
        if let built {
            asr = built.asrEngineForTesting
        }
        return built
    }

    /// An earcon player that RECORDS what the feedback channel actually played — the
    /// disposition is observed where it is produced, not inferred from another counter.
    /// `.error` is preloaded so the renderer's `hasEarcon` guard passes and the recording
    /// override is genuinely reachable on the injected path.
    private final class RecordingEarconPlayer: EarconPlayer {
        let played: OSAllocatedUnfairLock<[String]> = .init(initialState: [])
        init() {
            super.init(engine: nil)
            let buffer = AVAudioPCMBuffer(
                pcmFormat: EarconPlayer.earconFormat(sampleRate: 24_000),
                frameCapacity: 441
            )!
            loadForTesting(.error, buffer: buffer)
        }
        override func play(_ id: EarconId) {
            played.withLock { $0.append("\(id)") }
            super.play(id)
        }
    }

    /// No-op ducking so a recording renderer needs no audio session.
    private final class NoOpDucker: AudioSessionDucking {
        func duck() {}
        func unduck() {}
    }

    /// Wraps the REAL executor and parks inside `executeWithVerdict` for intents whose type
    /// name the test named — modelling slow execution (a cloud dial, a long local action) at
    /// the exact site whose position vs the busy-window release matters.
    private final class GatedExecutor: VoiceIntentExecuting {
        let base: any VoiceIntentExecuting
        /// The simple description of the intent type to park for (e.g. "CloudRouteIntent").
        let parkFor: String
        private let parked = OSAllocatedUnfairLock<Bool>(initialState: false)
        private let gate = DispatchSemaphore(value: 0)
        var isParked: Bool { parked.withLock { $0 } }
        func openGate() {
            parked.withLock { $0 = false }
            gate.signal()
        }

        init(base: any VoiceIntentExecuting, parkFor: String) {
            self.base = base
            self.parkFor = parkFor
        }

        func executeWithVerdict(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
            if String(describing: type(of: intent)).contains(parkFor) && parked.withLock { $0 = true; return true } {
                _ = gate.wait(timeout: .now() + 15)
            }
            return await base.executeWithVerdict(intent, preparedObserver: preparedObserver)
        }

        func execute(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> VoiceResponse {
            await base.execute(intent, preparedObserver: preparedObserver)
        }
        func execute(_ intent: any VoiceIntent) async -> VoiceResponse { await base.execute(intent) }
        func executeWithVerdict(_ intent: any VoiceIntent) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
            await base.executeWithVerdict(intent)
        }
        var cloudRouteSinkAccess: CloudRouteSink? { base.cloudRouteSinkAccess }
        @MainActor func takeReleasedInterruptionFollowUp() -> CloudInterruptionState.ReleasedFollowUp? { base.takeReleasedInterruptionFollowUp() }
        @MainActor func releaseRetainedAdmittedDispatch(utteranceId: String, origin: Int) { base.releaseRetainedAdmittedDispatch(utteranceId: utteranceId, origin: origin) }
        @MainActor func retireRetainedDispatchesIfWindowChanged(to origin: Int?) { base.retireRetainedDispatchesIfWindowChanged(to: origin) }
        @MainActor func beginEarlyCloudConnection(tag: String) { base.beginEarlyCloudConnection(tag: tag) }
        @MainActor func claimEarlyCloudConnection(tag: String?, utteranceId: String) { base.claimEarlyCloudConnection(tag: tag, utteranceId: utteranceId) }
        @MainActor func discardEarlyCloudConnection(tag: String, reason: String) { base.discardEarlyCloudConnection(tag: tag, reason: reason) }
        @MainActor func discardEarlyCloudConnection(openedBy utteranceId: String, reason: String) { base.discardEarlyCloudConnection(openedBy: utteranceId, reason: reason) }
    }

    private final class PauseRecognizingBackend: AsrBackend {
        var requiredModel: ModelSpec { ModelSpec(id: "fake", files: [], targetDir: "fake") }
        var capabilities: AsrCapabilities { AsrCapabilities(canTranslateToEnglish: false) }
        func ensureReady() async -> Result<Void, Error> { .success(()) }
        func transcribe(samples: [Float], sampleRateHz: Int) async -> AsrResult {
            AsrResult(text: "pause", detectedLanguage: "en", tokens: nil)
        }
        func release() {}
    }

    private final class RecordingFeedbackRenderer: AudioFeedbackRenderer {
        let requested: OSAllocatedUnfairLock<[String]> = .init(initialState: [])
        override func render(_ response: VoiceResponse) {
            switch response {
            case .silent: break
            case .earcon(let id): requested.withLock { $0.append("earcon:\(id)") }
            case .spoken(let line): requested.withLock { $0.append("spoken:\(line.text)") }
            case .combined(let id, let line):
                requested.withLock { $0.append("earcon:\(id)"); $0.append("spoken:\(line.text)") }
            }
            super.render(response)
        }
    }

    /// A TTS engine that returns WITHOUT finishing the line — it stopped the utterance itself
    /// (its synthesizer cancelled, the silence window elapsed).
    private final class UnfinishedTtsEngine: TtsEngineProtocol {
        func warmUp(language: String) {}
        func speak(text: String, language: String) async -> Bool { false }
        func cancel() {}
        func releaseEngine() {}
    }

    /// A TTS engine that RECORDS local speech the feedback channel actually rendered.
    private final class RecordingTtsEngine: TtsEngineProtocol {
        let spoken: OSAllocatedUnfairLock<[String]> = .init(initialState: [])
        func warmUp(language: String) {}
        func speak(text: String, language: String) async -> Bool {
            spoken.withLock { $0.append(text) }
            return true
        }
        func cancel() {}
        func releaseEngine() {}
    }

    /// A TTS engine that PARKS inside `speak` until cancelled — a line still being spoken. The
    /// renderer's `cancel()`/`release()` (and a newer render) call `cancel()`, which resumes the
    /// speaker exactly as `AVSpeechTtsEngine.cancel()` does; the speaker then observes its task
    /// cancelled and reports the interruption.
    private final class ParkingTtsEngine: TtsEngineProtocol {
        let started: OSAllocatedUnfairLock<[String]> = .init(initialState: [])
        let cancelCount: OSAllocatedUnfairLock<Int> = .init(initialState: 0)
        private var waiters: [CheckedContinuation<Bool, Never>] = []
        func warmUp(language: String) {}
        func speak(text: String, language: String) async -> Bool {
            started.withLock { $0.append(text) }
            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiters.append(continuation)
            }
        }
        func cancel() {
            cancelCount.withLock { $0 += 1 }
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume(returning: false) }
        }
        func releaseEngine() {}
    }

    /// Build with an audible next turn and an injected player (LOCAL-COMMAND control).
    /// Optional mid-stream park for the FIRST turn: the stub serves `afterFrames` frames, then
    /// parks its receive until the latch is released - so a test can fire the onset hook while
    /// the turn is genuinely IN FLIGHT with audible output, and only then let the terminal
    /// through.
    private var firstTurnReceivePark: (latch: HoldLatch, afterFrames: Int)?

    /// The test-owned latest-started speech counter: advanced at each simulated speech start,
    /// injected as the sink's render-time read (the assembly's `injectedSpeechEpochOfSpeechInFlight`).
    private var speechEpochCounter: UInt64 = 0
    private func nextSpeechEpoch() -> UInt64 {
        speechEpochCounter += 1
        return speechEpochCounter
    }

    private func buildService(fixture: @escaping () -> String, audio: [Data]? = nil, player: CloudAudioPlayer? = nil, feedbackRenderer: AudioFeedbackRenderer? = nil, asrBackend: AsrBackend? = nil, executorDecorator: ((any VoiceIntentExecuting) -> any VoiceIntentExecuting)? = nil) -> VoiceControlService? {
        nextTurnAudio = audio
        pendingAudioPlayer = player
        pendingFeedbackRenderer = feedbackRenderer
        pendingAsrBackend = asrBackend
        pendingExecutorDecorator = executorDecorator
        return buildService(fixture: fixture)
    }

    // MARK: - Observation

    private func allFrames() -> [String] { recorder.all.flatMap(\.sentTextFrames) }
    private func authenticateFrames() -> [String] { allFrames().filter { $0.contains("\"authenticate\"") } }
    private func interruptFrames() -> [String] { allFrames().filter { $0.contains("\"interrupt\"") } }
    private func authFrames(for utteranceId: String) -> [String] {
        authenticateFrames().filter { $0.contains("\"request_id\":\"\(utteranceId)\"") }
    }

    private func waitUntil(timeout: TimeInterval, _ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func waitForTerminal(_ utteranceId: String, timeout: TimeInterval = 15) async -> Bool {
        await waitUntil(timeout: timeout) { self.terminals.contains(utteranceId) }
    }

    private func readyService(fixture: @escaping () -> String, audio: [Data]? = nil, player: CloudAudioPlayer? = nil, feedbackRenderer: AudioFeedbackRenderer? = nil, receivePark: (latch: HoldLatch, afterFrames: Int)? = nil, asrBackend: AsrBackend? = nil, executorDecorator: ((any VoiceIntentExecuting) -> any VoiceIntentExecuting)? = nil) async throws -> VoiceControlService {
        firstTurnReceivePark = receivePark
        guard let service = buildService(fixture: fixture, audio: audio, player: player, feedbackRenderer: feedbackRenderer, asrBackend: asrBackend, executorDecorator: executorDecorator) else {
            XCTFail("the assembly built no service, so this case proves nothing")
            throw XCTSkip("unreachable")
        }
        service.startIfAllowed()
        Self.startedServices.append(service)
        let listening = await waitUntil(timeout: 10) { service.isListening }
        XCTAssertTrue(listening, "premise: the gate must reach listening; state=\(service.gateState)")
        let routerReady = await waitUntil(timeout: 25) { service.intentRouterIsReadyForTesting }
        XCTAssertTrue(routerReady, "premise: the intent router must be ready, or nothing routes")
        return service
    }

    /// Speak a turn through the SERVICE'S OWN ENTRY POINT.
    ///
    /// This used to call `handleRoutingInput` directly, which is the DISPATCH function — it skips
    /// `enqueueRoutingInput` and therefore the serial chain and every admission-time step with it.
    /// The control then "passed" while the production route was never exercised, and the eager
    /// step's deletion survived: the interrupt it observed came from the direct-dispatch shortcut,
    /// not from the path a real capture takes. Entering through the installed `onRoutingInput`
    /// callback is the same seam `ColdAsrEligibilityProductionTests` uses, and it is the seam the
    /// engine actually calls.
    @discardableResult
    private func speak(_ service: VoiceControlService, _ transcript: String, _ utteranceId: String, selection: CloudConversationSelection? = .wakeWord, speechEpoch: UInt64? = nil) -> Bool {
        // A wake-word turn opens a NEW grace window (and with it a new conversation origin); a
        // follow-up must stay INSIDE the live window or the manager correctly opens a new
        // conversation for it, and the abandonment rule then discards any pending report as a
        // conversation change.
        if selection != .followUp {
            service.gracePeriodSignalForTesting.onWakeWordDetected()
        }
        let input = IntentRoutingInput.english(
            transcript: transcript,
            selection: selection,
            utteranceId: utteranceId,
            speechEpoch: speechEpoch
        )
        guard let routing = asr?.onRoutingInput else {
            XCTFail("the service must install onRoutingInput; without it no turn can be admitted")
            return false
        }
        return routing(input)
    }

    // MARK: - Baseline

    /// A barge-in follow-up is resubmitted after the interrupted turn settles. It must carry the
    /// latency context it was admitted with: built without it, the resubmitted turn writes a record
    /// with no end of speech, so a spoken turn is reported as if it had no start.
    func testAHeldFollowUpCarriesItsOriginalLatencyContext() {
        let state = CloudInterruptionState()
        let context = TurnLatencyContext()
        context.endOfSpeech = 1_000.0
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(request: "play the next one", utteranceId: "u-barge", origin: nil,
                       latency: LatencyHandle(context), forRequestId: "u-prior"),
            "premise: the follow-up is retained")

        let released = state.recordTerminalAcknowledgement(forRequestId: "u-prior")

        XCTAssertTrue(
            released?.latency.context === context,
            "the released follow-up must carry the SAME context it was admitted with")
        XCTAssertEqual(released?.latency.context?.endOfSpeech, 1_000.0)
    }

    /// An ordinary turn reaches the wire exactly once. This makes the zeros below meaningful:
    /// without it, "zero authenticate frames" could be satisfied by a harness that never reached
    /// the service at all.
    func testAnOrdinaryTurnReachesTheWireExactlyOnce() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        speak(service, "play the next one", "u-baseline")
        let reached = await waitUntil(timeout: 15) { !self.authFrames(for: "u-baseline").isEmpty }
        XCTAssertTrue(reached, "premise: an ordinary turn must reach the wire; frames=\(allFrames())")
        XCTAssertEqual(authFrames(for: "u-baseline").count, 1, "exactly one auth frame for one turn")
        XCTAssertTrue(interruptFrames().isEmpty, "an ordinary turn interrupts nothing")
    }

    // MARK: - THE PREMISE spec required: a live barge-in is reachable at all

    /// TURN 2 CAN INTERRUPT A STILL-LIVE TURN 1 — asserted on the TRANSPORT's own boundaries.
    ///
    /// The serial chain makes this the whole question: a successor cannot run until its
    /// predecessor completes, so without the eager admission step no interrupt can ever be sent
    /// while the predecessor socket is open. Every claim below is read from the transport, not
    /// inferred from elapsed time:
    ///   - `receiveEntered` — the predecessor's receiver is live;
    ///   - `terminalWithheld` — its scripted terminal is PARKED, so the turn is genuinely in flight;
    ///   - `sentInterrupt` — the interrupt left on THAT socket.
    /// The bounded premise wait FAILS if the predecessor is not parked; it never waits out an
    /// acknowledgement timeout and calls the result live.
    func testBargeInReachesTheWireWhileThePredecessorIsStillLive() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        speak(service, "first question", "u-prior")
        // BOUNDED PREMISE WAIT: fail if turn 1 never parks. A timeout here is a premise failure,
        // not evidence of a live predecessor.
        // GENEROUS PREMISE WAIT UNDER LOAD (measured): 5s was not enough in a 128-test run — the
        // service must reach listening, acquire a route, dial and park, and under full-suite load
        // that exceeded the bound, failing the premise rather than the behaviour. 20s is a bound,
        // not a wait: a healthy run returns as soon as the park exists.
        let priorSockets = await waitUntil(timeout: 20) { self.recorder.all.first?.terminalWithheld == true }
        XCTAssertTrue(
            priorSockets,
            "premise: turn 1's receive must be parked with its terminal WITHHELD; "
            + "sockets=\(recorder.all.count) entered=\(recorder.all.first?.receiveEntered ?? false) "
            + "withheld=\(recorder.all.first?.terminalWithheld ?? false) frames=\(allFrames())"
        )
        guard let priorSocket = recorder.all.first else {
            XCTFail("no predecessor socket was built")
            return
        }
        XCTAssertTrue(priorSocket.receiveEntered, "premise: the predecessor receiver is consuming")
        XCTAssertFalse(
            terminals.contains("u-prior"),
            "premise: turn 1 must NOT have reached a terminal; terminals=\(terminals.all)"
        )

        speak(service, "play the next one", "u-barge")

        let interrupted = await waitUntil(timeout: 5) { priorSocket.sentInterrupt }
        XCTAssertTrue(
            interrupted,
            "the interrupt must leave on the PREDECESSOR socket while its terminal is withheld; "
            + "frames=\(priorSocket.sentTextFrames)"
        )
        XCTAssertTrue(
            (priorSocket.sentTextFrames.first { $0.contains("\"interrupt\"") } ?? "").contains("u-prior"),
            "the interrupt must name the live predecessor: \(priorSocket.sentTextFrames)"
        )
        // THE POINT, read from the transport: still withheld, so still in flight.
        XCTAssertTrue(
            priorSocket.terminalWithheld && !priorSocket.terminalReleased,
            "the interrupt must be sent BEFORE the predecessor's terminal is released"
        )

        firstTurnLatch.release()
        let released = await waitUntil(timeout: 5) { priorSocket.terminalReleased }
        XCTAssertTrue(released, "premise: the terminal must be released deliberately, not by expiry")
    }

    // MARK: - The bridge

    /// The follow-up resubmitted after the acknowledgement writes a latency record tagged
    /// `follow_up=held`, observed through the real release path: the interruption state forgets the
    /// hold before the follow-up is submitted, so a tag derived from the hold at submission time can
    /// never be true.
    func testTheResubmittedFollowUpWritesItsLatencyRecordTaggedHeld() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let state = sink.interruptionStateForTesting
        // The app log persists across runs: count this id's lines first and require a NEW one.
        let linesBefore = await latencyLines(forRequestId: "u-barge").count

        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        // A socket existing is not enough: an un-authenticated turn is ABANDONED (early_close)
        // when the next utterance begins, not interrupted — measured in a CI full-plan run, where the barge
        // replaced turn 1 outright and no follow-up was ever held. The barge-in premise needs
        // turn 1 authenticated first.
        let priorAuthenticated = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }
        XCTAssertTrue(priorAuthenticated, "premise: turn 1 must be authenticated before the barge-in")
        speak(service, "play the next one", "u-barge")
        let held = await waitUntil(timeout: 15) {
            await MainActor.run { state.heldFollowUpForTesting?.utteranceId == "u-barge" }
        }
        XCTAssertTrue(held, "premise: the follow-up must be retained before the acknowledgement")

        firstTurnLatch.release()

        let wrote = await waitUntil(timeout: 30) { await self.latencyLines(forRequestId: "u-barge").count > linesBefore }
        XCTAssertTrue(wrote, "the resubmitted follow-up never wrote a latency record")
        let line = await latencyLines(forRequestId: "u-barge").last ?? ""
        XCTAssertTrue(line.contains("follow_up=held"),
                      "a follow-up held for its predecessor must say so on its record: \(line)")
    }

    private func latencyLines(forRequestId requestId: String) async -> [String] {
        await FileLog.shared.logFileAsString().split(separator: "\n")
            .map(String.init)
            .filter { $0.contains("cloudTurnLatency") && $0.contains("request_id=\(requestId) ") }
    }

    /// ACKNOWLEDGEMENT FIRST — the follow-up is submitted once, and only after the acknowledgement.
    ///
    /// The earlier version of this case returned as soon as the FIRST successor auth appeared. That
    /// snapshot cannot distinguish "exactly once" from "the first of two": A's recursive bridge and
    /// B's own queued link are both still in flight at that moment, and a second submission would
    /// land after the test had already finished looking. So this case now waits for BOTH links to
    /// reach their terminal, asserts how each ended, and only then counts outbound frames.
    func testFollowUpIsSubmittedOnceAfterTheAcknowledgement() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let state = sink.interruptionStateForTesting

        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        // Same premise as the resubmitted case: turn 1 must be AUTHENTICATED, or the barge-in
        // abandons it (early_close) instead of interrupting it, and this case's barriers change
        // meaning (CI full-plan run).
        let priorAuthenticated = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }
        XCTAssertTrue(priorAuthenticated, "premise: turn 1 must be authenticated before the barge-in")

        speak(service, "play the next one", "u-barge")
        let interrupted = await waitUntil(timeout: 15) { !self.interruptFrames().isEmpty }
        XCTAssertTrue(interrupted, "premise: the barge-in must emit an interrupt; frames=\(allFrames())")
        let held = await waitUntil(timeout: 5) {
            await MainActor.run { state.heldFollowUpForTesting?.utteranceId == "u-barge" }
        }
        XCTAssertTrue(held, "premise: the follow-up must be retained before the acknowledgement")
        XCTAssertTrue(
            authFrames(for: "u-barge").isEmpty,
            "nothing may be submitted before the acknowledgement; frames=\(allFrames())"
        )

        // DELIVER TURN 1'S REAL TERMINAL — this is the acknowledgement.
        firstTurnLatch.release()

        // A's link settles FIRST, and it is what triggers the bridge. Awaiting it separately keeps
        // the two links' dispositions distinguishable in the failure message.
        let priorSettled = await waitUntil(timeout: 20) { self.terminals.contains("u-prior") }
        XCTAssertTrue(
            priorSettled,
            "A's queued link must reach a terminal after the acknowledgement; terminals=\(self.terminals.all)"
        )

        // THE BRIDGE, OBSERVED DIRECTLY. The reviewer's point stands: `onInputTerminal` fires in
        // the ENQUEUE task's defer, so a recursive `handleRoutingInput` from the bridge produces no
        // second terminal entry — a count of terminals cannot show whether the bridge ran. These
        // read the bridge's own take instead.
        XCTAssertTrue(
            bridgeTakes.contains("u-barge@origin2"),
            "the acknowledgement must release B TO THE SERVICE BRIDGE; measured takes="
            + "\(bridgeTakes.all)"
        )
        XCTAssertEqual(
            bridgeTakes.all.filter { $0.hasPrefix("u-barge@") }.count, 1,
            "exactly one bridge take for one acknowledgement — a second take would be a second "
            + "owner; measured=\(bridgeTakes.all)"
        )

        // ONE EXECUTION PATH, EXPLICITLY CHOSEN (reviewer ca629c34). The bridge owns B once it has
        // taken it; B's queued link must be RETIRED before classification, so no second dispatch is
        // even ATTEMPTED. Pinning "the duplicate is observed" would enshrine dedup as the mechanism;
        // the requirement is that ownership was transferred, and dedup never had to fire.
        let bridgeOwned = await waitUntil(timeout: 20) { self.dispatches.all.contains("u-barge:owner") }
        XCTAssertTrue(
            bridgeOwned,
            "the bridge must be the owning dispatch for B; measured=\(self.dispatches.all)"
        )
        XCTAssertEqual(
            dispatches.all.filter { $0 == "u-barge:owner" }.count, 1,
            "exactly one owning dispatch; measured=\(dispatches.all)"
        )
        XCTAssertFalse(
            dispatches.all.contains("u-barge:duplicate"),
            "B's queued link must be RETIRED at hand-off, so no second dispatch is attempted at "
            + "all — a duplicate here would mean single submission still rests on admission dedup "
            + "rather than on an explicit transfer; measured=\(dispatches.all)"
        )
        // Only the QUEUED link has a terminal: the bridge dispatches through `handleRoutingInput`
        // directly, which never enters the enqueue task whose `defer` reports one. So the queued
        // link's single terminal is the whole record of its fate — and it must be the hand-off,
        // not a route and not a drop.
        XCTAssertEqual(
            terminals.outcomes(for: "u-barge"), [.handedOffToFollowUpSubmission],
            "the queued link must end as an explicit hand-off BEFORE classification; a .routed "
            + "here would mean it still executed; measured=\(terminals.outcomes(for: "u-barge"))"
        )

        // THE OUTBOUND CLAIM, counted after both terminals and both dispatches.
        XCTAssertEqual(
            authFrames(for: "u-barge").count, 1,
            "the follow-up must be submitted EXACTLY once; frames=\(allFrames()) "
            + "dispatches=\(dispatches.all)"
        )
        XCTAssertEqual(
            interruptFrames().count, 1,
            "exactly one interrupt for one barge-in; frames=\(allFrames())"
        )
    }

    // MARK: - S1 early-connection closure (the agreed wiring coverage)

    /// The REAL capture path for a barge-in utterance: wake first, then the engine opens the
    /// early connection at trailing silence and admits the turn with its tag, then the routing
    /// input enters — no second wake (that would fence the utterance before its capture).
    private func captureBargeWithEarlyConnection(
        _ service: VoiceControlService,
        utteranceId: String
    ) async throws -> StubWebSocketTask {
        let signal = service.gracePeriodSignalForTesting
        signal.onWakeWordDetected()
        let generation = signal.currentGeneration()
        let engine = try XCTUnwrap(asr, "the service must install the ASR engine")
        let open = try XCTUnwrap(engine.onAddressedTrailingSilenceBegan)
        let admit = try XCTUnwrap(engine.onTurnAdmitted)
        let tag = try XCTUnwrap(open(), "the barge-in must open an early connection")
        // The admission (and the open) hop to the sink's main actor; let those hops land so the
        // turn is admitted and pinned before the routing input enters.
        admit(utteranceId, generation, tag, nil, nil)
        await MainActor.run { }
        // The open's client socket is recorded asynchronously; wait until it exists.
        let socketAppeared = await waitUntil(timeout: 15) { self.recorder.all.count >= 2 }
        XCTAssertTrue(socketAppeared, "the early connection's socket must be recorded; \(self.recorder.all.count)")
        let earlySocket = recorder.all[1]
        let input = IntentRoutingInput.english(
            transcript: "play the next one",
            selection: .wakeWord,
            utteranceId: utteranceId
        )
        guard let routing = engine.onRoutingInput, routing(input) else {
            XCTFail("the routing input must enter the serial chain")
            throw XCTSkip("routing unavailable, so the case proves nothing")
        }
        return earlySocket
    }

    /// S1 DELIVERED, the real send: the interrupt send is parked in flight, the wake lands
    /// while it is parked, and the send then completes delivered. The fence drops the follow-up
    /// before the sink adopts its early connection — the held connection stays pinned, sends
    /// nothing for the fenced utterance, and is REPLACED (old socket closed, one fresh socket)
    /// by the next utterance rather than inherited or double-opened.
    func test_s1DeliveredFenceLeavesTheEarlyConnectionToBeReplaced() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let state = sink.interruptionStateForTesting
        let signal = service.gracePeriodSignalForTesting

        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        _ = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }

        // Park the interrupt send mid-flight BEFORE the barge utterance enters.
        let interruptGate = Gate()
        let interruptEntered = Promise<Void>()
        recorder.all[0].holdInterruptSendUntilReleased(interruptGate, entered: interruptEntered)

        let earlySocket = try await captureBargeWithEarlyConnection(service, utteranceId: "u-barge")
        let retained = await waitUntil(timeout: 15) {
            await MainActor.run { state.heldFollowUpForTesting?.utteranceId == "u-barge" }
        }
        XCTAssertTrue(retained, "premise: the follow-up must be retained")
        _ = await waitUntil(timeout: 15) { !self.interruptFrames().isEmpty }
        _ = await interruptEntered.value() // the send is parked in flight

        // THE WAKE, while the send is in flight; then the send completes delivered, and the
        // predecessor is allowed to reach its real terminal (the acknowledgement releases the
        // retained follow-up for submission).
        signal.onWakeWordDetected()
        interruptGate.release()
        firstTurnLatch.release()

        // The fenced turn was a RETAINED submission — the bridge calls the routing path
        // directly, so there is no queued link to report a terminal. Its terminal is the
        // in-flight reservation's release, which happens exactly when the routing returns.
        let dropped = await waitUntil(timeout: 20) {
            await MainActor.run { service.gracePeriodSignalForTesting.inFlightCountForTesting == 0 }
        }
        XCTAssertTrue(dropped, "the fenced submission must return (its terminal)")
        XCTAssertEqual(authFrames(for: "u-barge").count, 0, "the fenced turn sent nothing")

        // The drop happened at the service's escalation fence, before the sink ever adopted
        // the connection — the sink still HOLDS it, pinned to the fenced utterance. The next
        // utterance must REPLACE it (a fresh connection on a fresh socket), never inherit the
        // fenced pin, and the old socket must be closed by that replacement.
        // The engine's trailing-silence callback is what opens for the successor — drive it
        // explicitly, exactly as the real capture path does.
        let successorRouted = (try? await captureBargeWithEarlyConnection(service, utteranceId: "u-next")) != nil
        XCTAssertTrue(successorRouted)
        let successorAuthed = await waitUntil(timeout: 20) { !self.authFrames(for: "u-next").isEmpty }
        XCTAssertTrue(successorAuthed, "the successor must dispatch; frames=\(self.allFrames())")
        XCTAssertEqual(authFrames(for: "u-barge").count, 0, "still nothing on the fenced turn")
        let replaced = await waitUntil(timeout: 15) { earlySocket.cancelled != nil }
        XCTAssertTrue(replaced, "the successor's open must REPLACE the fenced pin's connection")
        XCTAssertEqual(recorder.all.count, 3, "exactly one fresh socket for the successor")
        XCTAssertEqual(authFrames(for: "u-next").count, 1, "one submission on the wire")
    }

    /// A fenced turn that never adopted its early connection leaves it held: the fence's own
    /// exit must not strand the pin, and the next utterance must REPLACE it — one fresh socket,
    /// the fenced pin's socket closed — rather than inherit or double-open.
    func test_aFencedUnadoptedEarlyConnectionIsReplacedByTheNextUtterance() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let signal = service.gracePeriodSignalForTesting

        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        _ = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }

        // Capture with the early connection; the turn queues behind the in-flight predecessor.
        let earlySocket = try await captureBargeWithEarlyConnection(service, utteranceId: "u-barge")

        // THE WAKE, before the queued turn can dispatch.
        signal.onWakeWordDetected()
        // Then the predecessor reaches its real terminal, unblocking the serial chain.
        firstTurnLatch.release()

        let dropped = await waitUntil(timeout: 20) {
            self.terminals.outcomes(for: "u-barge").contains(.dropped)
        }
        XCTAssertTrue(dropped, "the fenced turn must settle through its input terminal")
        XCTAssertEqual(authFrames(for: "u-barge").count, 0, "the fenced turn sent nothing")

        // The fence refused the turn before the sink adopted the connection; the held
        // connection stays pinned until the next utterance REPLACES it — a fresh socket, and
        // the fenced pin's socket is closed by that replacement.
        // The engine's trailing-silence callback is what opens for the successor — drive it
        // explicitly, exactly as the real capture path does.
        let successorRouted = (try? await captureBargeWithEarlyConnection(service, utteranceId: "u-next")) != nil
        XCTAssertTrue(successorRouted)
        let successorAuthed = await waitUntil(timeout: 20) { !self.authFrames(for: "u-next").isEmpty }
        XCTAssertTrue(successorAuthed, "the successor must dispatch; frames=\(self.allFrames())")
        XCTAssertEqual(authFrames(for: "u-barge").count, 0, "still nothing on the fenced turn")
        let replaced = await waitUntil(timeout: 15) { earlySocket.cancelled != nil }
        XCTAssertTrue(replaced, "the successor's open must REPLACE the fenced pin's connection")
        XCTAssertEqual(recorder.all.count, 3, "exactly one fresh socket for the successor")
    }

    // SinglePredecessorInterruptionControl covers final zero-auth disposal with one A/B pair.

    /// OWNERSHIP TRANSFER ORDERING: the queue link ends
    /// FIRST (the hand-off), a NEWER WAKE arrives SECOND, and the predecessor acknowledges
    /// THIRD. The hand-off is an ownership transfer — the queue link must NOT release the
    /// utterance's reservation, or releasing it would clear the wake fence before the
    /// predecessor settles and the stale origin would dispatch. The follow-up must be dropped
    /// SILENTLY: taken by the bridge, refused by the fence, zero authentication frames.
    func testAWakeFencingAHandedOffFollowUpDropsItSilently() async throws {
        let servicePlayer = CloudAudioPlayer()
        let feedbackEarcons = RecordingEarconPlayer()
        let feedbackTts = RecordingTtsEngine()
        let feedbackRenderer = RecordingFeedbackRenderer(earconPlayer: feedbackEarcons, ttsEngine: feedbackTts, ducker: NoOpDucker())
        let service = try await readyService(
            fixture: { self.doneFixture },
            player: servicePlayer,
            feedbackRenderer: feedbackRenderer
        )
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let state = sink.interruptionStateForTesting
        let signal = service.gracePeriodSignalForTesting

        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        let priorAuthenticated = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }
        XCTAssertTrue(priorAuthenticated, "premise: turn 1 must be authenticated before the barge-in")

        // ADMIT BEFORE THE ENQUEUE: mirror the engine's admission BEFORE the
        // utterance enters the serial chain, exactly as the capture path does — the
        // `onRoutingInput` seam this harness drives skips the engine's `onTurnAdmitted` callback.
        await MainActor.run { signal.admitInFlightTurnForTesting(utteranceId: "u-barge", origin: 2) }
        speak(service, "play the next one", "u-barge")
        let interrupted = await waitUntil(timeout: 15) { !self.interruptFrames().isEmpty }
        XCTAssertTrue(interrupted, "premise: the barge-in must emit an interrupt; frames=\(self.allFrames())")
        let held = await waitUntil(timeout: 5) {
            await MainActor.run { state.heldFollowUpForTesting?.utteranceId == "u-barge" }
        }
        XCTAssertTrue(held, "premise: the follow-up must be retained")

        // FIRST: the queue link ends as the explicit hand-off (its terminal proves the order).
        // The reservation must SURVIVE it.
        let handedOff = await waitUntil(timeout: 15) {
            self.terminals.outcomes(for: "u-barge") == [.handedOffToFollowUpSubmission]
        }
        XCTAssertTrue(handedOff, "premise: the queue link must end as the hand-off; terminals=\(self.terminals.all)")

        // SECOND: a newer wake opens a new window. The follow-up's reservation still belongs to
        // its admitted capture, so the wake FENCES it.
        let inFlightBeforeWake = await MainActor.run { signal.inFlightCountForTesting }
        XCTAssertGreaterThan(inFlightBeforeWake, 0, "premise: the hand-off left the follow-up's reservation in place")
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let fenced = await waitUntil(timeout: 5) {
            await MainActor.run {
                signal.isTurnSuperseded(utteranceId: "u-barge", origin: 2)
            }
        }
        let generationAfterWake = await MainActor.run { signal.currentGeneration() }
        XCTAssertTrue(
            fenced,
            "the hand-off must not have released the reservation: the wake fences the follow-up "
            + "(inFlight=\(inFlightBeforeWake), generation=\(generationAfterWake))"
        )

        // THIRD: the predecessor acknowledges. The bridge takes the follow-up and routes it.
        // The feedback window starts here: setup feedback (the service's listening-start
        // earcon) already happened, and only the SUBMISSION's disposition is under test.
        feedbackRenderer.requested.withLock { $0.removeAll() }
        firstTurnLatch.release()
        let taken = await waitUntil(timeout: 20) { self.bridgeTakes.contains("u-barge@origin2") }
        XCTAssertTrue(taken, "the acknowledgement must release the follow-up to the bridge; takes=\(self.bridgeTakes.all)")

        // THE FENCED FOLLOW-UP ENDS SILENTLY AND THE BRIDGE RELEASES ITS RESERVATION: settle
        // on the bridge's own terminal — no sleeps. Zero authentication frames for it, ever;
        // the reservation that survived the hand-off is gone once the bridge has dropped the
        // submission; and the release does not revive the fence. The release IS the
        // settlement signal.
        let settled = await waitUntil(timeout: 20) {
            await MainActor.run { signal.inFlightCountForTesting == 0 }
        }
        XCTAssertTrue(
            settled,
            "the bridge must release the reservation when it settles the dropped submission; "
            + "terminals=\(self.terminals.all)"
        )
        XCTAssertEqual(
            authFrames(for: "u-barge").count, 0,
            "a wake-fenced follow-up must never dispatch; frames=\(self.allFrames()) dispatches=\(self.dispatches.all)"
        )
        // THE SILENT DISPOSITION, OBSERVED: the bridge's dropped submission
        // settled the utterance's record with a silent refusal — never user feedback, never an
        // error earcon.
        // THE SILENT DISPOSITION, through existing outputs only: the bridge's submission is
        // observed through the injected follow-up-taken callback; the submission's RETURN (the
        // in-flight reservation released right after it) is the existing terminal observation;
        // and silence is the INJECTED PLAYER's output: no speech frame was ever enqueued.
        let submissionSeen = await waitUntil(timeout: 20) {
            self.bridgeTakes.all.contains { $0.hasPrefix("u-barge@origin") }
        }
        XCTAssertTrue(submissionSeen, "the acknowledgement must hand the follow-up to the bridge")
        let submissionReturned = await waitUntil(timeout: 20) {
            await MainActor.run { service.gracePeriodSignalForTesting.inFlightCountForTesting == 0 }
        }
        XCTAssertTrue(submissionReturned, "the dropped submission's routing must return (terminal path)")
        XCTAssertEqual(
            servicePlayer.audioCountersSnapshot.framesEnqueued, 0,
            "the dropped submission produced no streamed answer"
        )
        // SILENCE THROUGH THE FEEDBACK CHANNEL: the error earcon and local speech travel
        // through AudioFeedbackRenderer, outside the player's counter. The injected renderer
        // records every request SYNCHRONOUSLY at its boundary, so the assertion needs no
        // settle window: a silent drop must have made NO feedback request at all.
        XCTAssertEqual(
            feedbackRenderer.requested.withLock { $0 }, [],
            "a silent stale drop must request no feedback; "
            + "requests=\(feedbackRenderer.requested.withLock { $0 })"
        )
    }

    /// POSITIVE CONTROL for the feedback-channel observation: the recording renderer DOES see
    /// an injected error earcon — the silence assertion above is live, not vacuously empty.
    func testTheRecordingFeedbackRendererObservesAnInjectedErrorEarcon() async throws {
        let earcons = RecordingEarconPlayer()
        let renderer = RecordingFeedbackRenderer(earconPlayer: earcons, ttsEngine: RecordingTtsEngine(), ducker: NoOpDucker())
        await MainActor.run { renderer.render(.earcon(.error)) }
        XCTAssertEqual(
            renderer.requested.withLock { $0 }, ["earcon:\(EarconId.error)"],
            "the request must be recorded synchronously at the boundary"
        )
        let seen = await waitUntil(timeout: 5) { !earcons.played.withLock { $0 }.isEmpty }
        XCTAssertTrue(seen, "the recording must capture the injected earcon; played=\(earcons.played.withLock { $0 })")
    }

    /// ORDINARY EXPIRY ON THE REAL HELD BRIDGE PATH: the retained follow-up
    /// survives the window's ordinary inactivity expiry — the expiry fences nothing — so when
    /// the predecessor acknowledges, the bridge submits the follow-up and it authenticates and
    /// answers EXACTLY ONCE.
    func testOrdinaryExpiryDoesNotFenceTheHeldFollowUpSubmission() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        let sink = service.executorForTesting.cloudRouteSinkForTesting
        let state = sink.interruptionStateForTesting
        let signal = service.gracePeriodSignalForTesting

        await MainActor.run { signal.admitInFlightTurnForTesting(utteranceId: "u-barge", origin: 2) }
        speak(service, "first question", "u-prior")
        let priorLive = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.requestId == "u-prior" }
        }
        XCTAssertTrue(priorLive, "premise: turn 1 must be in flight")
        let priorAuthenticated = await waitUntil(timeout: 15) { !self.authFrames(for: "u-prior").isEmpty }
        XCTAssertTrue(priorAuthenticated, "premise: turn 1 must be authenticated before the barge-in")

        speak(service, "play the next one", "u-barge")
        let held = await waitUntil(timeout: 15) {
            await MainActor.run { state.heldFollowUpForTesting?.utteranceId == "u-barge" }
        }
        XCTAssertTrue(held, "premise: the follow-up must be retained")

        // ORDINARY EXPIRY — not a wake, not a retirement: the window merely times out.
        await MainActor.run { signal.deactivateForTesting(trigger: "timeout") }
        let fenced = await MainActor.run {
            signal.isTurnSuperseded(utteranceId: "u-barge", origin: 2)
        }
        XCTAssertFalse(fenced, "ordinary expiry must not fence the admitted follow-up")

        // The predecessor acknowledges: the bridge submits the follow-up, which authenticates
        // and answers exactly once.
        firstTurnLatch.release()
        let dispatched = await waitUntil(timeout: 20) { !self.authFrames(for: "u-barge").isEmpty }
        XCTAssertTrue(dispatched, "the follow-up must dispatch after the ordinary expiry")
        XCTAssertEqual(
            authFrames(for: "u-barge").count, 1,
            "exactly one authentication for one follow-up; frames=\(self.allFrames())"
        )
        // COMPLETION through the existing terminal path: the bridge releases the in-flight
        // reservation exactly when the submission's routing returns, and the follow-up's OWN
        // socket carried the request and nothing else.
        let answered = await waitUntil(timeout: 20) {
            await MainActor.run { service.gracePeriodSignalForTesting.inFlightCountForTesting == 0 }
        }
        XCTAssertTrue(answered, "the follow-up's routing must return (its terminal)")
        XCTAssertEqual(authFrames(for: "u-barge").count, 1, "exactly one submission on the wire")
    }

    /// SERVER REFUSAL AND FAILED SEND RELEASE THE RESERVATION EXACTLY ONCE:
    /// both discard paths resolve through the interruption state's `onFollowUpDiscarded` hook —
    /// the same terminal the suppression path uses — so a retained follow-up never strands a
    /// reservation.
    func testServerRefusalReleasesTheRetainedReservation() {
        let state = CloudInterruptionState()
        var released: [String] = []
        state.onFollowUpDiscarded = { released.append($0) }

        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(request: "play the next one", utteranceId: "u-barge", origin: nil,
                       forRequestId: "u-prior"),
            "premise: the utterance is retained"
        )
        XCTAssertTrue(
            state.recordRefusal(
                forRequestId: "u-prior",
                retainingReport: CloudInterruptionState.PendingReport(
                    requestId: "u-prior", playbackPositionMs: nil, conversationId: "conv"
                )
            ),
            "premise: the refusal resolves the interruption"
        )
        XCTAssertEqual(released, ["u-barge"], "the refusal discards — and releases — the reservation")
        XCTAssertTrue(state.isSuppressed("u-barge"), "the discarded utterance stays suppressed")
    }

    func testFailedSendReleasesTheRetainedReservation() {
        let state = CloudInterruptionState()
        var released: [String] = []
        state.onFollowUpDiscarded = { released.append($0) }

        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(request: "play the next one", utteranceId: "u-barge", origin: nil,
                       forRequestId: "u-prior"),
            "premise: the utterance is retained"
        )
        state.releaseUnsentHold(forRequestId: "u-prior")
        XCTAssertEqual(released, ["u-barge"], "the failed send discards — and releases — the reservation")
        XCTAssertTrue(state.isSuppressed("u-barge"), "the discarded utterance stays suppressed")
    }

    // SinglePredecessorInterruptionControl covers final zero-auth disposal with one A/B pair.

    /// REFUSAL FIRST — a refused interruption never submits its retained utterance.
    ///
    /// Asserted at the state boundary the contract names, because driving the ordering through the
    /// full service is not deterministic with a shared fixture: the refusal terminal can arrive
    /// either before or after the successor's own dispatch, and the contract treats those cases
    /// differently (a `done` that arrives first IS settlement, and a LATE `invalid_request` cannot
    /// undo it). What is unconditional is the refusal rule itself: once a refusal is recorded, the
    /// retained utterance is DISCARDED and must never be submitted.
    func testRefusalDiscardsTheRetainedUtterance() async throws {
        let state = CloudInterruptionState()

        // A barge-in was emitted and its utterance retained.
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(request: "play the next one", utteranceId: "u-barge", origin: nil,
                       forRequestId: "u-prior"),
            "premise: the interrupting utterance is retained while the interruption is unresolved"
        )
        XCTAssertFalse(state.isSuppressed("u-barge"), "premise: nothing is suppressed yet")

        // The server refuses.
        XCTAssertTrue(
            state.recordRefusal(
                forRequestId: "u-prior",
                retainingReport: CloudInterruptionState.PendingReport(
                    requestId: "u-prior", playbackPositionMs: nil, conversationId: "conv"
                )
            ),
            "the refusal must resolve the interruption"
        )

        XCTAssertTrue(
            state.isSuppressed("u-barge"),
            "a refusal must SUPPRESS the retained utterance so its queued turn cannot be submitted"
        )
        XCTAssertNil(
            state.heldFollowUpForTesting.map(\.utteranceId),
            "a refusal must also discard the held follow-up"
        )
        XCTAssertNil(
            state.recordTerminalAcknowledgement(forRequestId: "u-prior"),
            "a refusal is not settlement: a later terminal must not release the utterance"
        )
        XCTAssertTrue(
            state.hasPendingReport,
            "the refusal retains the interruption report for a later explicit turn"
        )
    }

    // MARK: - Buffered playback after `done` (reviewer eaa8c06a item 4)

    /// AN ORDINARY TURN THAT SETTLES WITH BUFFERED AUDIO OWES A REPORT ONLY IF INTERRUPTED.
    ///
    /// The report could not be recorded at `done`: `done` says the server finished sending and
    /// audio remains, not that the user ever stops the remainder. And gating it on an
    /// interruption id skipped this case entirely, because an ordinary turn has none — so when a
    /// later turn DID interrupt its playback there was no producer. The turn now binds ownership
    /// at `done` and the successor's stop creates the report.
    func testBufferedPlaybackInterruptedByASuccessorProducesItsReport() async {
        let state = CloudInterruptionState()
        let owner = NSObject()

        // Turn A settled `done` with audio outstanding: it binds, and owes nothing YET.
        state.recordBufferedPlaybackOwner(
            CloudInterruptionState.BufferedPlayback(
                requestId: "u-settled",
                playbackPositionMs: 4200,
                conversationId: "conv-1",
                owner: owner
            )
        )
        XCTAssertFalse(
            state.hasPendingReport,
            "an uninterrupted settle owes NO report — the user has not stopped hearing it yet"
        )

        // A DIFFERENT token stopping the audio is not this playback: no report.
        XCTAssertNil(
            state.takeBufferedPlayback(ifOwnedBy: NSObject()),
            "a stop by anything other than the owning token must not claim this playback"
        )
        XCTAssertFalse(state.hasPendingReport, "still nothing owed")

        // THE OWNER STOPPED SHORT: the report is created exactly here.
        let interrupted = state.takeBufferedPlayback(ifOwnedBy: owner)
        XCTAssertEqual(interrupted?.requestId, "u-settled")
        XCTAssertEqual(interrupted?.playbackPositionMs, 4200)
        XCTAssertEqual(interrupted?.conversationId, "conv-1", "the report must name ITS conversation")

        // Read-and-clear: one interruption cannot produce two reports.
        XCTAssertNil(
            state.takeBufferedPlayback(ifOwnedBy: owner),
            "the binding is consumed by the first interruption"
        )
    }

    /// AUDIO THAT DRAINS ON ITS OWN OWES NOTHING.
    func testBufferedPlaybackThatDrainsProducesNoReport() async {
        let state = CloudInterruptionState()
        let owner = NSObject()
        state.recordBufferedPlaybackOwner(
            CloudInterruptionState.BufferedPlayback(
                requestId: "u-drained", playbackPositionMs: nil,
                conversationId: "conv-1", owner: owner
            )
        )
        state.clearBufferedPlaybackOwner()
        XCTAssertNil(state.takeBufferedPlayback(ifOwnedBy: owner), "a drained answer owes nothing")
        XCTAssertFalse(state.hasPendingReport)
    }

    // MARK: - Retained input preserves the COMPLETE admitted capture (reviewer b8af462e)

    /// Selection alone does not establish complete-input preservation, so the retained record
    /// carries the original source transcript, language and translation regime — and the release
    /// hands all of them back, not just the request text.
    func testRetainedFollowUpPreservesTheOriginalSourceMetadata() async {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(
                request: "spiel die naechste folge",
                utteranceId: "u-follow",
                origin: 7,
                selection: .followUp,
                sourceTranscript: "spiel die naechste folge",
                sourceLanguage: "de",
                translationKind: .platform,
                forRequestId: "u-prior"
            )
        )
        let released = state.recordTerminalAcknowledgement(forRequestId: "u-prior")
        XCTAssertEqual(released?.utteranceId, "u-follow")
        XCTAssertEqual(released?.origin, 7)
        XCTAssertEqual(released?.selection, .followUp)
        XCTAssertEqual(released?.sourceTranscript, "spiel die naechste folge")
        XCTAssertEqual(released?.sourceLanguage, "de", "the language must survive the hand-off")
        XCTAssertEqual(
            released?.translationKind, .platform,
            "the translation regime must survive the hand-off"
        )
    }

    /// AN UNDELIVERED INTERRUPT SUPPRESSES ITS UTTERANCE (reviewer eaa8c06a item 1).
    ///
    /// The eager path used to return nil here without suppressing, which left the input queued
    /// with nothing stopping it: it went on to authenticate as an ordinary question, asserting a
    /// settlement that never happened. Suppression is the observable that prevents that, and it is
    /// keyed on the utterance, which is what the queued dispatch asks before sending.
    func testAnUndeliveredInterruptSuppressesItsUtterance() async {
        let state = CloudInterruptionState()
        XCTAssertTrue(state.claimInterruptEmission(forRequestId: "u-prior"))
        XCTAssertTrue(
            state.hold(
                request: "play the next one", utteranceId: "u-barge",
                origin: 2, forRequestId: "u-prior"
            )
        )
        XCTAssertFalse(state.isSuppressed("u-barge"), "precondition: not suppressed before the send")

        // The send came back undelivered — the same suppression a refusal applies.
        state.suppressHeldFollowUp(forRequestId: "u-prior")
        XCTAssertTrue(
            state.isSuppressed("u-barge"),
            "an undelivered interrupt must suppress the utterance, or it is submitted as an "
            + "ordinary turn having interrupted nothing"
        )
        XCTAssertNil(
            state.recordTerminalAcknowledgement(forRequestId: "u-prior"),
            "nothing may be released for submission after the interrupt never arrived"
        )
    }

    // MARK: - Onset report vs a locally handled utterance (SERVICE level)

    private var probe: CloudAudioPlayerProbe!
    private var playerControls: CloudAudioPlayerControls!

    /// THE FULL LOCAL-COMMAND ARC, through the service's real entry points:
    /// an audible cloud answer settles with buffered audio -> the ONSET hook fires (the engine's
    /// real barge-in entry) and records the pending report -> a LOCAL pause command runs through
    /// the REAL routing/executor chain (no cloud transport, no auth frame) -> the NEXT cloud
    /// turn's authentication frame carries the report -> and a LATER audible turn can still be
    /// interrupted. The report must survive the local gap and the claim slot must not lock out
    /// later interruptions.
    func testAnOnsetReportSurvivesALocalCommandRidesTheNextAuthAndLeavesLaterTurnsInterruptable() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        // Each turn's transport negotiates a codec BEFORE `done`, so the sink sees the real
        // `connected` path and the conversation is acknowledged — otherwise every later
        // follow-up correctly falls back to a fresh create and the report is discarded as a
        // conversation change (contract behaviour, not the arc under test).
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                \(self.doneFixture)
                """
            }, audio: audio, player: hookedPlayer)
        // The harness parks turn 1's FIRST receive one-shot; this turn must settle with `done`,
        // so the park opens as soon as the transport is registered.
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        // 1. An audible cloud turn settles (`done` while audio drains).
        speak(service, "first question", "u-report")
        let bound = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.interruptionStateForTesting.bufferedPlaybackOwnerRequestIdForTesting == "u-report"
            }
        }
        XCTAssertTrue(bound, "premise: done with buffered audio binds the ownership; frames=\(self.allFrames())")

        // 2. THE ONSET through the engine's real hook: output stops, report recorded.
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) { await MainActor.run { self.probe.cancelCount >= 1 } }
        XCTAssertTrue(stopped, "the onset stop must reach the player")
        let owes = await MainActor.run { sink.interruptionStateForTesting.hasPendingReport }
        XCTAssertTrue(owes, "path (b): the report is recorded at the onset")

        // 3. A LOCAL command through the real routing chain: no auth frame, report untouched.
        bridgeInference?.classifyLabel = "playback:pause"
        speak(service, "pause", "u-local", selection: .followUp)
        let localDone = await waitForTerminal("u-local")
        XCTAssertTrue(localDone, "premise: the local command runs through the handler")
        let localAuths = authFrames(for: "u-local")
        XCTAssertTrue(localAuths.isEmpty, "a locally handled utterance authenticates nothing")
        let stillOwes = await MainActor.run { sink.interruptionStateForTesting.hasPendingReport }
        XCTAssertTrue(stillOwes, "the local command must not consume or displace the report")

        // 4. The NEXT cloud turn carries the report on its auth frame.
        bridgeInference?.classifyLabel = "cloud_route:"
        // A FOLLOW-UP in the SAME conversation: a fresh wake-word turn opens a NEW conversation,
        // and the contract's abandonment rule then discards the report as a conversation change
        // — correct, but not the arc under test.
        speak(service, "follow up", "u-next", selection: .followUp)
        let nextAuth = await waitUntil(timeout: 15) { !self.authFrames(for: "u-next").isEmpty }
        XCTAssertTrue(nextAuth, "premise: the next cloud turn reaches the wire")
        let reportFrame = try XCTUnwrap(authFrames(for: "u-next").first)
        XCTAssertTrue(reportFrame.contains("\"interrupts\""), "the report rides the next auth frame")
        XCTAssertTrue(reportFrame.contains("\"request_id\":\"u-report\""), "naming the interrupted turn")
        // DETERMINISTIC PREMISE for step 5: u-next's socket must be FINISHED before the audible
        // turn routes. If u-live arrives while the socket is still open (the done frame lands
        // late under load), u-live is a GENUINE eager barge-in of u-next — it claims the
        // emission and sends the interrupt itself — and the later onset legitimately finds the
        // slot claimed: PATH 1 (live-socket interrupt) is the correct production disposition,
        // not a lost report. Waiting here pins the arc this test exists for: predecessor
        // settled, then an audible turn, then an onset that must queue its own report.
        let nextSettled = await waitUntil(timeout: 15) {
            await MainActor.run { sink.activeResultSocketForTesting?.isTurnFinished != false }
        }
        XCTAssertTrue(nextSettled, "premise: u-next's socket finished before the audible turn routes")

        // 5. A LATER AUDIBLE turn is still interruptable: onset did not latch anything.
        nextTurnAudio = audio
        speak(service, "second question", "u-live", selection: .followUp)
        let liveBound = await waitUntil(timeout: 15) {
            await MainActor.run { self.probe.lastBuffered > 0 }
        }
        XCTAssertTrue(liveBound, "premise: a later audible turn plays; frames=\(self.allFrames())")
        // The SECOND onset, through the same real hook: the claim slot must still admit it.
        // Fired BEFORE the successor exists, and the stop plus the queued report are asserted
        // first, so the final assertion cannot be satisfied by the ordinary successor path.
        let cancelsBefore = probe.cancelCount
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let liveStopped = await waitUntil(timeout: 5) {
            await MainActor.run { self.probe.cancelCount > cancelsBefore }
        }
        XCTAssertTrue(liveStopped, "the second onset stops the later answer too")
        let liveReport = await MainActor.run { sink.interruptionStateForTesting.hasPendingReport }
        XCTAssertTrue(liveReport, "the second onset queues its report before any successor exists")
        speak(service, "interrupt it", "u-after", selection: .followUp)
        // The interrupt arrives on the NEXT auth frame's pending report (the socket was closed,
        // so this is path (b), the same way the first report rode u-next).
        let interruptSent = await waitUntil(timeout: 15) {
            self.authFrames(for: "u-after").contains {
                $0.contains("\"interrupts\"") && $0.contains("\"request_id\":\"u-live\"")
            }
        }
        XCTAssertTrue(interruptSent, "a later audible turn can still be interrupted; frames=\(self.allFrames().filter { $0.contains("\"u-after\"") })")
    }
    // MARK: - First report wins, keyed by PER-SPEECH identity (SERVICE level)

    /// SAME SESSION, TWO SPEECHES: a false onset interrupts an audible turn whose terminal is an
    /// error - the error renders (the one report) and arms the straggler window with the speech
    /// epoch the onset carried - and then NEW speech in the same listening session is a
    /// DIFFERENT capture: it must SUBMIT normally. The identity is per-speech, bumped on every
    /// genuine onset; a listening-session counter would stamp both speeches alike and wrongly
    /// discard the new question.
    func testASameSessionFalseOnsetErrorThenNewSpeechSubmits() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        // The interrupted turn streams connected + audio, PARKS, and only then serves its
        // `internal_error` terminal - so the false onset lands while the socket is live and the
        // output is audible.
        let park = HoldLatch()
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                event: error
                data: {"code":"internal_error","message":""}

                """
            }, audio: audio, player: hookedPlayer,
            receivePark: (latch: park, afterFrames: 9))
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        // 1. The audible turn is live.
        speak(service, "first question", "u-false")
        let live = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
                    && self.probe.lastBuffered > 0
            }
        }
        XCTAssertTrue(live, "premise: a live registered socket AND audible output; frames=\(self.allFrames())")

        // 2. THE FALSE ONSET: no utterance follows it. The interrupt rides the live socket and
        // the sink arms its straggler window with THIS speech's per-speech epoch.
        let cancelsBefore = probe.cancelCount
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) {
            await MainActor.run { self.probe.cancelCount > cancelsBefore }
        }
        XCTAssertTrue(stopped, "the onset stops the audible answer")
        let interruptSent = await waitUntil(timeout: 5) {
            self.allFrames().contains { $0.contains("\"interrupt\"") && $0.contains("u-false") }
        }
        XCTAssertTrue(interruptSent, "premise: the interrupt frame left on the live socket")

        // 3. THE ERROR TERMINAL: it renders (the one report) and arms the window.
        park.release()
        let priorTerminal = await waitForTerminal("u-false")
        XCTAssertTrue(priorTerminal, "premise: the interrupted turn reaches its terminal")
        // 4. THE RECOGNITION-LATENCY ORDERING: a SECOND onset fires, and only THEN speech 1's
        // utterance arrives carrying speech 1's identity (stamped at ITS segment's emission).
        // It must be DISCARDED silently, and speech 2's utterance must SUBMIT.
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        speak(service, "late text of the first speech", "u-late", selection: .followUp, speechEpoch: 1)
        let lateSettled = await waitForTerminal("u-late")
        XCTAssertTrue(lateSettled, "premise: the late utterance settles")
        let lateAuths = authFrames(for: "u-late")
        XCTAssertTrue(
            lateAuths.isEmpty,
            "speech 1's late utterance belongs to the reported supersession: discarded "
            + "silently, never submitted; frames=\(self.allFrames())")
        speak(service, "a genuinely new question", "u-after", selection: .followUp, speechEpoch: 2)
        let submitted = await waitUntil(timeout: 15) { !self.authFrames(for: "u-after").isEmpty }
        XCTAssertTrue(
            submitted,
            "speech 2 is a fresh capture: it submits; frames=\(self.allFrames())")
    }

    /// The abandoned-onset hole (onsets and utterances are
    /// NOT one-to-one. Two FALSE onsets raise no utterance; the real speech after them must
    /// still submit, because an identity owned by the ENGINE is overwritten at every segment
    /// start - no abandoned entry can be matched to a later utterance by position.
    func testTwoFalseOnsetsThenNewSpeechSubmits() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        let park = HoldLatch()
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                event: error
                data: {"code":"internal_error","message":""}

                """
            }, audio: audio, player: hookedPlayer,
            receivePark: (latch: park, afterFrames: 9))
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        speak(service, "first question", "u-false")
        let live = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
                    && self.probe.lastBuffered > 0
            }
        }
        XCTAssertTrue(live, "premise: a live registered socket AND audible output; frames=\(self.allFrames())")

        // The failing onset: the interrupt leaves, the error renders, the window arms.
        let cancelsBefore = probe.cancelCount
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) {
            await MainActor.run { self.probe.cancelCount > cancelsBefore }
        }
        XCTAssertTrue(stopped, "the onset stops the audible answer")
        park.release()
        let terminal = await waitForTerminal("u-false")
        XCTAssertTrue(terminal, "premise: the interrupted turn reaches its terminal")

        // TWO FALSE ONSETS: speech starts twice and neither segment emits an utterance.
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }

        // The REAL new speech: its own identity, stamped at its own emission.
        speak(service, "a genuinely new question", "u-real", selection: .followUp, speechEpoch: 3)
        let submitted = await waitUntil(timeout: 15) { !self.authFrames(for: "u-real").isEmpty }
        XCTAssertTrue(
            submitted,
            "a false onset's identity cannot be matched to a later utterance by position: "
            + "the real speech submits; frames=\(self.allFrames())")
    }

    /// An utterance with NO onset between onset N and its arrival (spec's second case): no
    /// speech segment, no identity - it can never claim the failure's straggler window.
    func testAnUtteranceWithNoOnsetSubmits() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        let park = HoldLatch()
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                event: error
                data: {"code":"internal_error","message":""}

                """
            }, audio: audio, player: hookedPlayer,
            receivePark: (latch: park, afterFrames: 9))
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        speak(service, "first question", "u-false")
        let live = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
                    && self.probe.lastBuffered > 0
            }
        }
        XCTAssertTrue(live, "premise: a live registered socket AND audible output; frames=\(self.allFrames())")

        let cancelsBefore = probe.cancelCount
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) {
            await MainActor.run { self.probe.cancelCount > cancelsBefore }
        }
        XCTAssertTrue(stopped, "the onset stops the audible answer")
        park.release()
        let terminal = await waitForTerminal("u-false")
        XCTAssertTrue(terminal, "premise: the interrupted turn reaches its terminal")

        // The utterance arrives with NO onset behind it: nil identity.
        speak(service, "a locally spoken question", "u-no-onset", selection: .followUp)
        let submitted = await waitUntil(timeout: 15) { !self.authFrames(for: "u-no-onset").isEmpty }
        XCTAssertTrue(
            submitted,
            "an utterance with no speech segment carries no identity and submits; "
            + "frames=\(self.allFrames())")
    }

    /// PARITY RULE (cloud-assistant.md, Interruption; same rule as Android): the window is armed with the engine's
    /// LATEST STARTED epoch at render, discards every utterance with an epoch at or below it,
    /// and stays OPEN across discards - one speech can shed several utterances, and closing on
    /// the first would submit its second. The first utterance of LATER speech closes the
    /// window and submits; a no-epoch turn submits.
    func testTheWindowDiscardsEveryUtteranceAtOrBelowTheArmedEpochAndSubmitsLaterSpeech() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        let park = HoldLatch()
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                event: error
                data: {"code":"internal_error","message":""}

                """
            }, audio: audio, player: hookedPlayer,
            receivePark: (latch: park, afterFrames: 9))
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        speak(service, "first question", "u-false")
        let live = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.activeResultSocketForTesting?.boundIdentity != nil
                    && self.probe.lastBuffered > 0
            }
        }
        XCTAssertTrue(live, "premise: a live registered socket AND audible output; frames=\(self.allFrames())")

        // The failing onset: the interrupt leaves, the error renders, the window arms with the
        // newest speech in flight at render.
        let cancelsBefore = probe.cancelCount
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) {
            await MainActor.run { self.probe.cancelCount > cancelsBefore }
        }
        XCTAssertTrue(stopped, "the onset stops the audible answer")
        park.release()
        let terminal = await waitForTerminal("u-false")
        XCTAssertTrue(terminal, "premise: the interrupted turn reaches its terminal")

        // Speech 2 starts AFTER the render: the window is armed with 1, so 2 is later speech.
        // First, an utterance of speech 1 sheds a SECOND utterance: discarded again, because
        // the window stayed open.
        speak(service, "second utterance of the first speech", "u-strag2", selection: .followUp, speechEpoch: 1)
        let second = await waitForTerminal("u-strag2")
        XCTAssertTrue(second, "premise: the second straggler settles")
        XCTAssertTrue(
            authFrames(for: "u-strag2").isEmpty,
            "the window stays open across discards: speech 1's second utterance is a "
            + "straggler too, never submitted; frames=\(self.allFrames())")
        // An utterance of EARLIER-recognised speech (below the armed epoch): also discarded.
        speak(service, "late text of the first speech", "u-older", selection: .followUp, speechEpoch: 1)
        let older = await waitForTerminal("u-older")
        XCTAssertTrue(older, "premise: the older-epoch utterance settles")
        XCTAssertTrue(
            authFrames(for: "u-older").isEmpty,
            "an utterance at or below the armed epoch is discarded; frames=\(self.allFrames())")
        // The first utterance of LATER speech: closes the window and submits.
        speak(service, "a genuinely new question", "u-new", selection: .followUp, speechEpoch: 2)
        let submitted = await waitUntil(timeout: 15) { !self.authFrames(for: "u-new").isEmpty }
        XCTAssertTrue(submitted, "later speech closes the window and submits; frames=\(self.allFrames())")
    }

    // MARK: - Busy window vs a spoken response (SERVICE level)

    /// REVIEWER ITEM (busy window end): for a cloud route the release fires BEFORE the dial,
    /// because the transport wait lives after routing returned. The executor is parked INSIDE
    /// the cloud execution (a slow dial): with the pre-dial release in place, an utterance
    /// ending during the parked execution is ADMITTED (its interrupt leaves on the live
    /// socket); with the release deferred to the chain's exit, it busy-drops. Driven through
    /// the engine's real recognition path so the busy window is the production one.
    func testSpeechWhileACloudTurnIsInFlight_reachesAsrInsteadOfBusyDrop() async throws {
        let gateBox = OSAllocatedUnfairLock<GatedExecutor?>(initialState: nil)
        let dropLog = LogLineObserver(marker: #function)
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                \(self.doneFixture)
                """
            },
            asrBackend: PauseRecognizingBackend(),
            executorDecorator: { base in
                let gated = GatedExecutor(base: base, parkFor: "CloudRouteIntent")
                gateBox.withLock { $0 = gated }
                return gated
            })

        // 1. A cloud route through the ENGINE's real recognition path; its execution parks.
        await MainActor.run { service.gracePeriodSignalForTesting.onWakeWordDetected() }
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-cloud1" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        }
        // The park begins at the top of executeWithVerdict — AFTER the service's pre-dial
        // release — so "parked" is the premise that routing returned and the release point
        // has passed. (The auth frame goes out inside the parked base call, so it cannot be
        // the premise.)
        let parked = await waitUntil(timeout: 15) {
            guard let gated = gateBox.withLock({ $0 }) else { return false }
            return gated.isParked
        }
        XCTAssertTrue(parked, "premise: the cloud execution is parked (routing returned)")

        // 2. Speech over the parked execution. The busy check must decide while the execution
        //    is still parked: admitted (pre-dial release fired) or busy-dropped.
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-during" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.02, count: 1600))
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        // The DECISION evidence is the engine's own busy check: admitted (no busy-drop for
        // u-during) — the interrupt frame cannot be the evidence because the serial chain
        // queues u-during behind the parked link and it dispatches only after the gate opens.
        XCTAssertFalse(dropLog.contains("drop (recognition busy"), "u-during must be admitted during the parked execution, not busy-dropped; frames=\(self.allFrames())")

        // 3. The execution completes; the queued barge-in dispatches and both turns settle.
        gateBox.withLock { $0 }?.openGate()
        // Unblocked, u-during runs its chain link to a routing result: it classified and
        // escalated — the full transcribe→route arc ran. (Its socket lifecycle beyond the
        // dispatch is the combined barge-in test's subject, not this one's.)
        let escalated = await waitUntil(timeout: 15) {
            dropLog.contains("cloud escalation (reason=")
        }
        XCTAssertTrue(escalated, "the admitted barge-in routes once the chain unblocks")
        let firstSettled = await waitForTerminal("u-cloud1")
        XCTAssertTrue(firstSettled, "premise: the first cloud turn settles")
    }

    /// The PRE-DIAL release for a MAPPED cloud route: the router returns a real
    /// `CloudRouteIntent` (mapper succeeded, no escalation), the service releases the slot
    /// BEFORE the dial, and the executor parks inside that dial. A successor ending during
    /// the parked dial must reach ASR. Red-proven by removing the pre-dial release.
    func testSpeechWhileAMappedCloudRouteIsDialed_releasesBeforeTheDial() async throws {
        let gateBox = OSAllocatedUnfairLock<GatedExecutor?>(initialState: nil)
        let dropLog = LogLineObserver(marker: #function)
        let service = try await readyService(
            fixture: { self.doneFixture },
            asrBackend: PauseRecognizingBackend(),
            executorDecorator: { base in
                let gated = GatedExecutor(base: base, parkFor: "CloudRouteIntent")
                gateBox.withLock { $0 = gated }
                return gated
            })
        // Force the tool call through the mapper: a mapped CloudRouteIntent dispatches
        // directly in the .intent case, where the pre-dial release lives.
        await MainActor.run {
            self.bridgeInference?.classifyLabel = "cloud_route:route"
        }

        // 1. The cloud route through the ENGINE's real recognition path; its dial parks.
        await MainActor.run { service.gracePeriodSignalForTesting.onWakeWordDetected() }
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-route" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        }
        let parked = await waitUntil(timeout: 15) {
            guard let gated = gateBox.withLock({ $0 }) else { return false }
            return gated.isParked
        }
        XCTAssertTrue(parked, "premise: the mapped cloud route is parked inside its dial")

        // 2. A successor ending during the parked dial: the busy check must decide NOW.
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-during-dial" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.02, count: 1600))
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(
            dropLog.contains("drop (recognition busy"),
            "the successor during a parked dial must be admitted — the release fired before the dial; frames=\(self.allFrames())")

        // 3. Positive evidence the successor REACHED ASR (its engine log lines), which is the
        // obligation here; its wire lifecycle beyond admission is the combined barge-in
        // test's subject. (A barge-in successor queued behind a live predecessor socket may
        // have its submission held for the predecessor's ack — coverage for that arc lives
        // in the follow-up/ack controls.)
        XCTAssertTrue(
            dropLog.contains("utterance admitted id=u-during-dial")
                && dropLog.contains("asr fake 0ms ut=u-during-dial"),
            "the successor must be admitted and transcribed — it reached ASR during the dial")
        gateBox.withLock { $0 }?.openGate()
        let firstSettled = await waitForTerminal("u-route")
        XCTAssertTrue(firstSettled, "premise: the dialed route settles")
    }

    /// The LOCAL boundary of the same ruling: the slot is held THROUGH a parked local
    /// execution (two local calls must never run at once), then freed the moment the action
    /// has executed — before the spoken response renders and before the chain exits.
    func testSpeechDuringASlowLocalAction_dropsWhileParked_thenReachesAsr() async throws {
        let gateBox = OSAllocatedUnfairLock<GatedExecutor?>(initialState: nil)
        let service = try await readyService(
            fixture: { self.doneFixture },
            asrBackend: PauseRecognizingBackend(),
            executorDecorator: { base in
                let gated = GatedExecutor(base: base, parkFor: "PlaybackIntent")
                gateBox.withLock { $0 = gated }
                return gated
            })

        // 1. A local command through the ENGINE's real recognition path; its execution parks.
        await MainActor.run { self.bridgeInference?.classifyLabel = "playback:pause" }
        await MainActor.run { service.gracePeriodSignalForTesting.onWakeWordDetected() }
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-local" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.01, count: 1600))
        }
        let parked = await waitUntil(timeout: 15) {
            guard let gated = gateBox.withLock({ $0 }) else { return false }
            return gated.isParked
        }
        XCTAssertTrue(parked, "premise: the local execution is parked")

        // 2. Speech during the parked action busy-drops: two local calls must never run at
        //    once, so the slot is held through the execution.
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-during-action" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.02, count: 1600))
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(
            authFrames(for: "u-during-action").isEmpty,
            "speech during a parked local action must busy-drop; frames=\(self.allFrames())")

        // 3. The action executes; the slot frees AT THE RETURN — the next utterance reaches
        //    ASR without waiting for anything else the chain does.
        gateBox.withLock { $0 }?.openGate()
        let settled = await waitForTerminal("u-local")
        XCTAssertTrue(settled, "premise: the parked action settles")
        await MainActor.run { service.gracePeriodSignalForTesting.onWakeWordDetected() }
        await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-next" }
            _ = self.asr?.beginUtteranceProcessing([Float](repeating: 0.03, count: 1600))
        }
        let nextSettled = await waitForTerminal("u-next")
        XCTAssertTrue(nextSettled, "the next utterance reaches ASR after the action executed; frames=\(self.allFrames())")
    }

    /// THE COMBINED BARGE-IN CASE (spec): a genuine speech onset during a live cloud-answer
    /// playback interrupts the output AND the barge-in utterance itself reaches ASR and the
    /// wire — one arc, both obligations, through the engine's real recognition path.
    func testSpeechDuringCloudAnswerPlayback_interruptsOutputAndReachesTheWire() async throws {
        probe = CloudAudioPlayerProbe()
        playerControls = CloudAudioPlayerControls()
        let hookedPlayer = CloudAudioPlayer(
            outputIsAvailable: { true }, observer: probe, controls: playerControls)
        let audio = (0..<8).map { _ in Data(repeating: 0x10, count: 4_800) }
        let service = try await readyService(
            fixture: {
                """
                event: connected
                data: {"codec":"pcm_s16le@24k"}

                \(self.doneFixture)
                """
            }, audio: audio, player: hookedPlayer, asrBackend: PauseRecognizingBackend())
        firstTurnLatch.release()
        let sink = service.executorForTesting.cloudRouteSinkForTesting

        // 1. An audible cloud answer settles with buffered audio and keeps playing.
        XCTAssertTrue(speak(service, "first question", "u-answer"), "premise: the answer routes")
        let bound = await waitUntil(timeout: 15) {
            await MainActor.run {
                sink.interruptionStateForTesting.bufferedPlaybackOwnerRequestIdForTesting == "u-answer"
            }
        }
        XCTAssertTrue(bound, "premise: the answer plays with buffered audio; frames=\(self.allFrames())")

        // 2. THE ONSET: the playback is interrupted.
        await MainActor.run { self.asr?.onGenuineSpeechOnset?(self.nextSpeechEpoch()) }
        let stopped = await waitUntil(timeout: 5) { await MainActor.run { self.probe.cancelCount >= 1 } }
        XCTAssertTrue(stopped, "the onset must stop the playing answer")

        // 3. The BARGE-IN utterance, through the engine's real recognition path: it must not
        //    busy-drop — it transcribes, routes, and reaches the wire.
        let barge = await MainActor.run {
            self.asr?.utteranceIdGeneratorForTesting = { "u-barge" }
            return self.asr?.beginUtteranceProcessing([Float](repeating: 0.03, count: 1600))
        }
        XCTAssertNotNil(barge)
        let reached = await waitUntil(timeout: 15) { !self.authFrames(for: "u-barge").isEmpty }
        XCTAssertTrue(reached, "the barge-in utterance must reach the wire; frames=\(self.allFrames())")
        // The audible turn's render parks on the injected player's drain (as in the arc test),
        // so the turn's terminal is not awaited here: the auth frame IS the reachability
        // evidence — ASR ran, routing escalated, the cloud turn went out.
    }

    // MARK: - PENDING CONFIRMATION ROUTING (voice-intents.md > Multi-turn and Confirmation)

    /// Begins a pending feedback confirmation in the service's own store (the sink reads the
    /// same store the routing path does).
    @discardableResult
    private func beginPendingConfirmation(_ service: VoiceControlService) -> PendingConfirmation {
        service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations.begin(
            tool: "feedback", action: "send",
            arguments: ["message": .string("the player stops after a while")],
            question: "I'll send this feedback: the player stops after a while. Send it?",
            languageTag: "en"
        )
    }

    /// The auth frame for `utteranceId` decoded as a dictionary, waiting (bounded) for it.
    private func awaitAuthFrame(_ utteranceId: String, timeout: TimeInterval = 15) async -> [String: Any]? {
        let reached = await waitUntil(timeout: timeout) { !self.authFrames(for: utteranceId).isEmpty }
        guard reached, let text = authFrames(for: utteranceId).first,
              let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// ADDRESSED REPLY TO A PENDING CONFIRMATION: a pending answer phrase the router happens to
    /// map locally ("yes" → a local control) is NOT executed locally while a confirmation is
    /// pending — it goes to the cloud carrying `pending_confirmation`, and the cloud decides.
    func testAPendingAnswerPhraseGoesToTheCloudCarryingThePendingConfirmation() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        // The router would map "yes" to a local control; the pending rule must override that.
        bridgeInference?.classifyLabel = "playback:pause"
        // A live follow-up window: the turn is addressed.
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let pending = beginPendingConfirmation(service)

        speak(service, "yes", "u-pending-yes", selection: .followUp)

        let frame = await awaitAuthFrame("u-pending-yes")
        XCTAssertNotNil(frame, "an addressed pending answer phrase reaches the cloud; frames=\(allFrames())")
        let carried = try XCTUnwrap(frame?["pending_confirmation"] as? [String: Any],
                                    "the turn carries pending_confirmation: \(String(describing: frame))")
        XCTAssertEqual(carried["pending_id"] as? String, pending.pendingId)
        let operation = try XCTUnwrap(carried["operation"] as? [String: Any])
        XCTAssertEqual(operation["tool"] as? String, "feedback")
        XCTAssertEqual(operation["action"] as? String, "send")
        XCTAssertEqual(carried["question"] as? String, pending.question)
    }

    /// A CONFIDENT LOCAL CONTROL THAT IS NOT A PENDING ANSWER PHRASE PREEMPTS AND CANCELS the
    /// pending flow, and never becomes a cloud turn.
    func testALocalControlPreemptsAndCancelsThePendingConfirmationWithoutACloudTurn() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        bridgeInference?.classifyLabel = "playback:pause"
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        beginPendingConfirmation(service)

        speak(service, "pause", "u-pending-pause", selection: .followUp)

        let cancelled = await waitUntil(timeout: 15) { store.current() == nil }
        XCTAssertTrue(cancelled, "a local control that is not a pending answer phrase cancels the pending flow")
        XCTAssertTrue(authFrames(for: "u-pending-pause").isEmpty,
                      "the local control is not a cloud turn; frames=\(allFrames())")
    }

    /// A PREEMPTING LOCAL CONTROL CANCELS ONLY THE RECORD THIS UTTERANCE SAW AT ENTRY: a
    /// confirmation begun while the utterance was being classified (another turn's feedback
    /// action) is not the flow the control preempts, so it stays live.
    func testAPreemptingLocalControlCancelsOnlyTheRecordItSawAtEntry() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        bridgeInference?.classifyLabel = "playback:pause"
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let seenAtEntry = beginPendingConfirmation(service)

        // While this utterance is being classified, a concurrent turn begins a NEW confirmation.
        var begunNewer: PendingConfirmation?
        let once = OSAllocatedUnfairLock(initialState: false)
        bridgeInference?.onTokenize = { [weak store] in
            let first = once.withLock { value -> Bool in
                defer { value = true }
                return !value
            }
            guard first, let store else { return }
            begunNewer = store.begin(
                tool: "feedback", action: "send",
                arguments: ["message": .string("a newer thing")],
                question: "I'll send this feedback: a newer thing. Send it?",
                languageTag: "en"
            )
        }

        speak(service, "pause", "u-pending-pause-2", selection: .followUp)

        let settled = await waitForTerminal("u-pending-pause-2")
        XCTAssertTrue(settled, "the utterance runs to a terminal")
        XCTAssertNotEqual(store.current()?.pendingId, seenAtEntry.pendingId,
                          "the record the control saw at entry was cancelled")
        XCTAssertEqual(store.current()?.pendingId, begunNewer?.pendingId,
                       "a confirmation begun during classification is not cancelled by the preempt")
    }

    /// UNADDRESSED SPEECH DOES NOT BECOME A CLOUD TURN JUST BECAUSE A CONFIRMATION IS PENDING: an
    /// utterance with no gate provenance (room speech the wake did not cover — the gate records
    /// a wake or a follow-up window as the input's `selection`) is not sent with
    /// `pending_confirmation`, and does not cancel the pending flow either.
    func testAnUnaddressedUtteranceWhileAConfirmationIsPendingIsNotDispatched() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        bridgeInference?.classifyLabel = "playback:pause"
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        beginPendingConfirmation(service)

        // NOTE: no `speak` helper here — it opens a wake window. This is a routing input with
        // no captured selection at all (an unaddressed utterance).
        let input = IntentRoutingInput.english(transcript: "yes", selection: nil, utteranceId: "u-room-yes")
        guard let routing = asr?.onRoutingInput else {
            XCTFail("the service must install onRoutingInput")
            return
        }
        XCTAssertTrue(routing(input))

        let settled = await waitForTerminal("u-room-yes")
        XCTAssertTrue(settled, "the utterance runs to a terminal")
        XCTAssertTrue(authFrames(for: "u-room-yes").isEmpty,
                      "unaddressed speech is not dispatched to the cloud because a confirmation is pending; frames=\(allFrames())")
        XCTAssertNotNil(store.current(), "unaddressed speech does not preempt a pending confirmation either")
    }

    // MARK: - PENDING CONFIRMATION LIFETIME (voice-intents.md > Multi-turn and Confirmation)

    /// THE GRACE PERIOD CLOSING ENDS THE PENDING CONFIRMATION: a confirmation lasts only as long
    /// as the voice conversation, so a later conversation's unrelated "yes" can never confirm it.
    /// No timer of its own — the window is the lifetime.
    func testTheConversationGraceClosingCancelsThePendingConfirmation() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        beginPendingConfirmation(service)
        XCTAssertNotNil(store.current(), "premise: the pending confirmation is live")

        service.gracePeriodSignalForTesting.expireForTesting()

        let cancelled = await waitUntil(timeout: 15) { store.current() == nil }
        XCTAssertTrue(cancelled, "the grace period closing ends the pending confirmation")
    }

    /// A WAKE WORD DURING THE GRACE WINDOW ONLY RESETS ITS TIMER: it does not end the
    /// conversation, so it does NOT cancel the pending confirmation — "Auris, yes" answers it.
    func testAWakeWordDuringTheGraceWindowLeavesThePendingConfirmationLiveAndAnswers() async throws {
        let service = try await readyService(fixture: { self.doneFixture })
        bridgeInference?.classifyLabel = "playback:pause"
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let pending = beginPendingConfirmation(service)

        // The wake word lands again, as "Auris, yes" does; the utterance that follows is
        // addressed by that wake.
        asr?.onWakeWordDetected?()
        speak(service, "yes", "u-auris-yes", selection: .wakeWord)

        let frame = await awaitAuthFrame("u-auris-yes")
        let carried = frame?["pending_confirmation"] as? [String: Any]
        XCTAssertEqual(carried?["pending_id"] as? String, pending.pendingId,
                       "a wake during the window leaves the confirmation live, so the reply carries it; frames=\(allFrames())")
        XCTAssertNotNil(store.current(), "the wake did not cancel the pending confirmation")
    }

    /// A READ-BACK INTERRUPTED BY SOMETHING OTHER THAN THE LISTENER'S REPLY cancels the pending
    /// confirmation it belongs to: cut off mid-line, nothing is left to say "yes" to.
    func testAnInterruptedReadbackCancelsThePendingConfirmation() async throws {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: RecordingEarconPlayer(), ttsEngine: tts, ducker: NoOpDucker())
        let service = try await readyService(fixture: { self.doneFixture }, feedbackRenderer: renderer)
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let pending = beginPendingConfirmation(service)

        // The read-back the sink spoke for the pending confirmation is playing.
        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: pending.question, language: "en", pendingId: pending.pendingId)))
        let speaking = await waitUntil(timeout: 5) { tts.started.withLock { $0 == [pending.question] } }
        XCTAssertTrue(speaking, "premise: the read-back is being spoken")

        // Interrupted — an error earcon supersedes the line mid-read-back. No listener's reply
        // involved.
        renderer.playEarcon(.error)

        let cancelled = await waitUntil(timeout: 15) { store.current() == nil }
        XCTAssertTrue(cancelled, "an interrupted read-back cancels the pending confirmation it belongs to")
    }

    /// "AURIS, YES" OVER A PLAYING READ-BACK: the wake word is the listener STARTING THEIR REPLY,
    /// not an interruption. Its cue plays over the read-back without stopping it, the pending
    /// confirmation is not cancelled, and the reply that follows carries it to the cloud.
    func testAWakeWordDuringAPlayingReadbackLeavesItPlayingAndTheReplyAnswers() async throws {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: RecordingEarconPlayer(), ttsEngine: tts, ducker: NoOpDucker())
        let service = try await readyService(fixture: { self.doneFixture }, feedbackRenderer: renderer)
        bridgeInference?.classifyLabel = "playback:pause"
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let pending = beginPendingConfirmation(service)
        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: pending.question, language: "en", pendingId: pending.pendingId)))
        let speaking = await waitUntil(timeout: 5) { tts.started.withLock { $0 == [pending.question] } }
        XCTAssertTrue(speaking, "premise: the read-back is being spoken")

        // The listener says "Auris": the wake word fires while the read-back still plays.
        let cancelsBefore = tts.cancelCount.withLock { $0 }
        asr?.onWakeWordDetected?()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(store.current()?.pendingId, pending.pendingId, "the wake word did not cancel the confirmation")
        XCTAssertEqual(tts.cancelCount.withLock { $0 }, cancelsBefore, "the wake cue did not stop the read-back")

        // ...and "yes": addressed by that wake, the reply carries the pending confirmation.
        speak(service, "yes", "u-auris-yes", selection: .wakeWord)
        let frame = await awaitAuthFrame("u-auris-yes")
        let carried = frame?["pending_confirmation"] as? [String: Any]
        XCTAssertEqual(carried?["pending_id"] as? String, pending.pendingId,
                       "the reply carries the still-live confirmation; frames=\(allFrames())")
    }

    /// A READ-BACK THE ENGINE DID NOT FINISH CANCELS ITS CONFIRMATION even though no render was
    /// superseded: `speak` answers that the line did not finish (its synthesizer cancelled, the
    /// silence window elapsed), the renderer reports the interruption, and the confirmation the
    /// read-back named is cancelled.
    func testAReadbackTheEngineDidNotFinishCancelsThePendingConfirmation() async throws {
        let tts = UnfinishedTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: RecordingEarconPlayer(), ttsEngine: tts, ducker: NoOpDucker())
        let service = try await readyService(fixture: { self.doneFixture }, feedbackRenderer: renderer)
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let pending = beginPendingConfirmation(service)

        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: pending.question, language: "en", pendingId: pending.pendingId)))

        let cancelled = await waitUntil(timeout: 15) { store.current() == nil }
        XCTAssertTrue(cancelled, "a read-back the engine did not finish cancels the pending confirmation it names")
    }

    /// A SAME-TEXT SUCCESSOR SURVIVES THE OLD READ-BACK'S INTERRUPTION: the interruption cancels
    /// the record its read-back names (`pending_id`), not whichever record shares its text.
    func testASameTextSuccessorSurvivesAnInterruptedReadback() async throws {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: RecordingEarconPlayer(), ttsEngine: tts, ducker: NoOpDucker())
        let service = try await readyService(fixture: { self.doneFixture }, feedbackRenderer: renderer)
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        let older = beginPendingConfirmation(service)

        renderer.render(.combined(earcon: .confirmRequired, spoken: SpokenLine(text: older.question, language: "en", pendingId: older.pendingId)))
        let speaking = await waitUntil(timeout: 5) { tts.started.withLock { $0 == [older.question] } }
        XCTAssertTrue(speaking, "premise: the old read-back is being spoken")

        // The same message proposed AGAIN: a successor with the SAME question text, a new id.
        let successor = store.begin(
            tool: "feedback", action: "send",
            arguments: ["message": .string("the player stops after a while")],
            question: older.question,
            languageTag: "en"
        )
        XCTAssertNotEqual(successor.pendingId, older.pendingId)

        // The old read-back is interrupted now (an error earcon supersedes the line).
        renderer.playEarcon(.error)

        let interrupted = await waitUntil(timeout: 15) { store.current()?.pendingId == successor.pendingId }
        XCTAssertTrue(interrupted, "the old read-back's interruption cancels only the record it named; the same-text successor stays")
    }

    /// AN INTERRUPTED LINE THAT IS NOT THE PENDING READ-BACK LEAVES THE CONFIRMATION ALONE: only
    /// the read-back it spoke cancels it.
    func testAnInterruptedOtherLineDoesNotCancelThePendingConfirmation() async throws {
        let tts = ParkingTtsEngine()
        let renderer = AudioFeedbackRenderer(
            earconPlayer: RecordingEarconPlayer(), ttsEngine: tts, ducker: NoOpDucker())
        let service = try await readyService(fixture: { self.doneFixture }, feedbackRenderer: renderer)
        service.gracePeriodSignalForTesting.onWakeWordDetected()
        let store = service.executorForTesting.cloudRouteSinkForTesting.pendingConfirmations
        beginPendingConfirmation(service)
        let live = store.current()

        renderer.render(.spoken(SpokenLine(text: "Playing at 1.5x", language: "en")))
        let speaking = await waitUntil(timeout: 5) { tts.started.withLock { !$0.isEmpty } }
        XCTAssertTrue(speaking, "premise: some other line is being spoken")
        renderer.playEarcon(.error)

        // The interruption is reported for that line; the pending confirmation is untouched.
        let stillThere = await waitUntil(timeout: 5) { store.current()?.pendingId == live?.pendingId }
        XCTAssertTrue(stillThere, "an interrupted non-read-back line does not cancel the pending confirmation")
    }

}
