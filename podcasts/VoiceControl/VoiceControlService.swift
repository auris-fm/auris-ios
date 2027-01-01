import AVFoundation
import Combine
import Foundation
import OSLog
import PocketCastsUtils

class VoiceControlService: ObservableObject {
    static weak var shared: VoiceControlService?

    @Published private(set) var isListening = false
    @Published private(set) var listeningMode: ListeningMode = .wakeWord
    @Published private(set) var gateState: GateState = .off(reason: .noContext)
    @Published private(set) var gatePosture = GatePosture(
        allowed: false, listeningMode: nil,
        setup: .allAllowed, conflicts: .noneBlocked,
        context: .none, micExposure: .noMic,
        gracePeriodActive: false, offReason: .noContext
    )

    private let conditionMonitor: LiveConditionMonitor
    private let routeMonitor: IOSAudioRouteMonitor
    private let interruptionHandler: AudioSessionInterruptionHandler
    /// Asks the gate chain for a fresh evaluation with the CURRENT inputs
    /// without any input changing. The chain only re-runs when one of its
    /// inputs publishes, so a trigger that must be acted on after the fact
    /// (a playback start whose hold another emission already released)
    /// nudges it here.
    private let gateReevaluation = PassthroughSubject<Void, Never>()
    private let asrEngine: VoiceAsrEngine
    private let wakeWordDetector: WakeWordDetectorProtocol
    private let intentRouter: any IntentClassifying
    private let executor: any VoiceIntentExecuting
    private let audioRenderer: AudioFeedbackRenderer
    private let gracePeriodSignal: GracePeriodSignal
    /// Whether the platform's translation model for a language is installed right now. A phone
    /// whose speech is not English (zh/ja/ko/yue) needs it to translate before routing, so voice
    /// stays blocked until it is installed (onboarding spec, "Model download – Translation model").
    private let translationReady: @Sendable (String) async -> Bool
    /// The voice language: the offer's choice, else the phone's own language.
    private let voiceLanguage: () -> String

    /// The manager whose live origin follows the grace window. An EXPLICIT dependency rather than a
    /// reach-through to a test accessor: production must not depend on `…ForTesting` or a force-cast.
    /// The collector that records this capture's observations. Optional so tests and any caller that
    /// does not run voice-sharing work unchanged; routing/execution are reported through it when present.
    private let contributionCollector: VoiceSharingCollector?
    var voiceSharingLifetime: VoiceSharingLifetime?

    /// The user's Voice Control enable preference, driven from Settings.
    ///
    /// This routes to the existing gate condition source rather than introducing a second state
    /// holder, so "disabled in settings" stays the same condition the gate already evaluates.
    /// Persistence lives in `LiveConditionMonitor` (UserDefaults `VoiceControl.UserEnabled`),
    /// which restores the choice at construction.
    func setUserEnabled(_ enabled: Bool) {
        conditionMonitor.updateUserEnabled(enabled)
    }
    /// Injected for the routing/execution provenance controls; production uses `contributionCollector`.
    var contributionCollectorForTesting: VoiceSharingCollector? { contributionCollector }

    private let liveOriginManager: CloudConversationManager

    /// The grace signal this service drives, so a test can observe a route change's effect
    /// through the service rather than through the assembly that built it.
    var gracePeriodSignalForTesting: GracePeriodSignal { gracePeriodSignal }

    /// The manager the service binds, for cases that assert the wake reaches its live origin.
    var liveOriginManagerForTesting: CloudConversationManager { liveOriginManager }

    /// The engine whose echo-filter route the assembly is responsible for keeping current.
    var asrEngineForTesting: VoiceAsrEngine { asrEngine }

    /// The monitor the assembly subscribes to in order to drive that route.
    var routeMonitorForTesting: IOSAudioRouteMonitor { routeMonitor }

    /// Drives the echo filter's scope from the observed output route.
    ///
    /// The monitor republishes on route changes, so invalidation is driven from the same
    /// signal that reports them. This is wired on the service, not in `VoiceControlAssembly`:
    /// `AppDelegate` constructs the assembly inline and keeps only the service, so a
    /// subscription stored in the assembly's `cancellables` is cancelled as soon as the build
    /// call returns and the engine keeps the classification it was built with for the life of
    /// the app. `@Published` delivers the current value at subscribe time, so construction
    /// alone is enough to establish the initial classification.
    /// Binds the manager's live origin to the grace window, owned by the SERVICE for the same
    /// reason `wireEchoFilterRoute` is: `AppDelegate` constructs the assembly inline and keeps only
    /// the service, so a subscription stored in the assembly's `cancellables` is cancelled as soon
    /// as the build call returns — the manager would then never learn a window opened, and every
    /// routed turn would be refused at the origin gate.
    /// Cancels the pending confirmation flow, if one is live. The read-back stops through the
    /// store's own publication (`hasPending` → false → `audioRenderer.cancel()`); the reason is
    /// logged for diagnosis (never the pending message: only tool and action names).
    func cancelPendingConfirmation(reason: String) {
        guard let cancelled = pendingConfirmations?.cancel() else { return }
        FileLog.shared.addMessage(
            "[VoicePipeline] pending confirmation cancelled (\(reason)) tool=\(cancelled.tool) action=\(cancelled.action)"
        )
    }

    private func wireLiveOriginBinding() {
        // The sink is main-actor-isolated, so reach its manager on the main actor.
        CloudConversationManager.bindLiveOrigin(to: gracePeriodSignal, on: liveOriginManager)
            .store(in: &cancellables)
        // PENDING CONFIRMATION LIFETIME = THE VOICE CONVERSATION (voice-intents.md > Multi-turn
        // and Confirmation): a fresh wake starts a new one and the conversation ending ends it,
        // so the pending flow is cancelled there. The wake handler below cancels directly (the
        // window may already be active when the wake lands, in which case `$isActive` does not
        // change); this covers the window closing without a wake.
        gracePeriodSignal.$isActive
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in
                guard let self else { return }
                if Thread.isMainThread {
                    self.cancelPendingConfirmation(reason: "conversation_ended")
                } else {
                    DispatchQueue.main.sync { self.cancelPendingConfirmation(reason: "conversation_ended") }
                }
            }
            .store(in: &cancellables)
        // WHEN THE PENDING FLOW ENDS WITHOUT A TURN RESOLVING IT — cancelled by a local control, by
        // the conversation ending, by a superseded turn — the read-back it spoke must stop
        // ("if the read-back is interrupted, the pending send is cancelled and nothing is sent"):
        // the renderer's own cancel stops the in-progress speech and nothing queued starts after.
        pendingConfirmations?.hasPending
            .dropFirst()
            .filter { !$0 }
            .sink { [weak self] _ in
                Task { @MainActor in self?.audioRenderer.cancel() }
            }
            .store(in: &cancellables)
        // The manager's prepare fence must admit a claimed-but-expired origin too, or the granted
        // claim is refused one step later at prepare.
        // A held follow-up that is DISCARDED (suppressed) rather than submitted ends its
        // ownership here: the admission records release on the utterance's own identity
        // (retained-follow-up ownership transfer).
        Task { @MainActor in
            cloudRouteSink?.onHeldFollowUpDiscarded = { [weak gracePeriodSignal] utteranceId in
                gracePeriodSignal?.releaseInFlightTurn(utteranceId: utteranceId)
            }
        }
        liveOriginManager.admittedWorkAuthority = { [weak gracePeriodSignal] in
            gracePeriodSignal?.admittedWorkAuthority
        }
        // Delayed state dies with its OWNER: when the last admitted turn of an origin releases,
        // that origin's conversation handle is dropped rather than waiting for a future wake.
        // The release reaches BOTH holders of delayed state, at the actual admitted-work release:
        // the manager drops the origin's conversation, and the sink drops the turn's nameable
        // record (tokens/waiters keep resolving; only nameability ends).
        // The release fires on the main thread (the signal's release is main-synchronized), so the
        // main-actor hop below runs synchronously there.
        gracePeriodSignal.onInFlightTurnReleased = { [weak liveOriginManager, weak self] utteranceId, origin in
            liveOriginManager?.releaseDelayedState(forOrigin: origin)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.executor.releaseRetainedAdmittedDispatch(utteranceId: utteranceId, origin: origin)
                }
            } else {
                DispatchQueue.main.sync {
                    self?.executor.releaseRetainedAdmittedDispatch(utteranceId: utteranceId, origin: origin)
                }
            }
        }
        // ONE coherent retention/retirement rule across preparation, dispatch and effects: the
        // sink's retained dispatch results (and effect claims) retire on the SAME window boundary
        // the manager's prepared requests do. Driven by the real window state, not a counter.
        // Retire atomically with the authoritative origin: the manager path is synchronous, so
        // the sink clear must be too — a queued MainActor Task would let a new-window
        // preparation/effect claim land before the clear and then be erased (reviewer a2723c92).
        // The signal publishes on the main thread, so the sink transition runs inline.
        // Retire atomically with the authoritative origin: the manager path is synchronous, so
        // the sink clear must be too. The signal publishes on the main thread, so the transition
        // runs inline — no queued hop that could let a new-window claim land first (a2723c92).
        // The sink retirement itself is nonisolated (lock-guarded), so it needs no actor hop.
        gracePeriodSignal.$isActive
            .sink { [weak self] active in
                guard let self else { return }
                let origin: Int? = active ? self.gracePeriodSignal.currentGeneration() : nil
                let retire = {
                    MainActor.assumeIsolated {
                        self.executor.retireRetainedDispatchesIfWindowChanged(to: origin)
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(retire)
                } else {
                    DispatchQueue.main.sync(execute: retire)
                }
            }
            .store(in: &cancellables)
    }

    private func wireEchoFilterRoute() {
        routeMonitor.$currentRoute
            .map { VoiceAsrEngine.EchoFilterRoute.forOutput($0.output) }
            .removeDuplicates()
            .sink { [weak asrEngine] route in asrEngine?.setEchoFilterRoute(route) }
            .store(in: &cancellables)
    }

    /// The executor this service routes validated intents through.
    var executorForTesting: VoiceIntentExecutor { executor as! VoiceIntentExecutor }

    /// The cloud route sink behind the executor, or nil for a conformer that has none.
    /// Production paths read this instead of force-downcasting, so an unexpected executor skips the
    /// cloud-specific step rather than crashing.
    var cloudRouteSink: CloudRouteSink? { executor.cloudRouteSinkAccess }

    /// The app's live app-owned confirmation (voice-intents.md > Multi-turn and Confirmation):
    /// the sink's own store. Read here by the routing path and by the cancellation of the flow
    /// when the conversation ends or a fresh wake starts a new one. The sink is main-actor
    /// isolated and the routes that read it here can run on the serial capture queue, so the
    /// store is reached on the main thread (inline when already there, a synchronous hop
    /// otherwise — the store itself is lock-guarded and nonisolated, so the hop only reads the
    /// sink's reference).
    private var pendingConfirmations: PendingConfirmationStore? {
        if Thread.isMainThread { return MainActor.assumeIsolated { cloudRouteSink?.pendingConfirmations } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { cloudRouteSink?.pendingConfirmations } }
    }

    /// Whether the intent router has its model, so a test can wait for the real sequencing rather
    /// than dispatching into a router that is not ready and asserting about a dropped turn.
    var intentRouterIsReadyForTesting: Bool { intentRouter.isReady }
    /// Test-only read of the gate description the service last applied. The
    /// hold-release path in `applyGate` returns without re-applying and relies on
    /// the `$isInterrupted` flip's re-entrant emission to move the state, so a
    /// stale `audioSessionInterrupted` posture is only visible here.
    var gateStateForTesting: String { gateDescription(gateState) }
    private let analytics: VoiceAnalytics
    /// Whether the app is playing through the shared `AVAudioSession`. Used so a
    /// failed/cancelled acquisition never deactivates the session playback owns.
    /// `AVAudioSession` exposes no active-state query and the category is not an
    /// activity signal, so playback state is the reliable in-use signal.
    private let isPlaybackActive: () -> Bool

    /// Acknowledges that a queued input's routing attempt has FINISHED. See the initializer.
    private let onInputRoutingFinished: (@MainActor (IntentRoutingInput) -> Void)?

    /// What a test input barrier decided, reported before classification. `.arrived` is emitted when
    /// the barrier is REACHED; `.cancelled`/`.refused` when it stops the chain.
    enum InputBarrierOutcome: Sendable { case arrived, cancelled, refused }

    /// How a queued input's task TERMINATED. Reported on every exit from the serial task, so a test
    /// can await settlement instead of polling for an absence: `.routed` when routing was attempted,
    /// `.cancelled`/`.refused` when the barrier stopped the chain, `.dropped` when the staleness guard
    /// (or a cancelled task) discarded it before reaching the barrier.
    enum InputTerminalOutcome: Sendable {
        case routed, barrierCancelled, barrierRefused, dropped
        /// This link handed its utterance to interruption settlement, which owns any subsequent
        /// submission or discard. The queued link ended before classification.
        case handedOffToFollowUpSubmission
        /// The predecessor's interruption could not be SETTLED (refused, or undeliverable), so this
        /// utterance was suppressed and nothing was submitted for it. Distinct from `.routed`,
        /// which claims the turn reached routing.
        case suppressedByInterruption
    }
    /// Reports how a queued input's task TERMINATED — on every exit, including a refusal or a
    /// cancellation. This is the TERMINAL acknowledgement: the input returned, which is not the same
    /// as an action having run. Distinct from `onInputRoutingFinished`, which reports that routing was
    /// ATTEMPTED. Nil in production.
    private let onInputTerminal: (@Sendable (IntentRoutingInput, InputTerminalOutcome) -> Void)?

    /// Turns whose capture enqueued a CONTINUATION under its own identity (dialog `new_command`).
    /// The continuation carries the same admitted identity, so the reservation must survive this
    /// link's exit and be released by the continuation's own terminal outcome instead.
    private let continuationLock = NSLock()
    private var continuationEnqueuedForTurn: Set<String> = []

    /// Marks whether a capture enqueued a continuation under its own identity. Locked because the
    /// routing chain's `defer` is nonisolated and the chain itself is MainActor.
    private func markContinuationEnqueued(_ utteranceId: String) {
        continuationLock.lock(); continuationEnqueuedForTurn.insert(utteranceId); continuationLock.unlock()
    }

    /// Consumes the marker: true exactly once, for the link that handed ownership on.
    private func consumeContinuationEnqueued(_ utteranceId: String) -> Bool {
        continuationLock.lock()
        defer { continuationLock.unlock() }
        return continuationEnqueuedForTurn.remove(utteranceId) != nil
    }

    /// Awaited by the serial chain before an input is classified or executed, so a test can hold a
    /// specific input while the window state changes around it and then release it. Nil in
    /// production, where it is never set, so the chain is unmodified.
    private let testInputBarrier: (@Sendable (IntentRoutingInput) async throws -> Void)?
    /// Injected backstop tick scheduling and mic-permission source (see init).
    private let scheduleRecoveryTick: (@MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> (() -> Void)?)?
    private let isMicPermissionGranted: () -> Bool
    /// The tick handle's cancellable, from the scheduler (production: the
    /// timer Task's cancel). Stored so only service teardown cancels it —
    /// never a capture stop, which is when the tick is needed.
    private var recoveryTickCancel: (() -> Void)?
    /// Reports what the BARRIER decided for an input, before any classification: `.arrived`,
    /// `.cancelled`, or `.refused`. A test needs these as events distinct from routing completion —
    /// otherwise a cancelled or refused input is indistinguishable from one that simply routed and
    /// did nothing. Nil in production.
    private let onInputBarrierSettled: (@Sendable (IntentRoutingInput, InputBarrierOutcome) -> Void)?

    /// Live microphone exposure from the route monitor, for diagnostics and tests.
    var micExposure: MicExposure { routeMonitor.micExposure }

    private var latestStageTiming: PipelineStageTiming?

    /// Presents a segmentation fault to the user.
    ///
    /// Extracted so the presentation itself is assertable: published state alone leaves the
    /// silence unexplained, so the fault is also given audible feedback through the product's
    /// existing error earcon.
    @MainActor
    func presentSegmentationFault(_ fault: VoiceAsrEngine.SegmentationFault) {
        segmentationFault = fault
        FileLog.shared.addMessage(
            "[VoicePipeline] segmentation fault kind=\(fault.kind) elapsedMs=\(fault.elapsedMs) "
                + "discarded=\(fault.discardedSamples) reason=\(fault.reason ?? "none")"
        )
        // A classifier-unavailable fault is a PERSISTENT condition, not a new event: the
        // segmenter replays it to every newly wired observer, and the engine re-wires its
        // callbacks on every start — so each refused start would re-present the same
        // unchanged condition and replay the error earcon. Present it audibly ONCE; published
        // state above still updates on every replay. Non-persistent kinds (a real ceiling
        // event, a capture failure) are distinct events and keep speaking every time.
        if fault.kind == .classifierUnavailable {
            guard !hasPresentedClassifierUnavailableEarcon else { return }
            hasPresentedClassifierUnavailableEarcon = true
        }
        audioRenderer.playEarcon(.error)
    }

    /// Whether the persistent classifier-unavailable condition has already had its audible
    /// presentation. Never reset: the condition does not clear without relaunching.
    private var hasPresentedClassifierUnavailableEarcon = false

    /// The current segmentation fault, published so a listener can render the interruption.
    ///
    /// Published rather than merely stored, and cleared on recovery: `arch/ios.md` requires an
    /// inspectable fault state, and a private stored value that never clears shows the user an
    /// interruption that has already ended (or hides one that has not).
    @Published private(set) var segmentationFault: VoiceAsrEngine.SegmentationFault?

    /// True while speech classification cannot run. Listening is refused in this state rather
    /// than presented as working: the pipeline has no trustworthy endpoint.
    var isSpeechClassificationAvailable: Bool { !asrEngine.isClassifierUnavailable }

    /// Observer for earcon requests, for controls that assert the user-facing presentation rather
    /// than only the internal state change.
    var earconObserverForTesting: ((EarconId) -> Void)? {
        get { MainActor.assumeIsolated { audioRenderer.earconObserverForTesting } }
        set { MainActor.assumeIsolated { audioRenderer.earconObserverForTesting = newValue } }
    }
    private var latestRouterMetrics: RouterClassificationMetrics?

    private var cancellables = Set<AnyCancellable>()

    deinit {
        // The backstop's tick outlives every capture stop — capture stopping
        // is exactly when the gate goes off and the tick is needed. Cancelled
        // only at service teardown.
        recoveryTickCancel?()
    }
    /// The listening backstop (core spec, "Listening recovery"), owned by the
    /// service from first arm.
    private var recoveryMonitor: ListeningRecoveryMonitor?
    /// Serializes classify+generate; locked so overlapping ASR callbacks cannot
    /// race the task-chain pointer. Bumped on `stop` so earlier chained tasks
    /// (which cancellation does not reach through `await previous?.value`) bail
    /// before `handleTranscript`.
    private let transcriptLock = NSLock()
    private var transcriptSerialTask: Task<Void, Never>?
    private var transcriptEpoch: UInt64 = 0
    /// The per-speech identity itself is owned by the ASR engine (see
    /// `VoiceAsrEngine.speechEpochOfSpeechInFlight`): the counter is minted at every speech
    /// segment start, the barge-in raise carries the in-flight value to the sink, and each
    /// utterance is stamped with the value its own segment ran under (carried on
    /// `IntentRoutingInput.speechEpoch`). One identity per speech, shared by the sink's
    /// parity window and the stamped intents, is what recognises a straggler of a
    /// supersession without ever matching a different speech - a listening-session
    /// counter would match the NEXT speech in the same session
    /// (cloud-assistant.md, Interruption).
    private var isStopping = false

    // Command debounce: skip intents of the same type within 2 seconds
    private var lastIntentType: String?
    private var lastExecutionTime: Date?
    private let debounceInterval: TimeInterval = 2.0

    /// `startIfAllowed` is invoked on every `applicationDidBecomeActive`. Arm
    /// gate subscriptions + LFM/ASR preload exactly once so we don't stack
    /// Combine sinks or race overlapping `ensureLfmModel` downloads.
    private var didArmLifecycle = false
    private var intentRouterReadyTask: Task<Void, Never>?

    /// Owns the mic lifecycle logging rules (event choice, severity, dedup).
    private let lifecycleLogger: MicLifecycleLogger

    /// Route-acquisition attempt. Cancelled when the gate stops requiring it;
    /// a late completion is discarded rather than starting capture.
    private var acquisitionTask: Task<Void, Never>?
    /// True while an acquisition is executing synchronously (including its
    /// exposure flip). The flip publishes synchronously through the gate sink,
    /// so the `.listening` branch must not cancel the task that produced it.
    private var isAcquiring = false
    /// Bumped on cancellation so a stale acquisition cannot apply its result.
    private var acquisitionGeneration: UInt64 = 0
    /// The route an acquisition was last attempted for. A failed acquisition must
    /// not be retried on every gate re-evaluation, but *is* retried when a
    /// different device presents the same route types (port UIDs differ) or when
    /// a later physical route-change notification re-presents the same device (a
    /// reconnect). See `IOSAudioRouteMonitor.acquisitionKey` for the retry
    /// contract and the epoch that carries it.
    private var acquisitionAttemptedRoute: AcquisitionRouteKey?
    /// External device whose capture start failed. Acquisition must not re-arm
    /// for this device until a genuine external trigger (see
    /// `processRestartTriggers`): releasing the preferred input reverts the
    /// live route to the built-in mic, which is not a device change and must
    /// not re-arm.
    private var captureStartFailedInputUID: String?
    /// Owns the bounded automatic capture restart rule (core spec "Automatic
    /// capture restarts"). One restart per autonomous end; a restart that dies
    /// within 60 s (or fails to start) withholds until a new trigger.
    private let restartPolicy = CaptureRestartPolicy()
    /// When the current capture run started, so an autonomous end can report
    /// `ran_ms`.
    private var captureStartedAt: Date?
    /// Device/posture trigger signature seen at the last gate evaluation.
    /// A change in any component is a genuine external trigger: it re-arms
    /// automatic restarts and clears the capture-start-failed suppression.
    /// The app's own acquire/release moves only `micExposure`, which is
    /// deliberately absent — own routing state is never a trigger.
    private var lastTriggerSignature: TriggerSignature?
    /// The external-truth components of a gate evaluation. See
    /// [lastTriggerSignature].
    private struct TriggerSignature: Equatable {
        let deviceChangeEpoch: UInt
        let enabledByUser: Bool
        let conflictsClear: Bool
        let contextPresent: Bool
    }

    // Main-actor because it wires main-actor callbacks: the interruption handler's
    // callbacks are main-actor-typed, so assigning them from a nonisolated initialiser
    // would be exactly the race this design removes. The one production caller
    // (`buildVoiceControlService`) is already main-actor.
    @MainActor
    init(
        conditionMonitor: LiveConditionMonitor,
        routeMonitor: IOSAudioRouteMonitor,
        interruptionHandler: AudioSessionInterruptionHandler,
        sessionReactivator: (() throws -> Void)? = nil,
        lifecycleSink: MicLifecycleLogSink? = nil,
        asrEngine: VoiceAsrEngine,
        wakeWordDetector: WakeWordDetectorProtocol,
        intentRouter: any IntentClassifying,
        executor: any VoiceIntentExecuting,
        audioRenderer: AudioFeedbackRenderer,
        gracePeriodSignal: GracePeriodSignal,
        liveOriginManager: CloudConversationManager,
        analytics: VoiceAnalytics,
        contributionCollector: VoiceSharingCollector? = nil,
        isPlaybackActive: @escaping () -> Bool = { PlaybackManager.shared.isAudioSessionInUse },
        /// Invoked when a queued input's routing attempt FINISHES — after it returns or is refused,
        /// and after its `defer` runs. An acknowledgement of COMPLETION, not of preparation: a
        /// preparation observer fires before routing completes and so cannot say whether the turn
        /// acted. Nil in production, where nothing needs to be told.
        onInputRoutingFinished: (@MainActor (IntentRoutingInput) -> Void)? = nil,
        /// Injected scheduling for the listening backstop's tick (constructor
        /// injection — no test accessors on the service). The
        /// production default schedules the 60 s timer task inside `arm`;
        /// a control supplies its own scheduler and drives the tick closure
        /// itself. Nil in production — the built-in loop runs.
        scheduleRecoveryTick: (@MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> (() -> Void)?)? = nil,
        /// Microphone permission, as the recoverability rule reads it (spec
        /// listening recovery: "microphone permission is granted"). Default is
        /// the real session permission; a test injects its own.
        isMicPermissionGranted: @escaping () -> Bool = { AVAudioSession.sharedInstance().recordPermission == .granted },
        testInputBarrier: (@Sendable (IntentRoutingInput) async throws -> Void)? = nil,
        onInputBarrierSettled: (@Sendable (IntentRoutingInput, InputBarrierOutcome) -> Void)? = nil,
        onInputTerminal: (@Sendable (IntentRoutingInput, InputTerminalOutcome) -> Void)? = nil,
        parsedIntentObserverFactory: (@Sendable (IntentRoutingInput) -> ParsedIntentObserver?)? = nil,
        /// Reports the conversation identity PREPARED for a dispatch. Invocation local and carried
        /// on the call, like `parsedIntentObserverFactory`: a sink-wide slot would let an
        /// overlapping dispatch overwrite another's observation, so the assertion could be made
        /// against the wrong turn.
        preparedObserverFactory: (@Sendable (IntentRoutingInput) -> CloudRouteSink.PreparedObserver?)? = nil,
        /// Whether the platform's translation model for a language is installed right now.
        /// Constructor injection only: production passes Apple's `LanguageAvailability` answer.
        translationReady: @escaping @Sendable (String) async -> Bool = { language in
            await AppleTranslationTranslator().isReady(sourceLanguage: language)
        },
        /// The voice language: the offer's choice, else the phone's own.
        voiceLanguage: @escaping () -> String = { VoiceLanguages.current() }
    ) {
        self.conditionMonitor = conditionMonitor
        self.routeMonitor = routeMonitor
        self.interruptionHandler = interruptionHandler
        // The OSLog sink is the production default; a control injects a recording
        // sink to assert which lifecycle events fired (constructor injection only).
        self.lifecycleLogger = MicLifecycleLogger(sink: lifecycleSink ?? OSLogMicLifecycleSink())
        self.asrEngine = asrEngine
        self.wakeWordDetector = wakeWordDetector
        self.intentRouter = intentRouter
        self.executor = executor
        self.audioRenderer = audioRenderer
        self.gracePeriodSignal = gracePeriodSignal
        self.translationReady = translationReady
        self.voiceLanguage = voiceLanguage
        self.liveOriginManager = liveOriginManager
        self.analytics = analytics
        self.contributionCollector = contributionCollector
        self.isPlaybackActive = isPlaybackActive
        self.onInputRoutingFinished = onInputRoutingFinished
        self.onInputBarrierSettled = onInputBarrierSettled
        self.onInputTerminal = onInputTerminal
        self.parsedIntentObserverFactory = parsedIntentObserverFactory
        self.preparedObserverFactory = preparedObserverFactory
        self.testInputBarrier = testInputBarrier
        self.scheduleRecoveryTick = scheduleRecoveryTick
        self.isMicPermissionGranted = isMicPermissionGranted

        interruptionHandler.onInterruptionBegan = { @MainActor [weak self] in
            guard let self else { return }
            let wasCapturing = self.isListening
            self.stop()  // stops capture, discards current pipeline state
            if wasCapturing {
                // The interruption's stop is accounted HERE, not at the next
                // gate-driven capturing→off transition: by the time that
                // arrives, capture is already stopped (`wasCapturing` false),
                // so a sticky flag would leak onto a later real death. An
                // interruption never counts against the restart budget, and
                // the restart-after-interruption is not a restart run.
                self.captureStartedAt = nil
                self.restartPolicy.stopWasUserOrInterruption()
                // Audio session reclaimed by the system — an active-capture stop
                // that the user did not request → ERROR per the mic lifecycle spec.
                self.lifecycleLogger.runtimeCaptureStopped(
                    reason: "audio_session_reclaimed",
                    posture: self.gatePosture,
                    route: self.routeDescription()
                )
            }
        }

        // Reactivate the audio session through the injected session controller
        // (the assembly passes its route monitor's session, real or fake). The
        // gate input clears only after this returns, so the synchronous gate
        // delivery never starts capture against a session the app has not
        // taken back.
        let reactivate = sessionReactivator
            ?? { try AVAudioSession.sharedInstance().setActive(true) }
        interruptionHandler.onInterruptionEnded = {
            // Reactivate audio session; the gate clears only after this
            // SUCCEEDS. A failure propagates: the handler keeps the gate closed
            // (the same hold as a no-resume ended) rather than arming capture
            // on a dead session, until the next unrelated emission releases it.
            try reactivate()
        }

        // Wired at construction, not at start: a route change before the first
        // `startIfAllowed` is still a route change, and the filter must not keep classifying
        // against the route it was built with. See the lifetime note on the helper.
        wireEchoFilterRoute()
        // Same lifetime reasoning: the manager must learn about windows for as long as the service
        // lives, not only until the assembly's build call returns.
        wireLiveOriginBinding()
    }

    func startIfAllowed() {
        // Invoked on every `applicationDidBecomeActive`: the translation model may have been
        // installed in system Settings while the app was away, so re-check the readiness it
        // blocks before arming anything.
        Task { @MainActor [weak self] in self?.translationModelChanged() }
        // Arm once only.
        guard !didArmLifecycle else { return }
        didArmLifecycle = true

        // Kick SenseVoice/Canary download+init here (not at assembly) so we only
        // pay cellular/memory once voice control is actually being armed.
        // start reuses the same task via preloadBackend's nil guard.
        asrEngine.preloadBackend()

        // Include grace `$isActive` so mode flips wakeWord ↔ continuous when the
        // 30s timer starts or expires (CombineLatest4 alone never saw that change).
        Publishers.CombineLatest(
            Publishers.CombineLatest(
                Publishers.CombineLatest4(
                    conditionMonitor.$setup,
                    conditionMonitor.$conflicts,
                    conditionMonitor.$context,
                    routeMonitor.$micExposure
                ),
                gracePeriodSignal.$isActive
            ),
            // The active interruption is a gate INPUT: began closes the gate, ended
            // re-runs it. Without it, any other input emission re-arms capture while
            // the interruption is live. A `gateReevaluation` nudge re-runs the gate
            // with the current interruption value (no input changed).
            Publishers.Merge(
                interruptionHandler.$isInterrupted,
                gateReevaluation.map { [interruptionHandler] _ in interruptionHandler.isInterrupted }
            )
        )
        // Pass the published Bool through — do not re-read the signal inside the
        // gate (that raced with log-before-assign and inverted wakeWord/continuous).
        .map { [weak routeMonitor] tuple, interrupted in
            let (inner, graceActive) = tuple
            let (setup, conflicts, context, exposure) = inner
            return VoiceControlGate(
                setup: setup,
                conflicts: conflicts,
                context: context,
                micExposure: exposure,
                gracePeriodActive: graceActive,
                interruptionActive: interrupted,
                // Debug simulator only; `false` everywhere else by construction.
                admitsBuiltInMicForSimulatorDiagnostic: DiagnosticMicOverride.isActive,
                // Only ever consulted when the diagnostic is active; a real external microphone
                // always keeps the original requirement.
                // READ at decision time, not cached at arm time (regression caught by
                // testBargeInReachesTheWireWhileThePredecessorIsStillLive): the session's available
                // inputs change as the route settles, so a value captured when the pipeline is
                // built is stale — it reported "no external mic" while one was available and let
                // the diagnostic admit the built-in mic in tests that must stay blocked.
                hasExternalMicrophoneCandidate: routeMonitor?.hasExternalMicrophoneCandidate ?? true
            )
        }
        // Plain synchronous delivery. The thread change happens at the SOURCE —
        // `IOSAudioRouteMonitor` receives `routeChangeNotification` on main — so every
        // write to `micExposure`, and therefore every emission here, is already on
        // main and in order. A hop at this consumer would instead let an older queued
        // emission race a newer inline one, and `.receive(on:)` here would also defer
        // the acquisition's own synchronous exposure flip (15 acquisition failures).
        // `acquireExternalInput` publishes on main directly and never passes through a
        // notification, so the inline handoff is untouched.
        .sink { @MainActor [weak self] gate in
            guard let self else { return }
            self.applyGate(gate)
        }
        .store(in: &cancellables)

        // Onboarding step 3 runs only the bundled wake-word stage: the models may not be
        // downloaded yet, and a detection goes to the setup screen — nothing to recognition,
        // routing or the cloud (voice-control-core.md: the step-3 ModelsReady exception).
        asrEngine.wakeWordStageOnly = conditionMonitor.setupListening.runsWakeWordStageOnly
        conditionMonitor.$setupListening
            .map { $0.runsWakeWordStageOnly }
            .removeDuplicates()
            .sink { [weak self] stageOnly in
                self?.asrEngine.wakeWordStageOnly = stageOnly
            }
            .store(in: &cancellables)

        // The ASR/router callbacks, including the serial capture path a dialog `new_command`
        // re-processes through (spec 0443b70) — armed at FIRST ARM, exactly as before the
        // extraction: same lifecycle, only the function boundary moved.
        wireAsrCallbacks()

        // BACKSTOP (core spec, "Listening recovery"): one tick per 60 s while an
        // episode plays and the gate is off. Every off tick re-reads the live
        // route (`refreshRoute()`); when the off state is then recoverable it
        // also re-samples the conflicts via `LiveConditionMonitor.recheck()`.
        // Recovery runs through the normal gate path, so the standing bounds
        // hold: `processRestartTriggers` sees the blocker clearing as one
        // genuine trigger (one attempt), and the attempted-route dedup plus
        // `restartPolicy.mayStart` still veto a retry on a failed route
        // identity or after a failed start. Once capture has been off for 5
        // minutes while playing, the tick emits the spec's
        // `listening_off_while_playing` event — ERROR when recoverable, INFO
        // for a stable off state — once per off stretch. Armed on the main
        // actor: the monitor and the tick both read and write main-actor
        // state (gate state, posture, exposure).
        Task { @MainActor in
            let recovery = ListeningRecoveryMonitor(
                refreshRoute: { [weak routeMonitor] in
                    routeMonitor?.refreshRoute()
                },
                recheck: { [weak conditionMonitor] in
                    conditionMonitor?.recheck()
                },
                gateIsOff: { [weak self] in
                    guard let self, case .off = self.gateState else { return false }
                    return true
                },
                offIsRecoverable: { [weak self] in
                    guard let self else { return false }
                    // The decision is the tested helper; this reads the live
                    // sources it needs (posture blockers, route exposure and
                    // its external candidate, mic permission).
                    return ListeningRecoveryMonitor.isRecoverable(
                        blockers: MicLifecycleLogger.blockers(for: self.gatePosture),
                        exposure: self.routeMonitor.micExposure,
                        externalCandidatePresent: self.routeMonitor.currentExternalInputUID != nil,
                        micPermissionGranted: self.isMicPermissionGranted()
                    )
                },
                isPlaybackActive: { [weak self] in self?.isPlaybackActive() ?? false },
                emitOffWhilePlaying: { [weak self] minutes, recoverable in
                    guard let self else { return }
                    self.lifecycleLogger.listeningOffWhilePlaying(
                        minutes: minutes,
                        recoverable: recoverable,
                        reasons: MicLifecycleLogger.blockers(for: self.gatePosture),
                        posture: self.gatePosture,
                        route: self.routeDescription()
                    )
                }
            )
            self.recoveryMonitor = recovery
            // One scheduler for both paths: production's
            // default starts the 60 s timer task and returns its cancel; an
            // injected control drives the tick itself and returns a handle it
            // controls. Either way the service stores the handle and only
            // teardown cancels it.
            let tick: @MainActor () -> Void = { [weak recovery] in recovery?.tick() }
            if let scheduleRecoveryTick = self.scheduleRecoveryTick {
                self.recoveryTickCancel = scheduleRecoveryTick(ListeningRecoveryMonitor.tickInterval, tick)
            } else {
                let task = Task { [weak recovery] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(ListeningRecoveryMonitor.tickInterval))
                        guard !Task.isCancelled else { return }
                        recovery?.tick()
                    }
                }
                self.recoveryTickCancel = { task.cancel() }
            }
        }

        // OUR playback starting is the event that clears a stale ended-without-
        // resume interruption hold: the user tapping play is itself the signal
        // the interruption's cause is gone. The release flips `isInterrupted`,
        // which re-runs the gate through the normal path; the restart policy is
        // re-armed and the acquisition dedup cleared, because the user's action
        // is a trigger and grants one fresh attempt (the route it retries may
        // be the same one the interrupted stop released).
        NotificationCenter.default
            .publisher(for: Constants.Notifications.playbackStarted)
            .receive(on: DispatchQueue.main)
            .sink { @MainActor [weak self] _ in
                guard let self else { return }
                // A playback start acts only when a hold is behind it: either the
                // ended-without-resume hold is standing (the release flips
                // `isInterrupted`, re-running the gate synchronously), or another
                // emission already released it while this queued delivery waited
                // on main (the one-shot flag). With no hold at all a playback
                // start changes nothing, as on main: it must not re-arm a
                // withheld restart or clear a failed-start suppression, or every
                // tap on play would retry a failing device.
                let holdReleasedHere = self.interruptionHandler.consumeHoldReleasedByOtherEmission()
                guard self.interruptionHandler.endedWithoutResume || holdReleasedHere else { return }
                // A genuine trigger: re-arm, clear the start-failure and
                // attempted-route dedups. Under a real withhold
                // (`isArmed == false`) this is what clears it.
                self.restartPolicy.reArm()
                self.captureStartFailedInputUID = nil
                self.acquisitionAttemptedRoute = nil
                if self.interruptionHandler.endedWithoutResume {
                    // The hold is standing: the release flips `isInterrupted`,
                    // and the gate re-runs synchronously — the re-entrant
                    // delivery lands before this sink returns and must see the
                    // fresh restart budget.
                    self.interruptionHandler.releaseEndedWithoutResumeHold(releasedBy: "playback started")
                } else {
                    // The hold was already released by another emission (a
                    // route change or a condition source re-publishing while
                    // this queued delivery waited on main): nothing flips now,
                    // so ask the gate for a fresh evaluation with the re-armed
                    // budget.
                    self.gateReevaluation.send(())
                }
            }
            .store(in: &cancellables)
    }

    /// Applies one gate emission. Main-actor because it mutates service state and
    /// starts or stops capture; every caller establishes that before entering.
    @MainActor
    private func applyGate(_ gate: VoiceControlGate) {
        // A stale no-resume hold: the gate is still closed by the interruption,
        // but the interruption already ended without resume, and THIS emission is
        // an unrelated input change. Release the hold; the `isInterrupted` flip
        // re-runs the gate through the normal path. Re-entrant delivery lands
        // before the outer call returns, and the outer call then returns without
        // acting on its already-stale snapshot.
        if gate.posture.offReason == .audioSessionInterrupted,
           interruptionHandler.endedWithoutResume {
            interruptionHandler.releaseEndedWithoutResumeHold(
                releasedBy: "posture \(gatePosture) → \(gate.posture)"
            )
            // This emission, not a playback start, did the releasing: the queued
            // playback-start sink must still act on it (re-arm, clear dedups,
            // nudge the gate), or listening would never restart.
            interruptionHandler.recordHoldReleasedByOtherEmission()
            return
        }
        let previous = gateState
        gateState = gate.state
        gatePosture = gate.posture

        if gateDescription(previous) != gateDescription(gate.state) {
            FileLog.shared.addMessage("[VoicePipeline] Gate: \(gateDescription(previous)) → \(gateDescription(gate.state))")
        }
        // LABEL the diagnostic path (owner requirement): a simulator session that only reached
        // listening because the built-in microphone was admitted must never be mistaken for a
        // real isolated-microphone capture when reading logs.
        if DiagnosticMicOverride.isActive, gate.state.isListening,
           gate.posture.micExposure == .exposed || gate.posture.micExposure == .noMic {
            FileLog.shared.addMessage(
                "[VoicePipeline] \(DiagnosticMicOverride.logLabel): listening on the BUILT-IN "
                + "microphone. The route is genuinely Exposed; this exception exists so the "
                + "simulator can exercise capture. Device and Release are unaffected."
            )
        }

        guard !isStopping else { return }
        // The signature before this emission's own evaluation is what tells a
        // USER start from a silent one: the transitions this emission carries
        // are compared against it.
        let previousSignature = lastTriggerSignature
        // The trigger is evaluated BEFORE the transition is acted on: its
        // signature covers the posture this emission carries, and re-arming
        // here is what lets an `.off` transition caused by the user's own
        // device change proceed without spending the restart budget.
        let triggerFired = processRestartTriggers(posture: gate.posture)
        // The spec's cue rule (`voice-intents.md`): a listening session THE
        // USER STARTED cues; a capture that resumes after another app
        // releases audio, a route change, or a pipeline restart stays silent.
        // So the cue marks exactly: the first start after arming, voice
        // control turned back on, or listening regaining a context. A device
        // change or a conflict clearing is a RESUME even though it re-arms
        // the restart budget — the budget answers a different question.
        // A user cause can arrive on an emission that still shows the gate
        // off (the transition is consumed there, before the `.listening`
        // one), so latch it: it stays pending until a start spends it.
        if let previousSignature {
            if !previousSignature.enabledByUser, gate.posture.setup.enabledByUser.isAllowed {
                pendingUserStart = true
            }
            if !previousSignature.contextPresent, gate.posture.context != .none {
                pendingUserStart = true
            }
        }
        let userStarted = pendingUserStart || !hasStartedCaptureSinceArming
        let wasCapturing = isListening
        switch gate.state {
        case .off:
            // A stop caused by the user's own device change (headset unplug,
            // blocker clearing) is the trigger's doing, not an autonomous
            // capture fault: the trigger re-arms, and the budget is neither
            // spent nor a withhold logged.
            if !triggerFired {
                accountCaptureEnd(posture: gate.posture, wasCapturing: wasCapturing)
            } else {
                captureStartedAt = nil
            }
            stopCapture()
            // While restarts are withheld, no acquisition either: an
            // acquired-but-not-capturing external route would strand a
            // headset's playback on the narrowband HFP path. The trigger that
            // re-arms restarts re-enters this branch and acquires then.
            if restartPolicy.mayStart {
                // Closed by an active interruption: hold, do not acquire. An
                // acquisition launched now would (a) open an input route during a
                // phone call or Siri, and (b) burn the route's one-shot dedup, so
                // the legitimate re-acquisition after `ended` is skipped and
                // capture never comes back.
                if gate.posture.offReason != .audioSessionInterrupted {
                    considerAcquisition(for: gate.posture)
                }
            }
        case .listening(let mode):
            // While automatic restarts are withheld, a start here would be
            // an automatic restart: a genuine trigger re-armed the policy
            // above first, so a disarmed policy means no trigger has
            // arrived. Stay off until one does.
            if !isListening, !restartPolicy.mayStart {
                FileLog.shared.addMessage("[VoicePipeline] automatic restart withheld — waiting for a new trigger")
                logLifecycleTransition(posture: gate.posture, wasCapturing: wasCapturing)
                return
            }
            // The acquisition's own exposure flip publishes synchronously
            // from inside `acquireExternalInput`. Cancelling here would
            // abort the very task committing the route, and its later
            // cancellation check would clear the selection and drop capture.
            if !isAcquiring {
                cancelAcquisition()
            }
            // DIAGNOSTIC (Debug simulator only): the gate admits the built-in microphone
            // before any acquisition can run, so the session would never be made
            // input-capable and the built-in mic would have no usable route. Arm the
            // diagnostic acquisition on the same path the `.off` case uses. `isAcquiring`
            // marks the task so the resulting exposure flip cannot cancel it.
            if DiagnosticMicOverride.isActive,
               gate.posture.micExposure == .exposed || gate.posture.micExposure == .noMic {
                considerAcquisition(for: gate.posture)
            }
            if userStarted {
                start(in: mode)
                // The user's cause is spent only by a start that opened. A
                // failed start keeps it, so the gate's retry — the session
                // the user asked for — still cues.
                if isListening {
                    pendingUserStart = false
                }
            } else {
                startResumed(in: mode)
            }
        }
        logLifecycleTransition(posture: gate.posture, wasCapturing: wasCapturing)
    }

    /// Enqueues one utterance onto the serial routing chain — the single capture path for ASR
    /// callbacks AND for a dialog `new_command` value queued by a completing turn (spec 0443b70).
    /// `origin: nil` means "capture the live window at enqueue time"; a caller that already holds
    /// the dispatch origin (the draining turn) passes it so the re-processed command belongs to the
    /// same window it was spoken in.
    /// THE SHARED CAPTURE OPERATION (review 5fa6e007): the grace reads + `transcriptLock`
    /// listening check that `enqueueRoutingInput`'s capture phase performs. Production and the
    /// test control call THIS operation, so the control cannot drift from the structure it
    /// exercises. The grace reads happen BEFORE the lock (lock-order safety, review 4d474d80).
    func captureRoutingOrigin(utteranceId: String, speechEpoch: UInt64?) -> (admitted: Int?, retired: Bool, generation: Int, speechEpoch: UInt64?, listening: Bool)? {
        let admittedOrigin = gracePeriodSignal.admittedOriginForTurn(utteranceId: utteranceId)
        let retiredTurn = gracePeriodSignal.isRetiredTurn(utteranceId)
        let liveGeneration = gracePeriodSignal.currentGeneration()
        // TEST HOOK (review 92de14ea/47328768): fires AFTER the grace reads and BEFORE lock
        // acquisition — the exact window the fix owns. The hook may BLOCK: a control parks the
        // capture here while main runs stop, then releases. Nil in production.
        captureBeforeAcquisitionBarrierForTesting?()
        transcriptLock.lock()
        defer { transcriptLock.unlock() }
        guard isListening else { return nil }
        // The per-speech identity comes FROM THE INPUT, stamped by the engine at the
        // utterance's emission: the value its speech segment started under. A late result
        // (speech N's text arriving after onset N+1) still carries N; an utterance with no
        // speech segment carries nil and can never claim a failure's straggler window.
        return (admittedOrigin, retiredTurn, liveGeneration, speechEpoch, true)
    }

    /// TEST-only: barrier between the grace reads and lock acquisition. Nil in production.
    var captureBeforeAcquisitionBarrierForTesting: (() -> Void)?

    /// TEST-only: barrier between the capture's return and the nil-capture guard. Nil in production.
    var enqueueAfterCaptureForTesting: (() -> Void)?

    private func enqueueRoutingInput(
        _ input: IntentRoutingInput,
        captureContext: VoiceSharingCollector.CaptureContext? = nil,
        origin: Int? = nil,
        selection: CloudConversationSelection? = nil
    ) -> Bool {
            // LOCK-ORDER SAFETY (review 4d474d80): the grace-signal reads hop to main
            // synchronously when called off-main, while `stop()` takes `transcriptLock` ON main.
            // Holding `transcriptLock` across those reads is a lock-order cycle (off-main:
            // transcriptLock → main queue; on-main stop: main queue → transcriptLock). The
            // shared capture operation performs the reads before the lock — still at the
            // callback, never after the queue wait — and the lock then guards only the
            // listening check, epoch and chain.
            let capture = self.captureRoutingOrigin(utteranceId: input.utteranceId, speechEpoch: input.speechEpoch)
            // TEST-ONLY (review ece440bc): fires AFTER the capture returns and BEFORE the
            // nil-capture guard — the exact stop/restart window the guard owns. A control parks
            // the enqueue here and restarts the service, so the guard's refusal is exercised
            // against a lock-time listening check the restart has made true. Nil in production.
            enqueueAfterCaptureForTesting?()
            // REVIEW 47328768: a nil capture means the turn was ALREADY not listening at capture
            // time. Refuse immediately: falling through to the lock-time `isListening` check lets
            // a stop/restart between the two checks pass a callback whose origin reads never ran,
            // admitting a late turn with no origin at all.
            guard let capture else {
                return false
            }
            let admittedOrigin = capture.admitted
            let retiredTurn = capture.retired
            let liveGeneration = capture.generation
            let capturedSpeechEpoch = capture.speechEpoch
            self.transcriptLock.lock()
            // Drop late ASR callbacks that arrive after (or during) stop. (A stop after the
            // capture is still caught here: the capture only snapshots origin state, it does not
            // decide admission.)
            guard self.isListening else {
                self.transcriptLock.unlock()
                return false
            }
            let epoch = self.transcriptEpoch
            let previous = self.transcriptSerialTask
            // Capture the turn's origin and selection HERE, at the callback, before the Task is
            // created — not inside `handleRoutingInput`, which runs only after this Task has
            // awaited all previous work. A capture taken there is a capture taken after the queue
            // wait, which is the attribution error this exists to prevent: a turn that queued
            // behind earlier work would be stamped with whatever window is current by the time it
            // runs, and classified by the window state then rather than by what selected it.
            // The turn's OWN admitted origin when it has one — it was admitted before recognition,
            // so that is the window it belongs to even if an inactivity expiry has since advanced
            // the generation. Falling back to the live read keeps every other caller unchanged.
            // A turn whose admission was RETIRED (privacy/route) is refused outright: it must not
            // fall back to the live window, or a late completion could adopt a window that opened
            // after the retirement — the opposite of what retirement means.
            let capturedOrigin: Int?
            if let origin {
                capturedOrigin = origin
            } else if let admittedOrigin {
                capturedOrigin = admittedOrigin
            } else if retiredTurn {
                capturedOrigin = self.gracePeriodSignal.policyRefusedOrigin
            } else {
                capturedOrigin = liveGeneration
            }
            // The INPUT's own provenance, not a live read. `isActive` cannot tell a wake that
            // fired during grace from a follow-up inside the same grace — both arrive with grace
            // active — so the answer has to come from the gate decision that produced this input.
            let capturedSelection = selection ?? input.selection
            let collectorForAbandonment = self.contributionCollector
            let task = Task { [weak self] in
                defer { collectorForAbandonment?.finalizeDeferredCompletion(context: captureContext) }
                // THE terminal acknowledgement is unconditional: on every exit the input's task
                // reports HOW it ended, because "the queued input returned" is not the same claim as
                // "an action ran". A test can therefore await settlement instead of polling for an
                // absence. `onInputRoutingFinished` remains the separate, narrower signal that routing
                // was actually ATTEMPTED.
                // CAPTURED into this task'S OWN state before the first `await`: reading `self?.hook`
                // from the `defer` would let weak service lifetime silently lose the acknowledgement
                // on an exit that precedes the strong `self` binding — the exits taken when the chain
                // is cancelled or `self` is already gone. The hooks belong to the INVOCATION, so they
                // are bound to it here rather than re-read later.
                let notifyTerminal = self?.onInputTerminal
                let notifyFinished = self?.onInputRoutingFinished
                var terminal: InputTerminalOutcome = .dropped
                defer {
                    // No-queue: routing has returned for this input — every
                    // terminal outcome counts (a local call executed, a deferral
                    // committed, no_match, a drop), and the continuation-transfer
                    // exits count too, since the deferral IS the return. This ends
                    // the engine's recognition busy window; the answer and
                    // held-turn waits that follow cannot extend it.
                    // Idempotent FALLBACK: the in-band releases below fire where the
                    // router's result lands — for a local call after the action executes,
                    // for a deferral on commit, for a cloud route BEFORE the dial, for
                    // no_match and drops on the result. This covers the exits that never
                    // reach an in-band site: refusals, cancellations, suppressions.
                    self?.asrEngine.recognitionRoutingReturned(utteranceId: input.utteranceId)
                    // Every terminal outcome for this turn passes through here — routed, refused,
                    // cancelled or dropped — so this is where its eligibility reservation is
                    // released. Releasing exactly once, on the turn's own identity, is what stops a
                    // claim being honoured twice and keeps the reservation from outliving the work.
                    //
                    // A turn that ENQUEUED A CONTINUATION under its own identity (dialog
                    // `new_command`) is the exception: the continuation is a later link in this same
                    // serial chain and carries the same admitted capture, so ownership transfers to
                    // it rather than ending here. Releasing now would retire eligibility before the
                    // queued continuation claims it.
                    if self?.consumeContinuationEnqueued(input.utteranceId) == true {
                        // This link handed ownership on; the continuation released it when IT
                        // reached its own terminal outcome.
                    } else if terminal == .handedOffToFollowUpSubmission {
                        // RETAINED-FOLLOW-UP HANDOFF IS AN OWNERSHIP TRANSFER: the follow-up
                        // submitter is now
                        // the ONE execution path for this utterance, and it releases the
                        // reservation when it submits or discards. Releasing here would clear
                        // the wake fence BEFORE the predecessor settles, so a newer wake could
                        // no longer fence the follow-up: the queue link ending first, a wake
                        // second, the acknowledgement third would let a stale origin dispatch.
                    } else {
                        self?.gracePeriodSignal.releaseInFlightTurn(utteranceId: input.utteranceId)
                    }
                    if let notifyTerminal { Task { @MainActor in notifyTerminal(input, terminal) } }
                    if terminal == .routed, let notifyFinished {
                        Task { @MainActor in notifyFinished(input) }
                    }
                }
                // EAGER BARGE-IN, AHEAD OF THE SERIAL QUEUE (spec e38a790a, reviewer bea7a291).
                //
                // The contract requires the `interrupt` frame "while the prior socket remains
                // open" (`9e309cc1` → Interruption). This turn's DISPATCH cannot run until
                // `previous` finishes, and by then the predecessor's socket is closed — so routing
                // this turn first makes barge-in unreachable in production. The interruption steps
                // therefore run HERE, at admission, while the predecessor is still live: stop local
                // output, send at most one interrupt, retain the complete utterance. Only the
                // INTERRUPTION moves ahead of the queue; classification and execution below stay
                // serial, and the retained follow-up is submitted only after the acknowledgement.
                //
                // Fired from the chain's own task so the capture/ordering guarantees above are
                // unchanged. Echo rejection and gate ownership were already applied at admission.
                // REVALIDATE BEFORE ANY EAGER EFFECT (reviewer b36c8ab1 item 3). The eager
                // interruption stops playback and sends on the live predecessor's socket — real,
                // externally visible effects. The staleness guard below only runs after the queue
                // wait, so a service that stopped, restarted, or retired this capture in between
                // would have already stopped the user's audio and interrupted a turn for an input
                // that is then rejected. The same check that gates the dispatch therefore gates
                // the eager step, using the SAME window identity captured at admission.
                // The EAGER step's fence: a wake does not change the
                // capture epoch, so the fence is checked BESIDE it. A fenced utterance must not
                // stop shared audio, interrupt the live turn, or take the follow-up hold.
                let supersededForEagerEffect: Bool = {
                    guard let self else { return false }
                    return self.gracePeriodSignal.isTurnSuperseded(utteranceId: input.utteranceId, origin: capturedOrigin)
                }()
                let stillOwnedForEagerEffect =
                    (self?.isCaptureStillCurrent(epoch: epoch) ?? false) && !supersededForEagerEffect
                var retainedByInterruption = false
                if stillOwnedForEagerEffect {
                    retainedByInterruption = await self?.emitEagerBargeInIfNeeded(
                        for: input,
                        origin: capturedOrigin,
                        selection: capturedSelection,
                        epoch: epoch
                    ) ?? false
                }
                // EXPLICIT OWNERSHIP TRANSFER (reviewer ca629c34). If the eager step retained this
                // utterance for an interruption, the FOLLOW-UP SUBMITTER is the one execution path
                // for it: it submits the same complete admitted input, with its provenance, once
                // the predecessor settles. This queued link must therefore end HERE — before
                // classification, not merely lose a race at dispatch time.
                //
                // Leaving it to run and be refused downstream is what the previous revision did:
                // the executor's admission dedup caught the second owner, so the wire saw one
                // submission, but two executions were still attempted and single submission was a
                // property of dedup rather than of ownership. Retiring the link here makes the
                // transfer explicit and removes the duplicate attempt entirely.
                if retainedByInterruption {
                    terminal = .handedOffToFollowUpSubmission
                    return
                }

                await previous?.value
                // This capture was handed to THIS task. If the task is abandoned while queued behind
                // its predecessor, it still owns the record and must release it, or the capture never
                // publishes. Reported as cancelled, because that is what happened.
                func abandonCapture(_ collector: VoiceSharingCollector?) {
                    guard let captureContext, let collector else { return }
                    collector.engineReported(
                        stage: "execution",
                        outcome: .init(state: "cancelled", reason: "cancelled_by_user"),
                        context: captureContext)
                    collector.finalizeDeferredCompletion(context: captureContext)
                }
                guard !Task.isCancelled else {
                    abandonCapture(self?.contributionCollector ?? collectorForAbandonment)
                    return
                }
                guard let self else {
                    // The service itself was released. The collector captured above can still report and
                    // release the record on its behalf.
                    abandonCapture(collectorForAbandonment)
                    return
                }
                self.transcriptLock.lock()
                let stillCurrent = self.isListening && self.transcriptEpoch == epoch
                self.transcriptLock.unlock()
                guard stillCurrent else { return }
                // Held here — after the staleness guard, before classification/execution — so a test
                // can retire this input's window while it waits. Nil in production.
                //
                // THROWING: a barrier that refuses must STOP this chain. A non-throwing barrier could
                // only return from the closure, and routing would resume immediately below, so a
                // cancelled input would still be routed.
                if let barrier = self.testInputBarrier {
                    self.onInputBarrierSettled?(input, .arrived)
                    do {
                        try await barrier(input)
                    } catch is CancellationError {
                        self.onInputBarrierSettled?(input, .cancelled)
                        terminal = .barrierCancelled
                        return
                    } catch {
                        self.onInputBarrierSettled?(input, .refused)
                        terminal = .barrierRefused
                        return
                    }
                }
                // The observer for THIS input, resolved here so no shared slot is involved.
                let parsedObserver = self.parsedIntentObserverFactory?(input)
                // The dispatch seam for THIS input, resolved here so no shared slot is involved.
                let preparedObserver = self.preparedObserverFactory?(input)
                terminal = await self.handleRoutingInput(
                    input,
                    captureContext: captureContext,
                    origin: capturedOrigin,
                    selection: capturedSelection,
                    speechEpoch: capturedSpeechEpoch,
                    preparedObserver: preparedObserver,
                    parsedIntentObserver: parsedObserver
                )
            }
            self.transcriptSerialTask = task
            self.transcriptLock.unlock()
            return true
    }

    /// Trigger the sink's eager barge-in for this input, unless it is not a barge-in.
    ///
    /// Deliberately narrow: it only asks the sink to interrupt the live predecessor and retain this
    /// utterance. It does not classify, execute, or submit anything — those stay on the serial
    /// chain. An input that is not interrupting a live turn costs one state check.
    /// Whether the capture that admitted this turn is still current.
    ///
    /// Deliberately the SAME test the dispatch uses after the queue wait, factored out so the eager
    /// step cannot drift from it. A turn whose window has ended must produce no effects at all.
    private func isCaptureStillCurrent(epoch: UInt64) -> Bool {
        transcriptLock.lock()
        defer { transcriptLock.unlock() }
        return isListening && transcriptEpoch == epoch
    }

    /// Trigger the sink's eager barge-in for this input.
    ///
    /// Carries the admitted provenance (reviewer b36c8ab1 item 3): the interruption belongs to the
    /// window that accepted the capture, not to whichever window is live when the step runs.
    /// Run the interruption steps for an input that may barge in. Returns whether the input was
    /// RETAINED for follow-up submission, which transfers its execution to the bridge.
    private func emitEagerBargeInIfNeeded(
        for input: IntentRoutingInput,
        origin: Int?,
        selection: CloudConversationSelection?,
        epoch: UInt64
    ) async -> Bool {
        guard input.utteranceId != nil else { return false }
        // Only an input that will actually be routed can barge in; a blank or wake-only capture is
        // a session start, not speech over an answer.
        guard case .route = RouteInputEligibilityPolicy.decide(transcript: input.routerTranscript)
        else { return false }
        // The retained record carries the COMPLETE admitted input — including the selection this
        // capture was admitted under — because the follow-up submitter reconstructs its submission
        // from it, not from whatever is live later.
        let interrupted = await cloudRouteSink?.emitBargeIn(
            request: input.routerTranscript,
            utteranceId: input.utteranceId,
            origin: origin,
            selection: selection ?? input.selection,
            sourceTranscript: input.sourceTranscript,
            sourceLanguage: input.sourceLanguage,
            translationKind: input.translationKind,
            latency: input.latency,
            // The window this capture was ADMITTED under, carried to the effect boundary
            // (reviewer c38ff4ba item 3). A service stop/restart between the caller's check and
            // the main-actor hop is otherwise invisible: the sink would interrupt on behalf of a
            // capture whose window has already ended.
            validatingEpoch: epoch,
            isEpochStillCurrent: { [weak self] epoch in self?.isCaptureStillCurrent(epoch: epoch) ?? false }
        )
        return interrupted != nil
    }

    /// Wires the ASR/router callbacks (the pre-existing registration block, now a named step).
    private func wireAsrCallbacks() {
        // ONE operation: the enqueue itself reports whether it ACCEPTED the input. A separate
        // precheck would be a different operation from the one that takes ownership, so a stop
        // landing between them would reject the enqueue with nobody left to release the turn.
        asrEngine.onRoutingInputWithContext = { [weak self] input, captureContext in
            self?.enqueueRoutingInput(input, captureContext: captureContext, origin: nil) ?? false
        }

        // BARGE-IN AT ONSET (cloud-assistant.md → Interruption): genuine speech over a playing
        // cloud answer stops it immediately — before recognition, before routing, whatever the
        // utterance later turns out to be. The audio-thread callback hops to main (a real hop:
        // the sink is main-actor) where the sink decides whether anything is audible.
        asrEngine.onGenuineSpeechOnset = { [weak self] onsetSpeechEpoch in
            DispatchQueue.main.async {
                guard let self else { return }
                // The per-speech identity of the speech IN PROGRESS: bumped on every genuine
                // onset, so a false onset and later speech in the SAME session are different
                // captures. The sink records it against the turn this onset interrupted, and
                // the utterance this speech becomes carries the same value, so the sink can
                // identify a straggler of that supersession if the interrupted turn reports
                // its own failure.
                // The identity is the engine's: the segment whose start raised this onset
                // already minted its epoch, and the utterance that segment emits will carry
                // the same value - so the sink's straggler check and the stamped intents
                // key on ONE identity per speech, with no matching on the service side.
                self.cloudRouteSink?.stopOutputForSpeechOnset(
                    captureEpoch: onsetSpeechEpoch
                )
            }
        }
        asrEngine.onWakeWordDetected = { [weak self] in
            // A FRESH WAKE STARTS A NEW CONVERSATION, ending the previous one: a pending
            // confirmation belongs to the conversation that ended with it.
            self?.cancelPendingConfirmation(reason: "new_wake")
            self?.gracePeriodSignal.onWakeWordDetected()
            Task { @MainActor in
                self?.audioRenderer.playEarcon(.wakeWord)
                // Setup's step 3 listens for the name so the step can confirm it and move on;
                // nothing past the wake word runs during setup.
                NotificationCenter.postOnMainThread(notification: .onboardingWakeWordHeard)
            }
        }
        // Trailing silence on an addressed utterance is when the connection should open: the user
        // appears to have finished, the endpoint has not fired, so the handshake overlaps the
        // remaining wait instead of following it. Opening at the wake decision would be too late —
        // that decision happens after the endpoint. The turn reuses the connection if it is still
        // fresh and replaces it silently if not, so opening early can never cost correctness.
        // The tag identifies THIS connection and is returned synchronously so the segmenter can
        // carry it with the utterance. The tag is minted HERE, off-main, because that is where
        // this runs (audio thread): minting needs no actor. The open itself touches the sink, so
        // it hops to main — a real hop, not `assumeIsolated`, which does not switch executors and
        // would trap when called from the audio thread.
        asrEngine.onAddressedTrailingSilenceBegan = { [weak self] in
            guard let self else { return nil }
            let tag = CloudRouteSink.mintEarlyConnectionTag()
            DispatchQueue.main.async {
                self.executor.beginEarlyCloudConnection(tag: tag)
            }
            return tag
        }
        // A turn is ADMITTED the moment the engine has settled its window origin and before the
        // backend wait, so a slow (cold-start) recognition cannot let the deadline retire it
        // (spec voice-control-core.md:270). Recorded against the turn's own id, and released on
        // its terminal outcome below, so eligibility lasts exactly as long as the work is live.
        asrEngine.onTurnAdmitted = { [weak self] utteranceId, origin, earlyConnectionTag, speechEndedAt, endpointDecisionAt in
            guard let self else { return }
            self.gracePeriodSignal.admitInFlightTurn(utteranceId: utteranceId, origin: origin)
            // Pin the connection to this utterance at the first instant its identity exists, so
            // this turn's cloud route may take it and any other utterance is refused it. A real
            // hop: this runs on whatever thread the engine's task is on.
            guard let tag = earlyConnectionTag else { return }
            DispatchQueue.main.async {
                self.executor.claimEarlyCloudConnection(tag: tag, utteranceId: utteranceId)
            }
        }
        // A turn that leaves the engine without reaching routing (backend failure, wake-only,
        // empty/non-content transcript, translation failure, cancellation) releases its own
        // reservation here, so it cannot leak for the life of the process.
        asrEngine.onTurnReleased = { [weak self] utteranceId, earlyConnectionTag in
            guard let self else { return }
            self.gracePeriodSignal.releaseInFlightTurn(utteranceId: utteranceId)
            guard let tag = earlyConnectionTag else { return }
            // The turn left the engine without reaching routing, so the connection it opened will
            // never be used. Close it — fenced by the tag it carries, so a drop that arrives after
            // a successor opened leaves the successor's socket alone.
            DispatchQueue.main.async {
                self.executor.discardEarlyCloudConnection(tag: tag, reason: "turn released without routing")
            }
        }
        // Silent by contract: a wake-only capture is the user opening a session,
        // not a failed question, so it plays nothing. The "command not understood"
        // earcon covers what we could not understand — it is not the opening.
        // (`onWakeOnly` takes no arguments; a listener is registered rather than
        // left nil so the intent is visible at the call site.)
        asrEngine.onWakeOnly = {}
        asrEngine.onUnroutable = { [weak self] in
            Task { @MainActor in self?.audioRenderer.playEarcon(.error) }
        }

        asrEngine.onStageTiming = { [weak self] timing in
            self?.latestStageTiming = timing
        }
        // The segmentation fault must reach something outside the audio component. Recording it
        // here makes the interruption inspectable (a listener such as the UI can read
        // `latestSegmentationFault`) and logs it alongside the other pipeline state, rather than
        // leaving it as a flag private to the segmenter with no observer.
        asrEngine.onSegmentationFaultRecovered = { [weak self] in
            self?.segmentationFault = nil
        }
        // The interruption has to reach the user, not just a log. Published state alone leaves the
        // silence unexplained, so this follows the product's existing feedback pattern: the same
        // error earcon already used when a capture could not be turned into a request.
        asrEngine.onSegmentationFault = { [weak self] fault in
            Task { @MainActor in self?.presentSegmentationFault(fault) }
        }
        // The engine died with no route change and no user action (engine
        // reconfiguration or a media-services reset). Without this the tap
        // goes silent and nothing accounts the end: no gate emission fires
        // (route and exposure are unchanged), so the bounded restart rule
        // never sees the death and listening stays dead. Accounted as an
        // AUTONOMOUS end — the same class as a capture fault, never a user
        // stop — with the restart re-entering the still-listening gate.
        asrEngine.onCaptureInterrupted = { [weak self] reason, session in
            Task { @MainActor in self?.captureInterrupted(reason: reason, session: session) }
        }
        intentRouter.onMetrics = { [weak self] metrics in
            self?.latestRouterMetrics = metrics
        }

        checkIntentRouterReady()

        // The router check is a ONE-SHOT disk read (`VoiceModelGate.installedState`), and it ran
        // above while the launch download was still going: a fresh install records
        // `router_not_ready` and nothing would ever ask again, so voice stayed dead until the
        // app was killed. The download's ready event re-runs the check (and the backend preload,
        // whose failed attempt cleared itself) so voice works in the same process as the
        // download — including after the language offer started a plan.
        NotificationCenter.default.publisher(for: .onboardingModelsReady)
            .sink { [weak self] _ in
                Task { @MainActor in self?.modelsBecameReady() }
            }
            .store(in: &cancellables)
    }

    /// The launch download reached Ready after this service armed: run the router check again
    /// (it only ever failed because the files were still downloading) and kick the backend
    /// preload. No-op when the router already engaged — re-running would re-publish `.allowed`
    /// for nothing.
    @MainActor
    private func modelsBecameReady() {
        // The UNMASKED readiness: on step 3 `setup.modelsReady` reads `.allowed` through the
        // step-3 listening exception even while the download is unfinished, so guarding on it
        // would skip the re-check and leave the session routerless until relaunch.
        guard !conditionMonitor.rawModelsReady.isAllowed else { return }
        FileLog.shared.addMessage("[VoicePipeline] Models ready — checking the intent router again")
        asrEngine.preloadBackend()
        checkIntentRouterReady()
    }

    /// Single-flight LFM load — one task even if startIfAllowed were re-entered.
    /// Main-actor: `updateModelsReady` publishes `$setup`, which the gate chain
    /// reads on main, so this producer must reach main like the others rather
    /// than writing from the cooperative pool after `ensureReady()` resumes.
    ///
    /// Capture the ROUTER, not `self`, across the download. `guard let self` above an `await`
    /// keeps the whole service alive for as long as the model fetch takes — on a cold cache that
    /// outlives `stop()`, so a stopped service could not deallocate until the download finished.
    /// The router is what the await actually needs; everything after it re-binds weakly and does
    /// nothing if the service is gone. The download itself is deliberately NOT cancelled: it is
    /// single-flight and shared, so cancelling it would penalise the next start.
    private func checkIntentRouterReady() {
        intentRouterReadyTask?.cancel()
        let router = intentRouter
        intentRouterReadyTask = Task { @MainActor [weak self] in
            let result = await router.ensureReady()
            guard let self else { return }
            switch result {
            case .success:
                FileLog.shared.addMessage("[VoicePipeline] Intent router ready")
                await self.reportModelsReady(routerReady: true)
            case .failure(let error):
                FileLog.shared.addMessage("[VoicePipeline] Intent router FAILED: \(error)")
                // A router that cannot engage must block capture rather than
                // silently returning no intent for every transcript.
                self.conditionMonitor.updateModelsReady(.blocked(reason: "router_not_ready"))
            }
        }
    }

    /// The models are verified: publish the condition the gate reads. On a phone whose speech
    /// is not English the translation model is part of that readiness — voice stays blocked and
    /// Settings shows "Needs <language> translation" until it is installed.
    @MainActor
    private func reportModelsReady(routerReady: Bool) async {
        guard routerReady else {
            conditionMonitor.updateModelsReady(.blocked(reason: "router_not_ready"))
            return
        }
        let language = voiceLanguage()
        if TranslationModel.blocksVoice(languageCode: language, installed: await translationReady(language)) {
            FileLog.shared.addMessage("[VoicePipeline] Translation model missing for \(language) — voice blocked")
            conditionMonitor.updateModelsReady(.blocked(reason: TranslationModel.notInstalledReason))
            return
        }
        conditionMonitor.updateModelsReady(.allowed)
    }

    /// The translation model may have been installed since the last check — Apple's sheet
    /// finished, or the person installed it in system Settings and came back. Run the check
    /// again (only while the translation model is what blocks readiness, so a blocked
    /// `router_not_ready` is not re-run on every foreground).
    @MainActor
    func translationModelChanged() {
        guard case .blocked(let reason) = conditionMonitor.setup.modelsReady,
              reason == TranslationModel.notInstalledReason else { return }
        checkIntentRouterReady()
    }

    @MainActor
    private func start(in mode: ListeningMode) {
        guard !isListening else {
            if listeningMode != mode {
                FileLog.shared.addMessage("[VoicePipeline] mode updated to \(mode)")
                listeningMode = mode
                asrEngine.listeningMode = mode
            }
            return
        }
        FileLog.shared.addMessage("[VoicePipeline] start listening (\(mode))")
        asrEngine.listeningMode = mode
        guard asrEngine.start() else {
            // Capture failed to start (configure/engine error). Reporting
            // listening would retain the acquired external route with no
            // capture running, so release it and stay off. Remember which
            // external device failed: its release reverts the live route to the
            // built-in mic, which must not be mistaken for a device change that
            // re-arms acquisition for the same device.
            FileLog.shared.addMessage("[VoicePipeline] capture start failed — releasing acquired route")
            captureStartFailedInputUID = routeMonitor.currentExternalInputUID
                ?? routeMonitor.lastAcquisitionTargetUID
            routeMonitor.releaseAcquiredExternalInput(sessionInUseByPlayback: isPlaybackActive())
            // A restart attempt that cannot start withholds further automatic
            // restarts (`ran_ms` 0: it never ran).
            if let withhold = restartPolicy.restartStartFailed(), case .withhold(let ranMs) = withhold {
                lifecycleLogger.withheldRestart(
                    reasons: ["capture_failure"],
                    ranMs: ranMs,
                    posture: gatePosture,
                    route: routeDescription()
                )
            }
            return
        }
        isListening = true
        listeningMode = mode
        captureStartedAt = Date()
        hasStartedCaptureSinceArming = true
        restartPolicy.captureStarted()
        if mode == .wakeWord, !startingSilently {
            audioRenderer.playEarcon(.listeningStart)
        }
    }

    @MainActor
    func stop() {
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        cancelAcquisition()
        stopCapture()
    }

    @MainActor
    private func stopCapture(releaseAcquiredInput: Bool = true) {
        guard isListening else { return }
        FileLog.shared.addMessage("[VoicePipeline] stop listening")
        // Keeping the acquisition also keeps the session it was made on: the
        // capture's own teardown restores `.playback`, which exposes no
        // inputs — the same loss as releasing the route.
        asrEngine.stop(keepSession: !releaseAcquiredInput)
        isListening = false
        audioRenderer.release()
        transcriptLock.lock()
        transcriptEpoch &+= 1
        transcriptSerialTask?.cancel()
        transcriptSerialTask = nil
        transcriptLock.unlock()
        // An active capture stop ends the acquired external-input route. Release
        // the preferred input acquisition selected and deactivate only a session
        // acquisition itself activated, re-checking live playback ownership so a
        // session playback holds is never stopped.
        // A restart in flight keeps its acquisition: the release would flip
        // exposure to `.noMic` inline, while nothing can react to that
        // emission (`isStopping`), and the restart would then find a gate it
        // cannot re-enter.
        if releaseAcquiredInput {
            routeMonitor.releaseAcquiredExternalInput(sessionInUseByPlayback: isPlaybackActive())
        }
    }

    /// Compatibility wrapper for tests that still pass a bare English transcript.
    func handleTranscript(_ transcript: String, utteranceId: String) async {
        await handleRoutingInput(.english(transcript: transcript, utteranceId: utteranceId))
    }

    /// - Parameters:
    /// - origin: the grace-window generation captured at the CALLBACK, before this turn queued.
    /// Not read here: by the time this runs, earlier work has completed and the window may
    /// have moved on.
    /// - selection: what selected the turn, captured at the same moment and for the same
    /// reason.
    /// Produces a PARSED-INTENT observer FOR A SPECIFIC input, so the observation is invocation-local:
    /// the callback returns a fresh observer per input rather than every dispatch writing into one
    /// shared slot, which would let an overlapping turn overwrite another's observed intent.
    /// Nil in production.
    private let parsedIntentObserverFactory: (@Sendable (IntentRoutingInput) -> ParsedIntentObserver?)?
    private let preparedObserverFactory: (@Sendable (IntentRoutingInput) -> CloudRouteSink.PreparedObserver?)?

    /// Reports the intent the ROUTER parsed for a dispatch, before the executor runs it. Invocation
    /// local and carried on the call, like `preparedObserver`: a sink- or service-wide slot would let
    /// an overlapping dispatch overwrite another's observed intent, so the assertion could be made
    /// against the wrong turn.
    typealias ParsedIntentObserver = @MainActor (any VoiceIntent) -> Void

    /// Submit the follow-up an interruption acknowledgement released
    /// (`cloud-assistant.md` → Interruption).
    ///
    /// The contract's rule is precise and this follows it literally: after the prior turn's
    /// terminal acknowledgment the retained utterance is submitted ONCE, on its OWN socket, as a
    /// new turn. It is not submitted inline from inside the settling turn (that would ride the old
    /// socket, which the contract forbids), and it is never retried — the acknowledgement is the
    /// only trigger, and `takeReleasedInterruptionFollowUp` hands it out exactly once.
    ///
    /// The utterance keeps its own admitted identity and origin from when the user spoke it, so
    /// admission, conversation continuation and rendering all treat it as the user's real
    /// utterance rather than a synthetic one.
    private func submitRetainedFollowUpIfAny() async {
        // The sink's read-and-clear is main-actor isolated (its state is the sink's), so the take
        // hops there rather than reading across the actor.
        let released = await MainActor.run { executor.takeReleasedInterruptionFollowUp() }
        if let released {
            VoiceControlTestObservers.followUpTaken?(
                "\(released.utteranceId)@origin\(released.origin.map(String.init) ?? "n")"
            )
        }
        guard let released else { return }
        FileLog.shared.addMessage(
            "[VoicePipeline] submitting retained follow-up \(released.utteranceId) on its own socket"
        )
        // THE COMPLETE ADMITTED INPUT, with the provenance it was admitted under — not a
        // reconstructed turn with a live default selection (reviewer ca629c34).
        await handleRoutingInput(
            IntentRoutingInput(
                sourceTranscript: released.sourceTranscript,
                sourceLanguage: released.sourceLanguage,
                routerTranscript: released.request,
                translationKind: released.translationKind ?? .none,
                selection: released.selection,
                utteranceId: released.utteranceId,
                latency: released.latency
            ),
            origin: released.origin,
            selection: released.selection
        )
        // THE BRIDGE ENDS THE OWNERSHIP TRANSFER: the hand-off skipped the
        // queue link's release, so the bridge releases the reservation exactly once when the
        // submission settles — success, silent stale drop, or any other terminal. The
        // suppression/failed-send discards release through the interruption state's hook.
        gracePeriodSignal.releaseInFlightTurn(utteranceId: released.utteranceId)
    }

    /// Returns the actual routing disposition, distinguishing capture loss from interruption suppression.
    @discardableResult
    private static func settledDisposition(
        for outcome: VoiceSharingContributionEncoder.StageOutcome
    ) -> String {
        switch outcome.state {
        case "failed": return "failed"
        // `completed` is stated only by a sink-side structured fact (none exists yet — the
        // presentation-inference that briefly produced it was withdrawn, ). The
        // mapping stays correct for when real sink facts arrive.
        case "completed": return "executed"
        // `unknown` cannot claim a disposition either: the turn finished, but what became of it was not
        // observed, so the routing verdict stays honest about that rather than guessing.
        case "unknown": return "pending"
        default: return "refused"
        }
    }

    #if DEBUG
    /// Test seam: put the service in the listening state the routing branches require, without starting
    /// audio. Only the flag moves — no route, no capture, no wake detector.
    func enterListeningStateForTesting() {
        isListening = true
    }
    #endif

    #if DEBUG

    static func settledDispositionForTesting(
        _ outcome: VoiceSharingContributionEncoder.StageOutcome) -> String {
        settledDisposition(for: outcome)
    }
    #endif

    /// Reports BOTH stages for a turn that reached the executor. Routing's disposition is corrected
    /// from `pending` to its terminal value, which is why it is reported a second time. The
    /// execution stage carries the EXECUTOR'S OWN structured verdict — not a response-derived
    /// classification (spec: the record must state what execution concluded, and the executor is
    /// the decision site).
    private func reportExecution(
        _ outcome: VoiceSharingContributionEncoder.StageOutcome,
        captureContext: VoiceSharingCollector.CaptureContext?,
        predictedIntent: String? = nil,
        predictedTool: String? = nil
    ) {
        let verdict = Self.settledDisposition(for: outcome)
        contributionCollector?.engineReported(
            stage: "routing",
            outcome: .init(state: "completed", reason: nil,
                           routingDisposition: verdict,
                           predictedIntent: predictedIntent,
                           predictedTool: predictedTool),
            context: captureContext)
        // The executor's own verdict, from the same decision the disposition derives from the
        // `outcome` member states what execution concluded, not what was presented. The WIRE enum
        // is {success, failure, refused, cancelled} and the mapping lives on the encoder (applied
        // centrally in the collector too): routing's disposition tokens (failed/executed/pending/
        // refused) are a DIFFERENT vocabulary and must never leak into this member (reviewer
        // 39ac0771, server fixture refusal).
        // A turn the executor ran but could not conclude has no verdict to state. "Nothing" is not a
        // permitted way to say that: the record would carry an executed turn with no outcome at all,
        // which reads as a gap rather than the honest `unknown`/`observation_unavailable` the encoder
        // already uses for a stage it was never told about. The substitution is owed ONLY to a
        // verdict that itself states nothing (`state == "unknown"`): an observed not_run — the sink's
        // declined `precondition_failed` — is a fact about the turn, and collapsing it into
        // "unobserved" would discard what the executor actually decided (reviewer/spec, bot round on
        // 41859c63d). Its outcome member stays absent: not_run has no wire token.
        let wireVerdict = VoiceSharingContributionEncoder.StageOutcome.wireExecutionOutcome(for: outcome)
        let statesNothing = outcome.state == "unknown"
        contributionCollector?.engineReported(
            stage: "execution",
            outcome: .init(state: statesNothing ? "unknown" : outcome.state,
                           reason: statesNothing ? "observation_unavailable" : outcome.reason,
                           text: outcome.text, decision: outcome.decision,
                           translatedText: outcome.translatedText,
                           targetLanguage: outcome.targetLanguage,
                           routingDisposition: outcome.routingDisposition,
                           outcome: wireVerdict),
            context: captureContext)
    }

    /// FINDING a7dfe013 #3: this method took ownership of the deferred record and could return
    /// without reporting. A capture left owned-but-unreported never publishes, so every early exit
    /// must SETTLE it — cancelled if the turn was abandoned, else with whatever is true of that exit.
    private func settleOwnedCapture(
        _ context: VoiceSharingCollector.CaptureContext?,
        cancelled: Bool,
        reason: String?
    ) {
        guard let context else { return }
        contributionCollector?.engineReported(
            stage: "execution",
            outcome: .init(state: cancelled ? "cancelled" : "not_run", reason: reason),
            context: context)
    }

    func handleRoutingInput(
        _ input: IntentRoutingInput,
        captureContext: VoiceSharingCollector.CaptureContext? = nil,
        origin: Int? = nil,
        selection: CloudConversationSelection? = nil,
        speechEpoch: UInt64? = nil,
        preparedObserver: CloudRouteSink.PreparedObserver? = nil,
        parsedIntentObserver: ParsedIntentObserver? = nil
    ) async -> InputTerminalOutcome {
        defer { contributionCollector?.finalizeDeferredCompletion(context: captureContext) }
        // Belt-and-suspenders with the epoch check in the serial chain: an
        // in-flight classify must not execute after capture has stopped.
        guard isListening else { return .dropped }
        // A REFUSED interruption suppresses its utterance (cloud-assistant.md → Interruption).
        // The barge-in was emitted eagerly at admission, so its turn is already queued here.
        // After a refusal the contract forbids submitting it, so this turn must not reach the
        // wire: check the suppression the refusal recorded before doing any work.
        let utteranceId = input.utteranceId
        // Checked at entry AND again immediately before dispatch: the refusal terminal can land
        // while this turn is still queued or classifying, which is exactly the ordering measured
        // here (B entered, A's refusal arrived 110ms later).
        if await MainActor.run(body: {
            cloudRouteSink?.isSuppressed(utteranceId) ?? false
        }) {
            FileLog.shared.addMessage(
                "[VoicePipeline] suppressed utterance \(utteranceId) — its interruption was refused"
            )
            return .suppressedByInterruption
        }
        let transcript = input.routerTranscript
        // Whether a pending confirmation was live when this utterance arrived: the routing rule
        // below keys on it (a preempting local control cancels the flow), so it is read once here
        // rather than after classification, which awaits MainActor.run and could interleave. The
        // store is read-only state guarded by its own lock; no sink hop is needed.
        let pendingConfirmationsAtEntry = pendingConfirmations?.current()

        let capturedOrigin = origin
        // The per-speech identity this utterance's speech ran under: the identity the sink uses
        // to recognise a straggler of a supersession whose failure already rendered. The value
        // comes from the INPUT, stamped by the engine at the utterance's emission - the value
        // its segment started under. Nil when the utterance had no speech segment (a wake-word
        // or locally initiated turn): nothing to match, and it can never claim a window.
        let inputCaptureEpoch: UInt64? = speechEpoch
        // The INPUT's own provenance, falling back to the parameter. The parameter exists for the
        // serial-callback path, which captures before queuing; but a caller that stamps the input
        // which is where the gate decision actually lands — had its provenance SILENTLY
        // DISCARDED here, so the turn fell through to the sink's live-state provider.
        let capturedSelection = selection ?? input.selection

        // A bare wake is not a question: neither routed nor escalated, and it must
        // not spend the window's one dispatch. Without per-token timestamps ASR
        // keeps the wake phrase in the transcript, so this is where that case is
        // caught rather than by the trimmer, which cannot recover the tokens it
        // never had.
        switch RouteInputEligibilityPolicy.decide(transcript: transcript) {
        case .blank, .silentSessionStart:
            // Silent by contract and *before* classification: a wake-only or blank
            // capture is the start of a session (or nothing at all), not a failed
            // question. Letting it reach `.none` would count it as an unclassified
            // turn and eventually play the error earcon — the outcome the silent
            // rule forbids.
            FileLog.shared.addMessage(
                "[VoicePipeline] session-start capture — not routed, silent"
            )
            // The record still closes honestly: routing and execution did not run, and the
            // app owns that decision. A wake-only capture states the enumerated `wake_only`
            // reason; a blank capture never dispatched anything at all.
            let skipReason = RouteInputEligibilityPolicy.decide(transcript: transcript) == .silentSessionStart
                ? VoiceSharingCollector.wakeOnlySkipReason
                : VoiceSharingCollector.notDispatchedReason
            for stage in ["routing", "execution"] {
                contributionCollector?.engineReported(
                    stage: stage,
                    outcome: .init(state: "not_run", reason: skipReason),
                    context: captureContext)
            }
            return .routed
        case .route:
            break
        }
        let result = intentRouter.classify(input: input) { [weak contributionCollector] identity in
            contributionCollector?.engineUsedModel(slot: "router", reference: identity, context: captureContext)
        }
        // Snapshot before recording: `recordPipelineLatency` consumes and clears
        // `latestRouterMetrics`, and the escalation policy must read *this* turn's
        // reason rather than nil — a cleared reason escalates even the reasons that
        // must stay local (PR #23 review).
        let turnMetrics = latestRouterMetrics
        recordPipelineLatency(transcript: transcript)

        switch result {
        case .intent(let rawIntent):
            // THE raw classifier result, observed before the stamping below reconstructs the intent.
            // Firing this after the stamp would assert the reconstructed dispatch intent instead of
            // what the router actually classified, which is the point of the observation.
            await MainActor.run { parsedIntentObserver?(rawIntent) }
            // A PENDING CONFIRMATION AND A CONFIDENT LOCAL CONTROL (voice-intents.md > Multi-turn
            // and Confirmation): while a confirmation is pending, the router still classifies
            // each utterance. A confidently-mapped local control that is NOT a pending answer
            // phrase preempts the pending flow and CANCELS it — the cancelled flow cannot later
            // execute from a stale reply. A pending answer phrase (in English routing text) is
            // never a preemption: it goes to the cloud with `pending_confirmation`, where the
            // cloud decides whether it confirms, denies, cancels or is a new command. A cloud
            // route intent is not a local control either, so it goes to the cloud as usual.
            //
            // ADDRESSED ONLY (reviewer 099e02a9): the rule applies to speech that is addressed
            // to the app — a wake, or a follow-up inside the window — which the gate records as
            // the input's `selection`. Unaddressed room speech is never dispatched just because
            // a confirmation is pending, and never preempts it: with no captured selection the
            // pending flow is left exactly as it was and the utterance routes as it would have.
            let addressedAtEntry = capturedSelection != nil
            var localIntent = rawIntent
            if !(rawIntent is CloudRouteIntent), pendingConfirmationsAtEntry != nil, addressedAtEntry {
                if PendingAnswerPhrases.isPendingAnswerPhrase(input.routerTranscript) {
                    // A pending answer phrase: the cloud coordinator resolves it. The router's
                    // local mapping for the phrase is NOT executed; the utterance goes to the
                    // cloud as a routing-failure escalation (its own origin, its own identity).
                    FileLog.shared.addMessage(
                        "[VoicePipeline] pending confirmation: utterance is a pending answer phrase; routing to cloud"
                    )
                    localIntent = CloudRouteIntent(
                        request: input.sourceTranscript ?? input.routerTranscript,
                        tier: .free,
                        sourceTranscript: input.sourceTranscript,
                        sourceLanguage: input.sourceLanguage,
                        utteranceId: input.utteranceId,
                        origin: .routingFailure,
                        generation: capturedOrigin,
                        selection: capturedSelection,
                        captureEpoch: inputCaptureEpoch,
                        latency: input.latency
                    )
                } else {
                    cancelPendingConfirmation(reason: "preempted_by_local_control")
                    FileLog.shared.addMessage(
                        "[VoicePipeline] pending confirmation preempted by a local control; flow cancelled"
                    )
                }
            }
            let rawIntent = localIntent
            // Stamp a model-chosen cloud route with the window it runs under, so
            // its completion can be judged against that window rather than against
            // whatever is current when the network call returns.
            var intent = rawIntent
            if let route = rawIntent as? CloudRouteIntent, route.generation == nil {
                intent = CloudRouteIntent(
                    request: route.request,
                    tier: route.tier,
                    // The INPUT's preserved source utterance and actual detected language — not
                    // reconstructed from the route: the English routing translation must never
                    // replace the original on the wire (core b6eafe25).
                    sourceTranscript: input.sourceTranscript,
                    sourceLanguage: input.sourceLanguage,
                    // REQUEST ownership: the captured utterance's identity travels with the turn.
                    utteranceId: input.utteranceId,
                    origin: route.origin,
                    // The origin captured with the INPUT, not read here: this point is after the
                    // routing work, so a live read would attribute the turn to whichever window
                    // happens to be current now.
                    generation: capturedOrigin,
                    selection: capturedSelection,
                    captureEpoch: inputCaptureEpoch,
                    latency: input.latency
                )
            }

            // The per-speech identity travels with EVERY cloud intent, including one the
            // router already stamped (the reconstruction above only runs when generation is
            // unset, and a follow-up window stamp skips it).
            if var route = intent as? CloudRouteIntent, route.captureEpoch == nil {
                route.captureEpoch = inputCaptureEpoch
                intent = route
            }

            // Debounce: skip if same intent type was executed within the debounce window
            let intentType = String(describing: type(of: intent))
            if let lastType = lastIntentType,
               let lastTime = lastExecutionTime,
               lastType == intentType,
               Date().timeIntervalSince(lastTime) < debounceInterval {
                FileLog.shared.addMessage("[VoicePipeline] debounce \(intentType)")
                // A debounce suppression is a CLIENT REFUSAL: the turn was classified and the
                // router named its intent, but the client declined to run it. The record still
                // settles, carrying the same refusal mapping any other client refusal takes.
                contributionCollector?.engineReported(
                    stage: "routing",
                    outcome: .init(state: "completed", reason: nil,
                                   routingDisposition: "refused",
                                   predictedIntent: VoiceAnalytics.predictedIntentName(from: intent),
                                   predictedTool: VoiceAnalytics.predictedToolName(from: intent)),
                    context: captureContext)
                contributionCollector?.engineReported(
                    stage: "execution",
                    outcome: .init(state: "failed", reason: "client_refused",
                                   outcome: "refused"),
                    context: captureContext)
                return .routed
            }

            FileLog.shared.addMessage("[VoicePipeline] intent \(VoiceAnalytics.logName(of: intent))")
            guard isListening else { return .dropped }
            // A turn whose admission was RETIRED (privacy/route) must not execute, even when the
            // router chose an intent locally: retirement means the user's speech may no longer be
            // safe to act on, and the model-chosen path would otherwise run it directly without
            // ever consulting the reservation.
            guard !gracePeriodSignal.isRetiredTurn(input.utteranceId) else {
                FileLog.shared.addMessage("[VoicePipeline] intent refused (admission retired)")
                return .routed
            }
            // RE-CHECK suppression immediately before dispatch: a refusal that landed while this
            // turn was queued or classifying must still stop it from reaching the wire.
            if await MainActor.run(body: {
                cloudRouteSink?.isSuppressed(input.utteranceId) ?? false
            }) {
                FileLog.shared.addMessage(
                    "[VoicePipeline] suppressed at dispatch \(input.utteranceId ?? "-") — "
                    + "its interruption was refused"
                )
                return .suppressedByInterruption
            }
            // A cloud route's answer wait lives after routing returned; release the
            // recognition slot BEFORE the dial. A local call releases AFTER the
            // action has executed and BEFORE any spoken response is rendered —
            // speech over a spoken response must not busy-drop.
            if intent is CloudRouteIntent {
                asrEngine.recognitionRoutingReturned(utteranceId: utteranceId)
            }
            let (response, executionVerdict) = await executor.executeWithVerdict(intent, preparedObserver: preparedObserver)
            reportExecution(executionVerdict, captureContext: captureContext,
                            predictedIntent: VoiceAnalytics.predictedIntentName(from: intent),
                            predictedTool: VoiceAnalytics.predictedToolName(from: intent))
            asrEngine.recognitionRoutingReturned(utteranceId: utteranceId)
            // SUBMIT THE RETAINED FOLLOW-UP (cloud-assistant.md → Interruption).
            // When the turn that just settled was interrupted, the interrupting utterance was held
            // until its acknowledgement — a `done` for the prior turn, even `completed`, is that
            // acknowledgement. It is submitted here ONCE on its own socket, through the ordinary
            // capture path so it is admitted, routed and rendered like any other utterance. It is
            // never submitted inline from inside this turn, and never retried.
            await submitRetainedFollowUpIfAny()
            // Do not reset the window unconditionally here. A cloud route's
            // completion is the executor's to attribute — it already does so
            // against the generation the route was issued under
            // (`recognizeCommandIfCurrentWindow`), and resetting again from here
            // re-opened windows that had ended, undoing that guard: a model-chosen
            // cloud route landing after a privacy close would re-arm a session it
            // never belonged to, and the gate maps an active window to continuous
            // capture. Local intents have no window identity of their own, so the
            // generic reset is right for them.
            if !(intent is CloudRouteIntent) {
                gracePeriodSignal.onCommandRecognized()
            }
            lastIntentType = intentType
            lastExecutionTime = Date()
            await audioRenderer.render(response)

        case .none:
            // no_match is a routing result: the slot frees here, before the
            // escalation's cloud-answer wait.
            asrEngine.recognitionRoutingReturned(utteranceId: utteranceId)
            let stage = turnMetrics?.failedStage ?? "?"
            let reason = turnMetrics?.reason
            // The router RAN and returned no intent. Classifying that as "no candidates" would be a
            // guess about WHY, so the observed fact — routing completed with a negative verdict —
            // goes in the decision field, exactly as the wake stage does.
            contributionCollector?.engineReported(
                stage: "routing",
                outcome: .init(state: "completed", reason: nil,
                               routingDisposition: "not_run"),
                context: captureContext)
            contributionCollector?.engineReported(
                stage: "execution",
                outcome: .init(state: "not_run", reason: "client_refused"),
                context: captureContext)

            // A routing failure or a deliberate `no_match` escalates through the
            // same path a chosen `cloud_route` uses — same intent, same executor —
            // so the superseded-turn cancellation and the auto-pause obligation
            // apply to it by construction rather than by a second implementation.
            // The transcript goes verbatim, the tier is unknown, and no route hint
            // is sent (hints accompany validated arguments only).
            // Re-checked here as the `.intent` branch does before executing: the
            // check at the top of this method happens before the synchronous
            // classification, and capture can stop while that runs. Without this a
            // stopped session could still send the transcript. Checked before the
            // claim so a stopped session does not consume the allowance either.
            guard isListening else { return .dropped }
            let escalation = RouteFailureEscalationPolicy.outcome(for: reason)
            // Claimed as a statement, not a multi-line ternary: a continuation
            // line starting with "?" parses as optional chaining, not as the
            // ternary operator.
            var dispatchGeneration: Int?
            if escalation == .escalate {
                // Claimed AGAINST this input'S CAPTURED origin, in one operation with the
                // comparison (see the signal): checking liveness separately and then claiming
                // would leave a gap in which a wake or a privacy close could land. A turn whose
                // captured window has ended must consume NOTHING and dispatch NOTHING, rather than
                // borrowing the allowance of the window that replaced it.
                dispatchGeneration = gracePeriodSignal.claimDispatchOwnership(
                    capturedOrigin: capturedOrigin,
                    utteranceId: input.utteranceId
                )
            }
            if escalation == .escalate, dispatchGeneration == nil {
                // A NEWER WAKE superseded this turn's origin while it was in recognition: the
                // stale origin is discarded without dispatch (voice-intents.md Executor step 1),
                // and that is OUR stale work, not the user's mistake — drop it silently, with no
                // error chime and no allowance accounting.
                if gracePeriodSignal.lastRefusalWasSupersededTurn(utteranceId: input.utteranceId) {
                    FileLog.shared.addMessage(
                        "[VoicePipeline] cloud escalation dropped (origin superseded by a newer wake)"
                    )
                    settleOwnedCapture(captureContext, cancelled: true, reason: "stale_origin_superseded")
                    return .dropped
                }
                // Eligible, but this window's allowance is spent. A refused
                // budget is a local failure and speaks on the *first* refusal:
                // leaving it to the debounce gave the user silence for their next
                // attempt, which is the outcome this change exists to remove.
                // Two different causes reach here: an allowance already spent in
                // this window, and no open window at all (never woke, expired, or
                // closed for privacy). Naming them together would report a closed
                // session as a repeat question, so the log reads the actual state.
                let cause = gracePeriodSignal.isActive
                    ? "allowance already spent this window"
                    : "no open session window"
                FileLog.shared.addMessage(
                    "[VoicePipeline] cloud escalation refused (\(cause)) (reason=\(reason ?? "?"))"
                )
                if gracePeriodSignal.claimRefusalTone() {
                    await audioRenderer.playEarcon(.error)
                }
                return .routed
            }
            if let dispatchGeneration {
                let reasonText = reason ?? "?"
                FileLog.shared.addMessage("[VoicePipeline] cloud escalation (reason=\(reasonText))")
                // No error earcon here: the user is getting an answer. A dispatch
                // that itself fails carries its own earcon from the sink.
                // Marked as a fallback so the executor extends the window without
                // restoring the allowance that permitted it.
                let (response, executionVerdict) = await executor.executeWithVerdict(
                    CloudRouteIntent(
                        request: transcript,
                        tier: .unknown,
                        // The same preservation on the fallback path: the escalated turn carries
                        // the original utterance and its actual language when the input has them.
                        sourceTranscript: input.sourceTranscript,
                        sourceLanguage: input.sourceLanguage,
                        // REQUEST ownership: the fallback carries the same utterance identity.
                        utteranceId: input.utteranceId,
                        origin: .routingFailure,
                        generation: dispatchGeneration,
                        // The turn's own provenance, carried as it is on the model-chosen path.
                        // Omitting it dropped the turn to the sink's provider fallback, so an
                        // escalated turn was classified by live window state rather than by what
                        // selected it — the exact defect the caller-level control exists to catch.
                        selection: capturedSelection,
                        captureEpoch: inputCaptureEpoch,
                        // The SAME turn's latency context. An escalated turn is still the turn the
                        // user spoke, so its end-of-speech instant must reach the cloud request;
                        // defaulting it here measured the escalation path as if the user had never
                        // stopped talking.
                        latency: input.latency
                    ),
                    preparedObserver: preparedObserver
                )
                // The escalation path resolves interruptions too: a barge-in that itself
                // escalates must still submit its follow-up once acknowledged.
                await submitRetainedFollowUpIfAny()
                await audioRenderer.render(response)
                return .routed
            }

            FileLog.shared.addMessage(
                "[VoicePipeline] intent none stage=\(stage) reason=\(reason ?? "?")"
            )
            // Every turn reaching here is `.stayLocal`: escalation was refused
            // and already handled above (tone on the window's first refusal),
            // and a blank transcript never survives classification
            // (`RouteInputEligibilityPolicy` returns on the same emptiness
            // test). What is left are the capability failures — reasons where
            // the router could not do its job — and each speaks: the user asked
            // a real question and got nothing.
            await audioRenderer.playEarcon(.error)
            // Nothing was executed and no dispatch happened; release the record.
            settleOwnedCapture(captureContext, cancelled: false, reason: "client_refused")
        }
        return .routed
    }

    /// Emits the pipeline latency event from the latest ASR-stage timing and
    /// router metrics. No transcript text is included.
    private func recordPipelineLatency(transcript: String) {
        guard let stageTiming = latestStageTiming, let routerMetrics = latestRouterMetrics else { return }
        let metric = PerformanceMetrics(
            totalTranscriptToIntentMs: routerMetrics.totalMs,
            prefillMs: 0,
            timeToFirstTokenMs: 0,
            decodeMs: 0,
            parseResolveMs: 0,
            backend: stageTiming.backend,
            isFallback: false,
            modelRelease: routerMetrics.modelRelease ?? "unknown",
            inputTokens: 0,
            outputTokens: 0,
            pipeline: stageTiming,
            classificationOutcome: routerMetrics.outcome,
            routerModelRelease: routerMetrics.modelRelease,
            transcriptTokenCount: transcript.utf8.count / 4
        )
        analytics.recordPipelineLatency(metric: metric)
        latestStageTiming = nil
        latestRouterMetrics = nil
    }

    // MARK: - Lifecycle logging

    private func logLifecycleTransition(posture: GatePosture, wasCapturing: Bool) {
        lifecycleLogger.transition(
            posture: posture,
            route: routeDescription(),
            wasCapturing: wasCapturing,
            isCapturing: isListening
        )
    }

    private func routeDescription() -> String {
        let route = routeMonitor.currentRoute
        return "\(route.output):\(route.input.map { "\($0)" } ?? "nil")"
    }

    // MARK: - Route acquisition

    /// Attempt to acquire an external microphone only when every non-exposure
    /// gate question passes. The attempt is once per route signature; a late or
    /// cancelled completion is discarded rather than starting capture.
    /// Detects genuine external triggers — the user's device set changed, a
    /// blocker cleared, the user turned voice control on — and re-arms
    /// automatic restarts (and clears the capture-start-failed suppression).
    /// The app's own acquire/release moves only the exposure, which the
    /// signature deliberately excludes, so own routing state never re-arms.
    /// Returns whether a genuine external trigger fired in this evaluation.
    private func processRestartTriggers(posture: GatePosture) -> Bool {
        let signature = TriggerSignature(
            deviceChangeEpoch: routeMonitor.physicalDeviceChangeEpoch,
            enabledByUser: posture.setup.enabledByUser.isAllowed,
            conflictsClear: posture.conflicts.isClear,
            contextPresent: posture.context != .none
        )
        defer { lastTriggerSignature = signature }
        guard let previous = lastTriggerSignature else { return false }
        let deviceChanged = signature.deviceChangeEpoch != previous.deviceChangeEpoch
        let blockerCleared =
            (!previous.enabledByUser && signature.enabledByUser)
            || (!previous.conflictsClear && signature.conflictsClear)
            || (!previous.contextPresent && signature.contextPresent)
        guard deviceChanged || blockerCleared else { return false }
        restartPolicy.reArm()
        captureStartFailedInputUID = nil
        // Each trigger yields one attempt: a failed attempt waits for a new
        // trigger, and this is one — clear the attempted-route dedup so the
        // next evaluation can try again.
        acquisitionAttemptedRoute = nil
        return true
    }

    /// Set for the whole of `captureInterrupted`: its `stopCapture` can make
    /// the gate re-enter capture synchronously through its own emission, and
    /// that restart is as invisible as any interruption restart.
    private var startingSilently = false

    /// Set when a user cause for listening is observed (voice control turned
    /// on, or a context arriving) and cleared when a start spends it.
    private var pendingUserStart = false

    /// Whether capture has started at all since voice control was armed. The
    /// FIRST start is the user's: it plays the listening cue. Every later
    /// start the gate runs by itself — a route moving, a blocker clearing,
    /// capture resuming — is a RESUME the user never asked to hear about.
    private var hasStartedCaptureSinceArming = false

    /// The engine died under us with no route change and no user action —
    /// an `AVAudioEngineConfigurationChange` or a media-services reset
    /// (reported by `AudioCaptureSource.onCaptureInterrupted`). The gate
    /// cannot see this death: the route and exposure are unchanged, so no
    /// emission runs and `accountCaptureEnd` is never reached. The end is
    /// accounted HERE as autonomous — the restart budget applies, exactly as
    /// for a capture fault — and the granted restart re-enters the
    /// still-listening gate through the same start path.
    @MainActor
    private func captureInterrupted(reason: String, session: Int) {
        // FENCE AT THE POINT OF ACTION. The report passed the engine's fence
        // on arrival, but the main-actor hop leaves a window: the gate can
        // stop and restart capture before this task runs. Compare against the
        // CURRENT session here, where the death would be accounted, so a
        // report can never kill the capture that replaced it.
        guard session == asrEngine.currentCaptureSession else {
            FileLog.shared.addMessage("[VoicePipeline] dropped capture interruption from superseded session=\(session) current=\(asrEngine.currentCaptureSession)")
            return
        }
        // A device change fires the SAME notification the gate handles through
        // its own path, and this report can win the race against that
        // emission. Run the gate's own trigger evaluation: a fired trigger
        // means the death is the user's device change's doing, not an
        // autonomous fault — mirror the .off path and skip accounting
        // entirely. Re-arm-then-account would spend the fresh budget on the
        // very death the exemption exists for, so a genuine later death
        // within 60 s would be wrongly withheld.
        guard isListening, !isStopping else { return }
        startingSilently = true
        defer { startingSilently = false }
        if processRestartTriggers(posture: gatePosture) {
            captureStartedAt = nil
            // The granted device-change restart keeps its acquisition, like
            // the autonomous branch: releasing it would flip exposure to
            // `.noMic` inline while the stop cannot react, and the restart
            // would then find a gate it cannot re-enter.
            stopCapture(releaseAcquiredInput: false)
            // The next run is not a restart run: like a user stop, a
            // device-caused death is never counted against the budget.
            restartPolicy.stopWasUserOrInterruption()
            // Same rule as the autonomous branch: the helper re-enters the
            // gate's start path, which still covers this restart.
            restartUnderGate()
            return
        }
        FileLog.shared.addMessage("[VoicePipeline] capture interrupted: \(reason)")
        // ACCOUNT BEFORE TEARDOWN. `stopCapture` can publish a re-entrant gate
        // emission (releasing the acquired route flips exposure), and that
        // emission must see the POST-accounting policy state: accounted first,
        // a withhold leaves `mayStart` false, so the re-entrant `.listening`
        // takes the withheld branch instead of starting a capture the budget
        // no longer covers.
        let ranMs = captureStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        captureStartedAt = nil
        var withheldMs: Int?
        if case .withhold(let ms) = restartPolicy.captureEndedAutonomously(ranMs: ranMs) {
            withheldMs = ms
        }
        // A granted restart keeps its acquisition: only a withhold (or a real
        // stop) releases the input.
        stopCapture(releaseAcquiredInput: withheldMs != nil)
        if let withheldMs {
            lifecycleLogger.withheldRestart(
                reasons: [reason],
                ranMs: withheldMs,
                posture: gatePosture,
                route: routeDescription()
            )
            return
        }
        restartUnderGate()
    }

    /// Re-enter the gate's start path for a granted restart. The gate always
    /// covers it: both callers enter with capture running, and capture runs
    /// only under a listening gate — the main-actor path from the loss report
    /// to here has no await, so `gateState` cannot have moved. `start(in:)`
    /// itself refuses when capture already restarted through the gate path.
    @MainActor
    private func restartUnderGate() {
        guard case .listening(let mode) = gateState else { return }
        startResumed(in: mode)
    }

    /// Starts capture as a RESUME: the session is coming back, not opening,
    /// so it must not cue. `voice-intents.md` requires a capture that resumes
    /// after a route change to stay silent; only a session the user starts
    /// plays the listening cue. The flag covers the whole call because the
    /// start's own acquisition can publish a re-entrant gate emission that
    /// starts (or re-starts) capture synchronously from inside it.
    @MainActor
    private func startResumed(in mode: ListeningMode) {
        let previous = startingSilently
        startingSilently = true
        defer { startingSilently = previous }
        start(in: mode)
    }

    /// Accounts one capturing→off transition against the restart budget.
    /// Only a MICROPHONE-EXPOSURE loss is an autonomous capture end in the
    /// spec's sense (a route change, a capture fault, a stream that stopped):
    /// a stop caused by a conflict, context loss, or setup blocker appearing
    /// is listening no longer being allowed — its clearing is a trigger that
    /// re-arms anyway, so it neither spends the budget nor withholds. Nor
    /// does a stop the user's own device change caused: if the physical
    /// device epoch advanced during the dying run (a headset unplug mid-run),
    /// the trigger re-arms and the budget is not spent. A user-requested stop
    /// (voice control disabled) is never counted. What remains — the route
    /// moving away without any device change — grants the one automatic
    /// restart, or withholds when the dying run was itself a restart that
    /// ran under 60 s (`mic_restart_withheld`).
    private func accountCaptureEnd(posture: GatePosture, wasCapturing: Bool) {
        guard wasCapturing else { return }
        let userRequested = !posture.setup.enabledByUser.isAllowed
        // The route moving away WITHOUT an exposure loss is a conflict,
        // context or setup blocker appearing — listening no longer allowed;
        // its clearing is a trigger that re-arms anyway. And because the
        // monitor advances its device epoch before publishing, a stop the
        // user's own device change caused arrives with `triggerFired` already
        // set, and the caller skips this accounting entirely. So every end
        // that reaches here with a real exposure loss is autonomous.
        let notExposureDriven = posture.micExposure == .isolated
        if userRequested || notExposureDriven {
            captureStartedAt = nil
            restartPolicy.stopWasUserOrInterruption()
            return
        }
        let ranMs = captureStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
        captureStartedAt = nil
        guard case .withhold(let withheldMs) = restartPolicy.captureEndedAutonomously(ranMs: ranMs) else { return }
        lifecycleLogger.withheldRestart(
            reasons: MicLifecycleLogger.blockers(for: posture),
            ranMs: withheldMs,
            posture: posture,
            route: routeDescription()
        )
    }

    private func considerAcquisition(for posture: GatePosture) {
        guard posture.setup.isReady,
              posture.conflicts.isClear,
              posture.context != .none,
              posture.micExposure == .exposed || posture.micExposure == .noMic
        else {
            cancelAcquisition()
            return
        }
        guard acquisitionTask == nil else { return }
        // A capture start that failed for an external device must not re-arm
        // acquisition for that same device. Release restores `.playback`, which
        // exposes no `availableInputs` even while the headset stays connected, so
        // a missing candidate UID is not evidence of removal — treating it as one
        // cleared the suppression and re-armed the acquire→fail→release loop.
        // `processRestartTriggers` clears the key only on a genuine external
        // trigger: a physical device change, a blocker clearing, or voice
        // control being turned on again.
        guard captureStartFailedInputUID == nil else { return }
        let route = routeMonitor.acquisitionKey
        guard acquisitionAttemptedRoute != route else { return }
        acquisitionAttemptedRoute = route
        let generation = acquisitionGeneration

        acquisitionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Cancelled before it starts: never touch the audio session, so a
            // blocked/`Off` posture cannot retain an input route.
            guard !Task.isCancelled else { return }
            // Playback belongs to the same shared session; the gate context may
            // also already say playback is active. Either is enough to forbid
            // deactivation on failure. Passed as a live provider, not a sampled
            // value: playback can start during the async confirmation wait, and
            // every cleanup path must re-check who owns the session then.
            let contextPlaybackActive = posture.context == .playbackActive || posture.context == .both
            let isPlaybackActive: () -> Bool = { [weak self] in
                contextPlaybackActive || (self?.isPlaybackActive() ?? true)
            }
            // From here until the function returns, the exposure flip emits
            // synchronously into the gate sink; mark the task so `.listening`
            // does not cancel it.
            self.isAcquiring = true
            // TEST-only: park the acquisition here so a control can observe teardown joining a
            // task that is genuinely STILL in flight. Without a parked acquisition the task has
            // always completed before teardown, so a join control could never observe the thing
            // it exists to check (reviewer `33d3a531`). Nil in production.
            if let barrier = self.acquisitionInFlightBarrierForTesting {
                await barrier()
            }
            guard !Task.isCancelled else {
                if self.acquisitionGeneration == generation || self.acquisitionTask == nil {
                    self.isAcquiring = false
                }
                return
            }
            let result = await self.routeMonitor.acquireExternalInput(isPlaybackActive: isPlaybackActive)
            self.isAcquiring = false
            let isCurrent = !Task.isCancelled && self.acquisitionGeneration == generation
            if isCurrent {
                self.acquisitionTask = nil
            }
            switch result {
            case .acquired:
                // Capture starts from the gate sink the moment exposure flips
                // to isolated. If the gate never reached `.listening` (a
                // conflict landed first), the acquired route has no owner:
                // release it so no external input is retained without capture.
                // Also covers a success that a later cancel superseded before
                // this task resumed, as long as no newer acquisition owns the
                // route now.
                if !self.isListening, self.acquisitionTask == nil {
                    self.routeMonitor.releaseAcquiredExternalInput(sessionInUseByPlayback: self.isPlaybackActive())
                }
            case .cancelled, .notApplicable:
                break
            default:
                guard isCurrent, let reason = result.failureReason else { break }
                // Acquisition left the route Exposed/NoMic: report it as a
                // non-acquisition with the route-acquisition failure reason. A
                // later gate re-evaluation with the same posture will not
                // duplicate it.
                self.lifecycleLogger.transition(
                    posture: self.gatePosture,
                    route: self.routeDescription(),
                    wasCapturing: false,
                    isCapturing: false,
                    acquisitionFailureReason: reason
                )
            }
        }
    }

    /// TEST-only: an awaitable barrier entered at the head of an acquisition attempt, so a
    /// control can hold a task in flight across teardown. Nil in production.
    var acquisitionInFlightBarrierForTesting: (@Sendable () async -> Void)?

    /// Captures the exact queued owner so cancellation controls cannot cancel a successor instead.
    func captureRoutingTaskForTesting() -> Task<Void, Never>? {
        transcriptLock.lock(); defer { transcriptLock.unlock() }
        return transcriptSerialTask
    }

    /// TEST-only: CAPTURE the in-flight acquisition task, before anything can clear it.
    ///
    /// `stop` cannot be called first: it ends capture, which releases the acquired route, which
    /// flips the gate and runs `cancelAcquisition` — nilling `acquisitionTask`. A helper that
    /// looked the task up afterwards would therefore find nothing and return without joining the
    /// very task that was in flight (reviewer `33d3a531`). Teardown captures first, then stops,
    /// then awaits the captured task's real completion.
    func captureAcquisitionTaskForTesting() -> Task<Void, Never>? {
        acquisitionTask
    }

    /// TEST-only: await a task captured earlier, with a BOUND that actually binds.
    ///
    /// The previous version used `withTaskGroup` and `group.cancelAll` when the timer won. That
    /// does not unblock the sibling child that is awaiting `task.value` on an independent task:
    /// leaving the task-group scope still waits for every child, so the "timeout" never returned —
    /// measured as a scripted task that never completes hanging indefinitely on a 0.3s bound.
    ///
    /// This version uses an INDEPENDENT completion signal. The task records its own completion into
    /// a lock-guarded flag and signals a semaphore; the waiter races that semaphore against the
    /// timeout. Nothing is awaited on an independent task inside a scope that must drain, so a task
    /// that never completes cannot block the caller past the bound.
    static func awaitCompletion(
        of task: Task<Void, Never>,
        timeout: TimeInterval
    ) async -> Bool {
        let done = CompletionSignal()
        // The observer task records completion. It is deliberately not awaited or cancelled here:
        // if the task never completes, this observer may take until the end of the process. It
        // holds no resources the bound depends on, which is the whole point of the rewrite.
        Task.detached(priority: .utility) {
            await task.value
            done.signal()
        }
        // Wait OFF the main actor: this is called from a main-actor test, and blocking main would
        // deadlock the main-actor-bound acquisition task it is waiting for.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: done.wait(timeout: timeout))
            }
        }
    }

    /// A one-shot completion flag with a blocking bounded wait.
    private final class CompletionSignal: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var completed = false
        func signal() {
            lock.lock()
            if completed { lock.unlock(); return }
            completed = true
            lock.unlock()
            semaphore.signal()
        }
        func wait(timeout: TimeInterval) -> Bool {
            lock.lock()
            if completed { lock.unlock(); return true }
            lock.unlock()
            return semaphore.wait(timeout: .now() + timeout) == .success
        }
    }

    private func cancelAcquisition() {
        acquisitionGeneration &+= 1
        acquisitionTask?.cancel()
        acquisitionTask = nil
        // Clear the one-shot dedup: a transient blocker (call, casting, other
        // app, context loss) cancels a scheduled attempt, and the same route
        // must be retried once the blocker clears. Failure completions do not
        // call this, so a genuinely failed route is still not retried in a loop
        // a later physical notification is what grants the next attempt, via
        // the epoch in the dedup key rather than by clearing it here.
        acquisitionAttemptedRoute = nil
    }
}

// MARK: - Mic lifecycle logging

/// One mic lifecycle event in structured form. Kept separate from OSLog so the
/// transition, severity and dedup rules are unit-testable.
struct MicLifecycleLogRecord: Equatable {
    let event: String
    let level: OSLogType
    /// Deterministically ordered (gate evaluation order, then runtime reasons).
    let reasons: [String]
    let setupReady: Bool
    let conflictsClear: Bool
    let context: String
    let micExposure: String
    let route: String
    let listeningMode: String
    let priorCapture: Bool
    /// Present only on `mic_restart_withheld`: how long the restarted capture
    /// ran (0 if the restart never started).
    let ranMs: Int?

    init(
        event: String,
        level: OSLogType,
        reasons: [String],
        setupReady: Bool,
        conflictsClear: Bool,
        context: String,
        micExposure: String,
        route: String,
        listeningMode: String,
        priorCapture: Bool,
        ranMs: Int? = nil
    ) {
        self.event = event
        self.level = level
        self.reasons = reasons
        self.setupReady = setupReady
        self.conflictsClear = conflictsClear
        self.context = context
        self.micExposure = micExposure
        self.route = route
        self.listeningMode = listeningMode
        self.priorCapture = priorCapture
        self.ranMs = ranMs
    }
}

protocol MicLifecycleLogSink: AnyObject {
    func write(_ record: MicLifecycleLogRecord)
}

/// Production sink. Route details are indirectly identifying metadata, so they
/// are marked private; audio and transcript text are never passed in.
final class OSLogMicLifecycleSink: MicLifecycleLogSink {
    private let log = Logger(subsystem: "com.pocketcasts", category: "VoicePipeline")

    func write(_ record: MicLifecycleLogRecord) {
        let reasons = record.reasons.joined(separator: ",")
        // `ran_ms` is present only on `mic_restart_withheld`; OSLog string
        // interpolations cannot carry conditional expressions, so the segment
        // is assembled outside.
        let ranMsSegment = record.ranMs.map { " ran_ms=\($0)" } ?? ""
        log.log(
            level: record.level,
            """
            event=\(record.event, privacy: .public) \
            reasons=\(reasons, privacy: .public) \
            setup=\(record.setupReady, privacy: .public) \
            conflicts=\(record.conflictsClear, privacy: .public) \
            context=\(record.context, privacy: .public) \
            micExposure=\(record.micExposure, privacy: .public) \
            route=\(record.route, privacy: .private) \
            listeningMode=\(record.listeningMode, privacy: .public) \
            priorCapture=\(record.priorCapture, privacy: .public)\(ranMsSegment, privacy: .public)
            """
        )
    }
}

/// Owns the mic lifecycle logging rules:
/// - capture acquired → `mic_capture_started` (INFO)
/// - active capture stopped → `mic_capture_stopped`; INFO only for a direct,
/// attributable user request (voice control disabled), ERROR otherwise
/// - blocked and never acquired → `mic_acquisition_skipped` (INFO) once on
/// entry, again only when the blocking reason set changes
/// - automatic restarts stop → `mic_restart_withheld` (ERROR), once per
/// withhold, carrying the end reason and `ran_ms`
final class MicLifecycleLogger {
    private let sink: MicLifecycleLogSink
    /// Last blocking reason set logged for a blocked-never-acquired posture.
    private var loggedSkippedReasons: [String]?

    init(sink: MicLifecycleLogSink) {
        self.sink = sink
    }

    func transition(
        posture: GatePosture,
        route: String,
        wasCapturing: Bool,
        isCapturing: Bool,
        acquisitionFailureReason: String? = nil
    ) {
        var reasons = Self.blockers(for: posture)
        if let acquisitionFailureReason {
            reasons.append(acquisitionFailureReason)
        }

        if isCapturing && !wasCapturing {
            loggedSkippedReasons = nil
            emit(event: "mic_capture_started", level: .info, reasons: reasons,
                 posture: posture, route: route, priorCapture: wasCapturing)
        } else if wasCapturing && !isCapturing {
            // The stop event already records the entry into the blocked posture;
            // remember its reason set so `mic_acquisition_skipped` only fires if
            // the blockers change afterwards.
            loggedSkippedReasons = reasons
            let userRequested = !posture.setup.enabledByUser.isAllowed
            emit(event: "mic_capture_stopped", level: userRequested ? .info : .error,
                 reasons: reasons, posture: posture, route: route, priorCapture: wasCapturing)
        } else if !isCapturing && !posture.allowed && reasons != loggedSkippedReasons {
            loggedSkippedReasons = reasons
            emit(event: "mic_acquisition_skipped", level: .info, reasons: reasons,
                 posture: posture, route: route, priorCapture: wasCapturing)
        }
    }

    /// Active-capture stop caused at runtime (e.g. the audio session was
    /// reclaimed). Always ERROR: never a direct user request. Resets the skip
    /// dedup so a subsequent blocked posture logs its own reason set.
    func runtimeCaptureStopped(reason: String, posture: GatePosture, route: String) {
        loggedSkippedReasons = nil
        emit(event: "mic_capture_stopped", level: .error, reasons: [reason],
             posture: posture, route: route, priorCapture: true)
    }

    /// Automatic capture restarts stopped (core spec "Automatic capture
    /// restarts"). Always ERROR. `reasons` is why the restarted capture ended
    /// or, if the restart never started, why the start failed; `ranMs` is how
    /// long the restarted capture ran, or 0 if it never started.
    /// Core spec "Listening recovery": capture has been off for 5 minutes
    /// while playing. ERROR when the off state is recoverable, INFO for a
    /// stable off state (user toggle, unsupported device, models not ready,
    /// no context, permission denied, `NoMic`, built-in mic only) so a long
    /// silent stretch always leaves a line naming the reason. Once per off
    /// stretch: emitted again only after capture has run in between (the
    /// monitor's dedup, reset when the gate leaves off).
    func listeningOffWhilePlaying(minutes: Int, recoverable: Bool, reasons: [String], posture: GatePosture, route: String) {
        FileLog.shared.addMessage("listening off while playing > \(minutes) min, reason: \(reasons.joined(separator: ", "))")
        emit(event: "listening_off_while_playing", level: recoverable ? .error : .info, reasons: reasons,
             posture: posture, route: route, priorCapture: true)
    }

    func withheldRestart(reasons: [String], ranMs: Int, posture: GatePosture, route: String) {
        // Deliberately does NOT reset `loggedSkippedReasons`: the withheld
        // posture's blocker set is unchanged, so re-emitting
        // `mic_acquisition_skipped` for it would break the dedup.
        emit(
            event: "mic_restart_withheld",
            level: .error,
            reasons: reasons,
            posture: posture,
            route: route,
            priorCapture: true,
            ranMs: ranMs
        )
    }

    /// Deterministically ordered blocking reason set from the posture.
    /// Gate-owned reasons use their condition names, in gate evaluation order
    /// (setup → conflicts → context → mic exposure). Unknown conditions fail
    /// closed, so they count as blocking.
    static func blockers(for posture: GatePosture) -> [String] {
        var reasons: [String] = []
        if !posture.setup.enabledByUser.isAllowed { reasons.append("EnabledByUser") }
        if !posture.setup.deviceSupported.isAllowed { reasons.append("DeviceSupported") }
        if !posture.setup.modelsReady.isAllowed { reasons.append("ModelsReady") }
        if !posture.setup.setupAllowsListening.isAllowed { reasons.append("SetupAllowsListening") }
        if !posture.conflicts.notOnCall.isAllowed { reasons.append("NotOnCall") }
        if !posture.conflicts.notCasting.isAllowed { reasons.append("NotCasting") }
        if !posture.conflicts.batteryOk.isAllowed { reasons.append("BatteryOk") }
        if !posture.conflicts.otherAppPlaying.isAllowed { reasons.append("OtherAppPlaying") }
        if posture.context == .none { reasons.append("ListeningContext") }
        if posture.offReason == .audioSessionInterrupted { reasons.append("AudioSessionInterrupted") }
        if posture.micExposure == .noMic { reasons.append("NoMic") }
        if posture.micExposure == .exposed { reasons.append("ExposedMic") }
        return reasons
    }

    private func emit(
        event: String,
        level: OSLogType,
        reasons: [String],
        posture: GatePosture,
        route: String,
        priorCapture: Bool,
        ranMs: Int? = nil
    ) {
        sink.write(
            MicLifecycleLogRecord(
                event: event,
                level: level,
                reasons: reasons,
                setupReady: posture.setup.isReady,
                conflictsClear: posture.conflicts.isClear,
                context: String(describing: posture.context),
                micExposure: String(describing: posture.micExposure),
                route: route,
                listeningMode: posture.listeningMode.map { "\($0)" } ?? "none",
                priorCapture: priorCapture,
                ranMs: ranMs
            )
        )
    }
}

private func gateDescription(_ state: GateState) -> String {
    switch state {
    case .off(let reason): return "off(\(reason))"
    case .listening(let mode): return "listening(\(mode))"
    }
}
