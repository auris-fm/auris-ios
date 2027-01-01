import AVFoundation
import UIKit
import Combine
import Network
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils

class VoiceControlAssembly {
    init(interruptionHandler: AudioSessionInterruptionHandler = AudioSessionInterruptionHandler()) {
        self.interruptionHandler = interruptionHandler
    }

    /// The device-local day, as the daily keep counter rolls on it.
    static func localDayToday() -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }
    /// Retains the route-scope subscription for the lifetime of the assembly. The
    /// service holds the engine, so the binding must live at least as long.
    private var cancellables = Set<AnyCancellable>()
    /// The interruption handler this assembly wires into its services.
    /// Constructor dependency (default: a fresh handler for production), so a
    /// control can observe hold state on the very handler the service uses.
    let interruptionHandler: AudioSessionInterruptionHandler
    /// Presents the sign-in sheet for signed-out questions (never stacks one). A property,
    /// not a closure literal, so the SAME presenter instance backs every build and its
    /// last-presented sheet tracking survives rebuilds.
    let signInSheetPresenter = SignInSheetPresenter()
    /// The client factory the assembly used, retained so the acceptance operator entry submits through
    /// the SAME client the sink was built with rather than constructing a second one. Set when the
    /// service is built; production and tests both flow through it.
    private var acceptanceClientFactory: (() -> CloudRouteClient) = CloudRouteSink.productionClientFactory()

    /// Returns nil when the wake-word deployment manifest is missing or
    /// mismatched (fail closed): voice control must not start without a valid
    /// deployment threshold and verified assets.
/// - Parameter injectedCapture: the microphone source. `nil` keeps the real one; a test
    /// substitutes it so the service can be driven through its REAL assembly and start path
    /// without opening the microphone. This is the only injection point — everything else is
    /// built as the app does.
    /// Records the factory the sink is built with, so the acceptance entry uses the same one. This is
    /// the point that WIRES the entry: the same call that builds the sink's client retains its factory
    /// for acceptance, so the two cannot diverge.
    @discardableResult
    func acceptanceClientFactoryForBuild(_ injected: (() -> CloudRouteClient)? = nil) -> () -> CloudRouteClient {
        let factory = injected ?? CloudRouteSink.productionClientFactory()
        acceptanceClientFactory = factory
        return factory
    }

    // MARK: - Injection-pair checks

    /// The one coherence pair: `inference` and `modelManager` must be injected both or neither.
    /// `clientFactory`/`cloudConfig` are deliberately NOT a pair — `cloudConfig` feeds only the
    /// sink's `isConfigured` probe while `clientFactory` replaces the transport, so each stands
    /// alone. Returns a caller-facing message for a violation, nil when the shape is valid.
    static func modelPairInjectionError(
        inference: (any LfmInference)?,
        modelManager: ModelManager?
    ) -> String? {
        switch (inference != nil, modelManager != nil) {
        case (true, false):
            return "partial injection: inference was injected without modelManager — the build would fill the pair with a real ModelManager that downloads on arm; inject both or neither"
        case (false, true):
            return "partial injection: modelManager was injected without inference — the build would fill the pair with the native inference default; inject both or neither"
        default:
            return nil
        }
    }

    /// Main-actor isolated because it warms the caller-supplied TTS engine and
    /// builds the renderer, which are main-actor types. The caller chooses the
    /// engine; this method only warms it.
    @MainActor
    func buildVoiceControlService(
        // The local TTS engine, required so no caller can forget it: the real
        // engine's warmUp reaches the system speech service synchronously on a
        // cooperative-pool worker (BK 558's stall), and tests must pass a stub.
        ttsEngine injectedTtsEngine: any TtsEngineProtocol,
        audioSession: AudioSessionControlling = RealAudioSession(),
        sessionReactivator: (() throws -> Void)? = nil,
        lifecycleSink: MicLifecycleLogSink? = nil,
        conditionMonitor: LiveConditionMonitor? = nil,
        capture injectedCapture: (any AudioCaptureSource)? = nil,
        routeMonitor injectedRouteMonitor: IOSAudioRouteMonitor? = nil,
        inference injectedInference: (any LfmInference)? = nil,
        modelManager injectedModelManager: ModelManager? = nil,
        clientFactory injectedClientFactory: (() -> CloudRouteClient)? = nil,
        audioPlayer injectedAudioPlayer: CloudAudioPlayer? = nil,
        // Test-only injection: controls that must observe the FEEDBACK channel's outputs
        // (error earcons, local speech) supply the renderer; nil in production — the real
        // renderer is built unchanged.
        audioFeedbackRenderer injectedAudioFeedbackRenderer: AudioFeedbackRenderer? = nil,
        // Test-only injection: the engine's latest-started speech epoch, read at the sink's
        // render-time window arming (parity window). A control supplies its own counter so
        // identities are deterministic; nil in production - the engine's own slot.
        speechEpochOfSpeechInFlight injectedSpeechEpochOfSpeechInFlight: (() -> UInt64)? = nil,
        playbackSink injectedPlaybackSink: VoicePlaybackSink? = nil,
        graceTimeout injectedGraceTimeout: TimeInterval? = nil,
        cloudConfig injectedCloudConfig: CloudConfig? = nil,
        asrBackend injectedBackend: (() -> AsrBackend?)? = nil,
        onInputRoutingFinished: (@MainActor (IntentRoutingInput) -> Void)? = nil,
        // Listening backstop (spec Task 10), constructor-injected like every
        // other hook: a control supplies its own tick scheduler (and drives
        // the tick closure itself) and mic-permission source; nil/production
        // defaults run the 60 s timer and the real session permission.
        scheduleRecoveryTick: (@MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> (() -> Void)?)? = nil,
        isMicPermissionGranted: (() -> Bool)? = nil,
        testInputBarrier: (@Sendable (IntentRoutingInput) async throws -> Void)? = nil,
        onInputBarrierSettled: (@Sendable (IntentRoutingInput, VoiceControlService.InputBarrierOutcome) -> Void)? = nil,
        onInputTerminal: (@Sendable (IntentRoutingInput, VoiceControlService.InputTerminalOutcome) -> Void)? = nil,
        parsedIntentObserverFactory: (@Sendable (IntentRoutingInput) -> VoiceControlService.ParsedIntentObserver?)? = nil,
        preparedObserverFactory: (@Sendable (IntentRoutingInput) -> CloudRouteSink.PreparedObserver?)? = nil,
        // Test-only injection: a control that must prove the service reads the sink through the
        // protocol's optional member (never a downcast) supplies a conformer that has no sink.
        // Nil in production — the real executor is built unchanged.
        injectedExecutor: (any VoiceIntentExecuting)? = nil,
        // Test-only injection: a control that must park INSIDE execution (a slow cloud dial, a
        // long local action) supplies a decorator applied to the real executor. Nil in
        // production — the real executor is used unchanged.
        executorDecorator: ((any VoiceIntentExecuting) -> any VoiceIntentExecuting)? = nil,
        isPlaybackActive: @escaping () -> Bool = { PlaybackManager.shared.isAudioSessionInUse },
        // Test-only injection: a control replaces the MODEL's decision while keeping the rest of
        // the pipeline (capture registration, routing, provenance) real. Without this a control
        // must supply audio the real model happens to classify as speech, which makes the test
        // depend on an external recording that a clean checkout does not have.
        injectedSpeechClassifier: SpeechFrameClassifier? = nil,
        // Test-only injection: a control that must hear the wake word through the real gate and
        // engine supplies a detector that detects; nil in production — the bundled detector is
        // built unchanged.
        injectedWakeWordDetector: WakeWordDetectorProtocol? = nil,
        // Constructor injection only: a control replaces Apple's translation-model answer so
        // the gate's translation condition can be exercised without a system model installed.
        translationReady: @escaping @Sendable (String) async -> Bool = { language in
            await AppleTranslationTranslator().isReady(sourceLanguage: language)
        },
        voiceLanguage: @escaping () -> String = { VoiceLanguages.current() }
    ) -> VoiceControlService? {
        // THE PAIR RULE first, before any wiring: `inference` and `modelManager` are one
        // coherence pair. The mixed branch below used to fill a missing half with a production
        // default — `ModelManager()` reaches the network on arm — so a partial injection
        // silently bypassed an offline fixture and leaked real downloads into unrelated tests.
        // A partial injection is a caller bug; refuse it at build time instead of quietly
        // rebuilding the hazard.
        if let pairError = VoiceControlAssembly.modelPairInjectionError(
            inference: injectedInference,
            modelManager: injectedModelManager
        ) {
            preconditionFailure(pairError)
        }
        // Test-only injection: a controlled (short) clock lets a control hold actual playback
        // PAST the grace timeout without real sleeps of 30s.
        let gracePeriodSignal = GracePeriodSignal(timeout: injectedGraceTimeout ?? 30.0)
        let conversationManager = CloudConversationManager()
        // Keep the manager's live origin in step with the window that actually opens. The
        // sink reads the origin from the INTENT (captured at dispatch), so this only supplies
        // the value that decides whether a captured origin is still live.
        // The live-origin binding is owned by the SERVICE (see `wireLiveOriginBinding`): a
        // subscription stored here would be cancelled the moment this build call returns, leaving
        // the manager unaware of every window that opens.

        let routeMonitor = injectedRouteMonitor ?? IOSAudioRouteMonitor(gracePeriodSignal: gracePeriodSignal, audioSession: audioSession)
        let playbackManager = PlaybackManager.shared
        // REAL playback context (an eligible episode exists, playing or paused) — the independent
        // source both the gate's context and the grace signal's backgrounding decision consult.
        // A cloud/grace hold is never a context source (spec 3893cd55).
        let playbackContextAvailable: () -> Bool = { [weak playbackManager] in
            guard let playbackManager else { return false }
            let context = DefaultPlaybackContextProvider(
                playbackState: playbackManager,
                fingerprintMapper: FingerprintTimingManager.shared,
                cloudPlaybackContextState: CloudPlaybackContextState()
            ).current()
            return context != nil
        }
        gracePeriodSignal.playbackContextAvailable = playbackContextAvailable
        let conditionMonitor = conditionMonitor ?? LiveConditionMonitor(
            gracePeriodSignal: gracePeriodSignal,
            // Real context changes through the SHARED production publisher: a track change
            // (episode loaded/cleared) or playback ending re-samples the ACTUAL provider rather
            // than assuming a direction.
            playbackContextPublisher: PlaybackContextConditionSource
                .production(provider: playbackContextAvailable).publisher,
            // What first-run setup allows right now: the gate listens only on steps 3 and 4, and
            // step 3 runs the bundled wake-word stage before the models (voice-control-core.md:
            // SetupAllowsListening, the step-3 ModelsReady exception).
            setupListening: SetupListening.current()
        )
        let interruptionHandler = self.interruptionHandler

        let locale = Locale.current
        guard let asrBackend = resolveAsrBackend(locale: locale, override: injectedBackend) else {
            let lang = VoiceLanguages.current(appLanguage: locale.language.languageCode?.identifier)
            FileLog.shared.addMessage(
                "[VoicePipeline] unsupported locale \(lang) — voice control disabled (no Whisper product route)"
            )
            return nil
        }

        // Deployment threshold comes from the eval manifest (recognition-pipeline.md
        // "Threshold"). A missing manifest or hash mismatch disables voice control.
        let wakewordDir = bundleURL("melspectrogram.ort").deletingLastPathComponent()
        let manifestURL = wakewordDir.appendingPathComponent("auris_eval.json")
        let thresholdResult = WakeWordThresholdLoader.loadDeployment(manifestURL: manifestURL, modelDirectory: wakewordDir)
        guard case .success(let deployment) = thresholdResult else {
            if case .failure(let error) = thresholdResult {
                FileLog.shared.addMessage("[VoicePipeline] Wake-word threshold load failed: \(error). Voice control disabled (fail closed).")
            }
            return nil
        }

        let wakeWordDetector: WakeWordDetectorProtocol = injectedWakeWordDetector ?? WakeWordDetector(
            melModel: bundleURL("melspectrogram.ort"),
            embedModel: bundleURL("embedding_model.ort"),
            classifierModel: bundleURL("auris.ort"),
            threshold: deployment.threshold,
            verifiedModelIdentity: deployment.identity
        )

        // Injectable so a test can supply a player built with its own offline-rendering
        // configuration and output judgement; production takes the default, a plain player.
        let cloudAudioPlayer = injectedAudioPlayer ?? CloudAudioPlayer()

        // Classified speech, not a fixed energy level. A room whose ambient noise sits above
        // 0.020 makes every frame "speech" under the energy rule, so no silence endpoint arrives
        // and the utterance never closes — measured as a single utterance growing without limit.
        //
        // No fallback: if the model cannot be loaded the segmenter is told so and dispatches
        // nothing, because the energy rule is precisely the failure being removed. Reporting
        // normal listening while running it would hide the defect behind a working-looking UI.
        let speechClassifier = injectedSpeechClassifier ?? SileroSpeechFrameClassifier.bundled()
        let vadSegmenter = NativeVadSegmenter(
            threshold: 0.020,
            classifier: speechClassifier
        )
        if speechClassifier == nil {
            vadSegmenter.reportClassifierUnavailable("silero_vad.onnx could not be loaded from the app bundle")
        } else if injectedSpeechClassifier != nil {
            FileLog.shared.addMessage("[VoicePipeline] speech classifier injected by a control")
        }
        let asrEngine = VoiceAsrEngine(
            capture: injectedCapture ?? NativeAudioCapture(isPlaybackActive: isPlaybackActive),
            segmenter: vadSegmenter,
            backend: asrBackend,
            signalFilter: SignalFilter(),
            wakeWordDetector: wakeWordDetector,
            gracePeriodSignal: gracePeriodSignal,
            clock: SystemMonotonicClock(),
            wakeThreshold: deployment.threshold,
            translationStage: AppleTranslationTranslator()
        )
        // Same-speaker check (recognition-pipeline.md "Same-speaker check during grace").
        // Built ONLY where the check is enabled: the flag is off in release
        // builds until a threshold is pinned from the recording set. The model
        // loads when grace opens and the reference is dropped when it closes,
        // so nothing outlives the window; where the flag is off, no model is
        // downloaded and the engine never runs a check.
        if FeatureFlag.speakerCheck.enabled {
            // The model is downloaded under "ASR Model Hosting" with the ASR model;
            // until that copy exists the loader answers nil, every check is an error,
            // and an error proceeds. Nothing here runs where the flag is off.
            let speakerCheckController = SpeakerCheckController(loadEngine: { await SpeakerCheckModel.load() })
            asrEngine.speakerCheckController = speakerCheckController
            // Submitted on the signal's own thread: the window order is the order
            // the signal saw, not the order its tasks got scheduled.
            gracePeriodSignal.onWindowOpened = { speakerCheckController.graceOpened() }
            gracePeriodSignal.onWindowClosed = { speakerCheckController.graceEnded() }
        }
        // Voice-sharing composition (production). The collector observes the engine with production
        // defaults for membership/epoch/session; consent loss on the coordinator's gate — membership
        // withdrawal, sign-out, refresh observing the switch off, and the SCHEDULED lease-EXPIRY
        // TRIGGER — routes straight into the collector's purge. The feature itself stays disabled
        // until the owner approves activation; wiring exists so consent loss acts on real audio the
        // moment anything upstream produces it.
        // The queue-backed contribution sink (round 62/63): collector event → encoder → durable
        // queue entry. The gate reads the user's sharing decision on every event, so no upload
        // work is minted until the user shares and the owner approves activation.
        // Encode/queue failures are logged (opaque IDs only) and dropped — never into the
        // recognition pipeline.
        let queueRoot = VoiceSharingQueue.defaultRoot()
        let contributionQueue = VoiceSharingQueue(
            root: queueRoot,
            // THE DAILY KEEP LIMIT: checked, written and charged inside the queue's
            // actor-isolated publish section, against the same account-scoped store
            // that holds the sharing choice. A slot is consumed only by a
            // successful publication.
            localDay: { VoiceControlAssembly.localDayToday() },
            canKeep: { account, day in
                VoiceSharingEnrollmentStore.shared.canKeepToday(forAccount: account, onLocalDay: day)
            },
            chargeKeep: { account, day in
                VoiceSharingEnrollmentStore.shared.chargeKeep(forAccount: account, onLocalDay: day)
            },
            // The capture's account, read ONCE per publication and carried through the charge.
            accountForPublication: { VoiceSharingEnrollmentStore.shared.currentScopeForObservers },
            // WHO OWNS THE STORE: the capture's account rides with its bytes and is checked
            // against this inside `publish`.
            ownerForPublication: { VoiceSharingEnrollmentStore.shared.currentScopeForObservers },
            // The keep conditions for audio already on disk, including a legacy folder:
            // a clip today's rules would never keep is never offered for upload.
            admit: { wav, metadata in VoiceSharingDirectSink.keepsQueuedAudio(wav, metadata: metadata) },
            log: { FileLog.shared.addMessage("[VoiceSharing] \($0)") })
        // Anything left under a temporary name at startup is deleted: a process that died mid-write
        // never published a valid recording.
        // Startup is the only place temp folders are swept: doing it on every write would let one
        // publication delete another's staging folder.
        Task { await contributionQueue.removeTemporaryEntries() }

        // PRODUCTION wire (spec 18:38Z): the real transport (bearer credential + the configured
        // endpoint, fail-closed on either) feeding the uploader feeding the serialized scheduler.
        // The whole chain sits behind the live authorization gate, so nothing here can mint a
        // request without eligibility AND a credential: consent and the authorization gate are
        // what hold uploads back, and the trigger's own guards re-check both before draining.
        // IDENTITY pin: `permitsCollection` answers "may this
        // account collect NOW", which is not the question a queued entry asks. An entry queued
        // under one enrollment epoch must not be uploaded after the account's epoch moves, even
        // when the new epoch also permits collection. The pin is sampled from the SAME store the
        // policy folds on, so account switch and re-enrollment both invalidate it.
        // The PER-ENTRY binding above owns the "may this entry go out" decision. A construction-time
        // pin must not also veto it: that froze identity at assembly time, blocking every new entry
        // after a re-enrollment and admitting stale entries after a rebuild.
        // SIMPLIFIED contract: one authorization gate — the ordinary
        // authenticated session plus the user's sharing choice. The policy snapshot/lease no
        // longer gates uploads; the server re-checks enrollment/enablement at accept.
        // THE one consent decision: shared by capture, sink
        // and upload. Ordinary session + affirmative sharing choice + no explicit consent loss.
        // The server re-checks enrollment at accept; no policy/readiness check.
        let uploadAuthorized: () -> Bool = {
            ServerSettings.userId != nil
                && VoiceSharingEnrollmentStore.shared.consentAllowsCollection
                // accounts.md "Terms acceptance": automatic uploads pause while
                // the account has not accepted the current terms. One gate, so
                // queue admission, collection and the upload pass all hold.
                && ServerSettings.accountTermsCurrent
        }
        // ONE identity reader for the whole upload path: queue, uploader and transport all
        // consult it, so the fence spans admission, credential acquisition and settlement.
        // The signed-in account and the epoch it is enrolled under, as a plain pair. An entry whose
        // recorded epoch differs is deleted rather than sent: it belongs to an epoch that is gone.
        let uploadIdentity: () -> (account: String, epoch: String)? = {
            guard let account = ServerSettings.userId else { return nil }
            guard let epoch = VoiceSharingEnrollmentStore.shared.persistedEnrollmentEpochForProvenance
            else { return nil }
            return (account, epoch)
        }
        // SPEC ruling: Voice Sharing selects the Auris provider on every build where
        // sharing is enabled, ignoring the assistant's routing flag and the gateway-cutover gate. With no
        // configured origin there is no credential to present, so sharing is unavailable rather than
        // falling back to a static identity the account route must refuse.
        // Sharing endpoints use the CONFIGURED origin (not the cutover-gated one) so authentication and
        // the requests it authorizes agree, per reviewer on b658801c6. Resolved LIVE per request, not
        // captured once: a captured origin lets auth mint for the new origin while upload still targets
        // the old one after an origin change.
        let voiceSharingTokenProvider = CloudTokenProviderRouter.voiceSharingProvider()
        if voiceSharingTokenProvider == nil {
            FileLog.shared.addMessage("[VoiceSharing] sharing unavailable: no Auris origin configured")
        }
        // The off still to be sent rides the upload trigger's wakes. It is wired through the box
        // below because the resend LIVES on the settings model, which is created after the trigger.
        let accountModelBox = VoiceSharingAccountModelBox()
        let uploadTrigger = voiceSharingTokenProvider.map { provider in
            makeVoiceSharingUploadTrigger(
                queue: contributionQueue, isAuthorized: uploadAuthorized, currentIdentity: uploadIdentity,
                baseURLProvider: { CloudConfig.shared.configuredOrigin },
                tokenProvider: provider,
                resendPendingOff: { await accountModelBox.model?.resendPendingOff() })
        }
        // The settings MODEL is wired here, in production, with the real live reads (reviewer
        // 8ae2b980): the policy's effective permit, the enrollment store's effective enrollment,
        // and the store's local opt-in. Each returns `nil` when it cannot answer, which the model
        // renders as `unknown` rather than inventing an opt-out.
        let settingsModel = VoiceSharingSettingsModel(
            queue: contributionQueue,
            isCollectionPermitted: { uploadAuthorized() },
            // TRI-STATE: no authoritative projection yet ⇒ unknown, not "not enrolled".
            isAccountEnrolled: { VoiceSharingEnrollmentStore.shared.currentEnrollmentAnswer },
            isLocallyOptedIn: { VoiceSharingEnrollmentStore.shared.currentState.localOptIn },
            // Coherence stamps: the account the reads belong to and the enrollment generation that
            // moves when intent/membership changes. A read taken across a move is detected and the
            // whole snapshot degrades to `unknown` rather than mixing two moments.
            coherenceAccount: { ServerSettings.userId },
            coherenceGeneration: { VoiceSharingEnrollmentStore.shared.currentEnrollmentGeneration },
            coherenceVersion: { VoiceSharingEnrollmentStore.shared.activeEnrollmentEpoch })
        // A published recording IS uploadable work: encoding happens here, then the queue publishes
        // the folder in one rename, then a drain is requested.
        let contributionSink = VoiceSharingDirectSink(
            queue: contributionQueue,
            isEnabled: { uploadAuthorized() },
            encoderProvenance: {
                VoiceSharingContributionEncoder.Provenance(
                    platform: "ios",
                    appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                    build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                    captureSessionID: UUID().uuidString,
                    models: .init(vad: nil, wakeword: nil, asr: nil, translation: nil, router: nil),
                    conversionVersion: "v1")
            },
            requestUploadDrain: { [weak uploadTrigger] in uploadTrigger?.trigger() })
        // No capture allowance: daily quota is metered
        // from ACTUAL accepted bytes at the server, so capture no longer acquires, reserves or
        // checks any prepaid allocation. The ledger, provisioner and capability objects are not
        // constructed at all — removing only the collector's guard would have left a provisioner
        // still requesting allowances on every policy exchange.
        let contributionCollector = VoiceSharingCollector(
            // Capture gate = the same consent truth as upload (session + sharing choice).
            isCollectionPermitted: uploadAuthorized,
            // CONNECTED capture entry, second half: admission ALSO requires the
            // completion wait limit — a nil limit closes the gate before the allowance is ever
            // consulted (collector: `guard outcomeWaitLimit != nil`). Without this the provisioned
            // allowance is real but unreachable: consent live, allowance issued, zero captures.
            outcomeWaitLimit: VoiceSharingCollector.OutcomeWaitLimit(
                milliseconds: 15_000, ceilingMilliseconds: 15_000),
            // THE route rule's production source, read live. The collector keeps
            // only external wired and Bluetooth microphones (plus car audio; iOS
            // cannot tell Bluetooth headsets from car kits) and discards the
            // built-in microphone, USB and any input it cannot identify.
            selectedInputPort: {
                // The SEGMENT's identity for the selected input: its port type AND
                // the device's own UID. Type alone cannot tell two headsets apart,
                // and a route that leaves and returns keeps its type.
                let session = AVAudioSession.sharedInstance()
                guard let input = session.currentRoute.inputs.first else { return nil }
                // The OUTPUT decides one row of the spec's table: a USB microphone is
                // `Isolated` only while playback is also on USB.
                return VoiceSharingCollector.SelectedInput(
                    port: input.portType.rawValue, uid: input.uid,
                    outputPort: session.currentRoute.outputs.first?.portType.rawValue)
            },
            sink: { event in
                // The collector hands segments over synchronously; publication is the queue
                // actor's, so it is handed off rather than blocking the capture path.
                Task { await contributionSink.handle(event) }
            }
        )
        asrEngine.contributionCollector = contributionCollector
        // THE route rule's mid-speech observation: the route monitor re-reads and
        // republishes on AVAudioSession's routeChangeNotification, so every real
        // route change reaches a LIVE capture while it is open — not only at a
        // segment's start or end. The collector latches the first divergence.
        routeMonitor.$currentRoute
            .dropFirst()
            .sink { [weak contributionCollector] _ in contributionCollector?.routeDidChange() }
            .store(in: &cancellables)
        // The COLLECTOR owns its registration: a held sink or queued drain can keep the collector
        // alive after the engine is gone, and that collector must still be purged at consent loss.
        // Consent loss purges BOTH holders of retained contribution state: the collector's
        // in-memory capture/FIFO, and the durable queue (any entry prepared before the gate
        // closed, ready or not). Cleanup failures inside purge leave entries retained + charged.
        // AUTHORIZATION invalidation goes through the REAL production path:
        // this handler is the coordinator's single gate-lost signal — withdrawal, sign-out, the
        // refresh observing the switch off, and the scheduled lease-expiry trigger. It must reach
        // the SINK's revocation generation, not just purge storage, or a queued event from the
        // superseded epoch could publish after the switch reads true again.
        // Re-login recovery: identityBecameReadable must INITIATE the normal
        // refresh, not merely permit a later one. Wired here where Firebase is configured; the
        // coordinator's default is a no-op so tests can drive the sequence without Firebase.
        if let uploadTrigger {
            installVoiceSharingGateLoss(
                collector: contributionCollector, uploadTrigger: uploadTrigger,
                queue: contributionQueue, coordinator: .shared)
        }


        // One emitted-PCM reference for the whole session: the cloud-answer renderer
        // feeds it, and the engine correlates against it. Without a producer the
        // reference stays empty and the filter cannot fire.
        let echoReference = PlaybackEchoReference()
        cloudAudioPlayer.emittedPCMReference = echoReference
        asrEngine.setEchoReference(echoReference)

        // One handoff serves every producer whose audio the microphone can hear. It exists
        // because the reference's append drops old samples with a memmove inside its lock,
        // and a producer that appends from a deadline-bound callback can wait on that. The
        // capacity is in blocks: at this size a saturated handoff drops rather than blocks,
        // which leaves a visible gap in the reference instead of stalling the producer.
        let echoHandoff = EchoReferenceHandoff(reference: echoReference, capacity: 8)
        // The cloud player's render positions travel through the SAME mapping as every other
        // producer's. Its samples are appended directly — it is not on a deadline callback —
        // but an anchor must still be matched to the block that contains it, or queue lead puts
        // second-turn audio at a position its own earlier blocks occupy (PR #49 review comment
        // 4305981528). Set here because the assembly holds both sides.
        cloudAudioPlayer.echoReferenceHandoff = echoHandoff
        // The episode renderer publishes what it emits into this handoff. Set from here
        // because the assembly holds both sides: the reference belongs to the voice layer and
        // the renderer to playback. The renderer reads it inside `#if !APPCLIP`, since the
        // App Clip compiles that file and has no voice layer to publish to.
        EffectsPlayer.echoReferenceHandoff = echoHandoff

        // ASR/LFM preload stays in VoiceControlService.startIfAllowed (once),
        // not here — assembly must not download/init models before the service
        // arms (cellular + memory cost when voice is off).

        let intentRouter = injectedInference == nil && injectedModelManager == nil
            ? LfmIntentRouter()
            : LfmIntentRouter(modelManager: injectedModelManager!,
                              inference: injectedInference!)

        let analyticsService = DefaultAnalyticsService()
        let voiceAnalytics = VoiceAnalytics(analytics: analyticsService)
        asrEngine.onSpeakerCheck = { [weak voiceAnalytics] dropped in
            voiceAnalytics?.recordSpeakerCheck(dropped: dropped)
        }
        let cloudPlaybackContextState = CloudPlaybackContextState()
        let playbackContextProvider = DefaultPlaybackContextProvider(
            playbackState: playbackManager,
            fingerprintMapper: FingerprintTimingManager.shared,
            cloudPlaybackContextState: cloudPlaybackContextState
        )

        // Test-only injection: a control that must observe ACTUAL local execution (e.g. a pause
        // the router classified from an English utterance) supplies a recording sink. Nil in
        // production — the real manager-backed sink is used unchanged.
        let playbackSink = injectedPlaybackSink ?? PlaybackManagerSink(playbackManager: playbackManager)
        // ONE pending confirmation store per service: the sink begins, carries and settles it,
        // and the service's routing path reads it to decide whether an utterance answers a
        // pending question or preempts the flow (voice-intents.md > Multi-turn and Confirmation).
        let pendingConfirmations = PendingConfirmationStore()
        let baseExecutor = VoiceIntentExecutor(
            playbackSink: playbackSink,
            effectsSink: EffectsManagerSink(playbackManager: playbackManager),
            volumeSink: VolumeManagerSink(),
            sleepSink: SleepTimerSink(playbackManager: playbackManager),
            chapterSink: ChapterSink(playbackManager: playbackManager),
            bookmarkSink: BookmarkSink(playbackManager: playbackManager),
            queueSink: QueueSink(playbackManager: playbackManager, dataManager: .shared),
            playbackQuerySink: PlaybackQuerySink(playbackManager: playbackManager),
            statsQuerySink: StatsQuerySink(dataManager: .shared),
            cloudRouteSink: CloudRouteSink(
                clientFactory: acceptanceClientFactoryForBuild(injectedClientFactory),
                // ONE ACCOUNT-STATE GATE (merge of the two PRs' guards): the live sign-in read
                // (the syncing email, not userId — older email logins can have a nil userId
                // until a network backfill succeeds, and those users are signed IN) and the
                // stored terms state, read at the moment of use. Signed out opens the sign-in
                // sheet over whatever is topmost — the same pattern the podcast page uses for
                // login-required actions; terms-held re-opens the updated-terms notice. Local
                // playback commands are never routed to this sink, so they keep working.
                accountBlock: {
                    guard SyncManager.isUserLoggedIn() else { return .signedOut }
                    return ServerSettings.accountTermsCurrent(defaults: .standard) ? nil : .termsNotCurrent
                },
                onAccountBlocked: { [signInSheetPresenter] block in
                    switch block {
                    case .signedOut:
                        signInSheetPresenter.presentSignInSheet()
                    case .termsNotCurrent:
                        Task { @MainActor in TermsNoticePresenter.presentFromKeyWindow() }
                    }
                },
                // PARITY WINDOW (Android parity): the straggler window reads the engine's
                // latest-started speech epoch DIRECTLY at render, so a speech that started
                // just before the render is in the armed value even if its onset callback
                // (echo-gated, main-queue hopped) has not reached the sink yet.
                // Grace contract: expiry holds while the answer is actually draining/playing and
                // resumes exactly once at the real stop — identity-bound to the turn's window.
                isConfigured: { !(injectedCloudConfig ?? CloudConfig.shared).baseUrl.isEmpty },
                audioPlayer: cloudAudioPlayer,
                playbackManager: playbackManager,
                playbackSink: playbackSink,
                fingerprintMapper: FingerprintTimingManager.shared,
                playbackPositionMs: {
                    Int64((playbackManager.currentTime * 1000).rounded())
                },
                cloudPlaybackContextState: cloudPlaybackContextState,
                analytics: voiceAnalytics,
                // The live origin is the grace window's generation: a turn dispatched under
                // an older window is refused rather than given a replacement conversation.
                // Exactly-once records for server-identified operations (wire contract rev
                // da327e624): durable before effect. A nil store (no Application Support) simply
                // leaves the sink without a journal — refusals still report through the transport.
                operationJournal: {
                    let store = FileOperationRecordStore(
                        url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                            .appendingPathComponent("cloud-operation-journal.json")
                    )
                    let journal = OperationJournal(store: store)
                    // PRODUCTION restart recovery: any operation a previous process left in
                    // progress is reconstructed as typed `unknown` (persisted, never re-executed)
                    // at assembly time, so the first claim of that id after restart replays the
                    // recorded unknown rather than re-running the effect.
                    for operationID in journal.interruptedOperationIDs() {
                        journal.reconstructInterrupted(operationID)
                    }
                    return journal
                }(),
                conversationManager: conversationManager,
                conversationSelectionProvider: { [weak gracePeriodSignal] in
                    // A wake opens a window; a recognised command continues the current one.
                    (gracePeriodSignal?.isActive ?? false) ? .followUp : .wakeWord
                },
                // Grace contract: expiry holds from the turn's ADMITTED dispatch through done
                // and the actual drain/stop; token ownership — each hold releases only itself,
                // and the last release resumes the interval exactly once.
                onGracePlaybackHoldBegin: { origin in
                    gracePeriodSignal.beginPlaybackHold(forGeneration: origin ?? -1)
                },
                onGracePlaybackHoldEnd: { token in
                    gracePeriodSignal.endPlaybackHold(token)
                },
                // Eligibility survives the window it was admitted under (voice-control-core.md:270),
                // so the dispatch fence must admit a claimed-but-expired origin. This is the
                // PRODUCTION registration path; the authority reads the live admission state.
                admittedWorkAuthority: { gracePeriodSignal.admittedWorkAuthority },
                // The dispatch is recorded where it is actually ADMITTED (the sink's boundary),
                // not at the claim: a claimed-but-refused turn must stay fenced as stale work,
                // while a dispatched turn must never be discarded by a later wake.
                dispatchAdmissionBoundary: { gracePeriodSignal.markTurnDispatched(utteranceId: $0) },
                speechEpochOfSpeechInFlight: injectedSpeechEpochOfSpeechInFlight ?? { asrEngine.speechEpochOfSpeechInFlight },
                // A pause the user makes while the answer hold is active must survive the
                // hold's release (cloud-assistant.md → playback hold).
                hostPauseObserver: HostPauseNotificationObserver(),
                // The app-owned confirmation (voice-intents.md > Multi-turn and Confirmation) and
                // the voice feedback send: a confirmed `feedback.send` goes through the SAME
                // reporter as the Settings form, tagged `source: voice_feedback`.
                pendingConfirmations: pendingConfirmations,
                feedbackSender: { message, source in
                    let log = await FileLog.shared.mainLogFileAsString()
                    return FeedbackReporter.send(message: message, log: log, source: source)
                },
                uiLanguageProvider: { CloudRouteSink.uiLanguageFromLocale() }
            ),
            playbackContextProvider: playbackContextProvider,
            gracePeriodSignal: gracePeriodSignal,
            analytics: voiceAnalytics
        )
        let executor = injectedExecutor ?? (executorDecorator?(baseExecutor) ?? baseExecutor)
        let audioEngine = AVAudioEngine()
        let earconPlayer = EarconPlayer(engine: audioEngine)
        // The earcon player is the second producer of emitted audio, after the cloud
        // renderer. An earcon is audible to the microphone, so it belongs in the same
        // reference; without it, a chime played while the user speaks forms a segment the
        // filter cannot recognise as our output and the utterance is transcribed as if
        // the user had said it.
        earconPlayer.emittedPCMReference = echoReference
        earconPlayer.handoff = echoHandoff
        let audioRenderer = injectedAudioFeedbackRenderer
            ?? AudioFeedbackRenderer(earconPlayer: earconPlayer, ttsEngine: injectedTtsEngine)
        // AN INTERRUPTED READ-BACK CANCELS ITS PENDING CONFIRMATION (voice-intents.md > feedback):
        // the confirmation lasts only while the listener hears the read-back; cut off mid-line by
        // anything other than the listener's own reply (a reply is answered by its own turn, which
        // settles the pending record before its response renders), nothing is left to say "yes"
        // to. Matching on the question leaves every other line's interruption alone.
        audioRenderer.onResponseInterrupted = { [weak pendingConfirmations] response in
            let spoken: String?
            switch response {
            case .spoken(let line): spoken = line.text
            case .combined(_, let line): spoken = line.text
            default: spoken = nil
            }
            guard let spoken else { return }
            if let cancelled = pendingConfirmations?.cancelIfQuestion(spoken) {
                FileLog.shared.addMessage(
                    "[VoicePipeline] pending confirmation cancelled (readback_interrupted) tool=\(cancelled.tool) action=\(cancelled.action)"
                )
            }
        }

        // Pre-warm TTS engine so first speak has no init penalty.
        // Language is the spoken localization — the chosen voice language's bundle when it
        // carries the templates, else the app's own — the same decision `resolve` makes, so
        // warm-up and the spoken lines it will voice cannot disagree. (`resolveForUserLocale`
        // is deliberately different: it falls back to the user's own locale and never to
        // English.)
        let language = SpokenTemplateResolver.spokenLanguage()
        // Warmed off the launch path: resolving a voice reaches the system speech
        // service, so awaiting it here would hold up service construction.
        Task { @MainActor in await injectedTtsEngine.warmUp(language: language) }

        let service = VoiceControlService(
            conditionMonitor: conditionMonitor,
            routeMonitor: routeMonitor,
            interruptionHandler: interruptionHandler,
            sessionReactivator: sessionReactivator ?? { [audioSession] in try audioSession.setSessionActive(true) },
            lifecycleSink: lifecycleSink,
            asrEngine: asrEngine,
            wakeWordDetector: wakeWordDetector,
            intentRouter: intentRouter,
            executor: executor,
            audioRenderer: audioRenderer,
            pendingConfirmations: pendingConfirmations,
            gracePeriodSignal: gracePeriodSignal,
            liveOriginManager: conversationManager,
            analytics: voiceAnalytics,
            contributionCollector: contributionCollector,
            isPlaybackActive: isPlaybackActive,
            onInputRoutingFinished: onInputRoutingFinished,
            scheduleRecoveryTick: scheduleRecoveryTick,
            isMicPermissionGranted: isMicPermissionGranted ?? { AVAudioSession.sharedInstance().recordPermission == .granted },
            testInputBarrier: testInputBarrier,
            onInputBarrierSettled: onInputBarrierSettled,
            onInputTerminal: onInputTerminal,
            parsedIntentObserverFactory: parsedIntentObserverFactory,
            preparedObserverFactory: preparedObserverFactory,
            translationReady: translationReady,
            voiceLanguage: voiceLanguage
        )
        // An absent sharing origin disables SHARING only. Returning nil here took out the whole Voice
        // Control service — a working feature broken because an unrelated one is unconfigured, which is
        // failing wide rather than closed. The service is always constructed; with no upload trigger it
        // simply has no voice-sharing lifetime attached.
        if let uploadTrigger {
            // The resend needs the ACCOUNT model (the half that can send a request). It is
            // created here, after the trigger, and registered in the box the trigger reads.
            if let provider = voiceSharingTokenProvider {
                accountModelBox.model = VoiceSharingAccountModel(
                    client: VoiceSharingAccountClient(tokenProvider: provider),
                    disclosureVersion: VoiceSharingDisclosure.productionVersion)
            }
            return installVoiceSharingLifetime(
                on: service, settingsModel: settingsModel, uploadTrigger: uploadTrigger,
                enrollmentStore: .shared,
                queue: contributionQueue)
        }
        service.voiceSharingLifetime = nil
        return service
    }

    /// The production upload chain: one queue, one uploader, one loop. Injection changes sources,
    /// not the wiring under test.
    func makeVoiceSharingUploadTrigger(
        queue: VoiceSharingQueue,
        isAuthorized: @escaping () -> Bool,
        currentIdentity: @escaping () -> (account: String, epoch: String)?,
        baseURLProvider: @escaping () -> String = { CloudConfig.shared.baseUrl },
        tokenProvider: CloudTokenProviding,
        session: URLSession? = nil,
        clock: @escaping () -> Date = Date.init,
        resendPendingOff: (() async -> Void)? = nil
    ) -> VoiceSharingUploadTrigger {
        // `nil` lets the transport build its own session with the elapsed-time budget. Passing
        // `.shared` here would silently discard that budget in production.
        let transport = VoiceSharingUploadTransport(
            baseURLProvider: baseURLProvider, tokenProvider: tokenProvider, session: session)
        let uploader = VoiceSharingUploader(
            queue: queue,
            send: { entry, stillPermitted in
                // Consent and identity are re-read as late as possible: after the credential is in
                // hand, right before the bytes would leave the device.
                await transport.send(entry: entry, stillPermitted: stillPermitted)
            },
            refreshSignIn: { await transport.refreshSignIn() },
            currentIdentity: currentIdentity,
            sharingEnabled: isAuthorized,
            now: clock,
            log: { FileLog.shared.addMessage("[VoiceSharing] \($0)") })
        return VoiceSharingUploadTrigger(
            uploader: uploader, isAuthorized: isAuthorized,
            cancelInFlight: { transport.cancelInFlight() },
            resendPendingOff: resendPendingOff)
    }


    /// Keep revocation subscribed for as long as the collector can retain contribution audio.
    func installVoiceSharingGateLoss(
        collector: VoiceSharingCollector,
        uploadTrigger: VoiceSharingUploadTrigger,
        queue: VoiceSharingQueue,
        coordinator: VoiceSharingCoordinator,
        // Injectable so the focused control can drive the PRODUCTION handler;
        // production resolves the real consent truth.
        sessionAlive: @escaping () -> Bool = { ServerSettings.userId != nil },
        consentGone: @escaping () -> Bool = { VoiceSharingEnrollmentStore.shared.consentGoneForPurge },
        // Injectable diagnostic sink (incident): production logs to FileLog; controls
        // assert the exact purge decision line without touching the log store.
        log: @escaping (String) -> Void = { FileLog.shared.addMessage($0) }
    ) {
        collector.gateLostSubscription = coordinator.registerGateLostHandler {
            [weak collector, weak uploadTrigger] in
            // THE suspected cause of the silent queue wipes, AND not A CONFIRMED one. On
            // staging lost ~32 durable entries with zero accepted records, and this handler purged
            // on every gate closure — including the old policy snapshot flapping "no installed
            // snapshot". That is a mechanism that WOULD explain the loss, but the incident's cause
            // remains UNRESOLVED (the retention behaviour observed afterwards does not identify
            // which path removed those entries). Do not cite this as the established root cause.
            // Under
            // the simplified contract gate closure is not consent withdrawal; the
            // only purge is the user's explicit opt-out (settings) — see SettingsModel.
            collector?.gateLost()
            uploadTrigger?.stop()
            // explicit WITHDRAWAL (local opt-out, server withdrawal, sign-out)
            // still clears pending recordings; TEMPORARY loss (policy flap, network, listening)
            // must retain them. Consent truth, not the gate event, decides the purge.
            // INCIDENT (staging): 32 durable entries were removed at 19:58 with ZERO
            // log lines. Silence is its own defect: every purge decision — keep OR clear — is
            // now logged with its cause and the reconciled counts. No audio, no credentials.
            if !sessionAlive() {
                Task {
                    let removed = await queue.deleteAll(reason: "session-gone")
                    log("[VoiceSharing] queue PURGE cause=session-gone removed: \(removed)")
                }
            } else if consentGone() {
                Task {
                    let removed = await queue.deleteAll(reason: "consent-gone")
                    log("[VoiceSharing] queue PURGE cause=consent-gone removed: \(removed)")
                }
            } else {
                log("[VoiceSharing] gate lost (temporary) — durable queue RETAINED")
            }
        }
    }

    /// The service outlives this builder; subscriptions and their dependencies must do so too.
    @discardableResult
    func installVoiceSharingLifetime(
        on service: VoiceControlService,
        settingsModel: VoiceSharingSettingsModel,
        uploadTrigger: VoiceSharingUploadTrigger,
        enrollmentStore: VoiceSharingEnrollmentStore,
        queue: VoiceSharingQueue
    ) -> VoiceControlService {
        service.voiceSharingLifetime = nil
        service.voiceSharingLifetime = VoiceSharingLifetime(
            settingsModel: settingsModel, uploadTrigger: uploadTrigger,
            enrollmentStore: enrollmentStore, queue: queue)
        return service
    }

    /// Product ASR selection for assembly/tests. Nil = unsupported locale (fail closed).
    /// - Parameter override: PER-ASSEMBLY substitution; `nil` keeps the product selector, so
    /// production is unchanged. A per-instance parameter rather than a global static, so one
    /// fixture's substitution cannot leak into a concurrently running case.
    func resolveAsrBackend(locale: Locale, override: (() -> AsrBackend?)? = nil,
                           chosenLanguageProvider: () -> String? = { OnboardingVoiceLanguageStore.shared.chosenVoiceLanguage },
                           canTranslate: Bool = VoiceLanguages.platformCanTranslate) -> AsrBackend? {
        if let override { return override() }
        // The onboarding choice wins over the phone locale: an
        // Italian phone with English chosen must get a working backend. A choice
        // outside the voice matrix is ignored — it must not ENABLE voice where
        // the locale wouldn't.
        let effective: Locale
        if let chosen = chosenLanguageProvider(),
           VoiceLanguages.isSupported(chosen, canTranslate: canTranslate) {
            effective = Locale(identifier: chosen)
        } else {
            effective = locale
        }
        return AsrBackendSelector().select(locale: effective, canTranslate: canTranslate)
    }

    private func bundleURL(_ filename: String) -> URL {
        // Run Script "Copy Wakeword Models" copies models into bundle/wakeword/
        guard let url = Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "wakeword") else {
            // Log bundle path for diagnostics — the wakeword/ dir is injected post-build.
            let bundlePath = Bundle.main.bundlePath
            let wakewordDir = (bundlePath as NSString).appendingPathComponent("wakeword")
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: wakewordDir) {
                FileLog.shared.addMessage("[VoicePipeline] Missing model \(filename) in \(wakewordDir); contents: \(contents)")
            } else {
                FileLog.shared.addMessage("[VoicePipeline] Missing model \(filename) — wakeword dir not found at \(wakewordDir)")
            }
            fatalError("Missing wakeword model in bundle: wakeword/\(filename)")
        }
        return url
    }

    // MARK: - Acceptance operator entry

    /// THE operator invocation for authenticated acceptance. It builds the SAME client the sink uses
    /// (`injectedClientFactory` when a test supplied one, else the production factory), so the harness
    /// submits through the app's real credential path, and it exports only the allowlisted fields.
    ///
    /// Reachable rather than merely callable: a caller that already holds the assembly invokes this with
    /// a nonce; nothing here reads a credential, and no authenticated request is issued unless a caller
    /// invokes it against a signed-in client.
    func runAcceptance(nonce: String, context: CloudRouteContext? = nil) async -> CloudAcceptanceHarness.Export {
        let client = acceptanceClientFactory()
        let routeContext = context ?? CloudRouteContext(episodeId: nil, clientPositionMs: nil)
        return await CloudAcceptanceHarness.run(nonce: nonce, client: client, context: routeContext)
    }
}

// MARK: - Analytics Service Bridge

/// Bridges the VoiceControl analytics protocol to the app's real `Analytics`
/// pipeline. Event names map to `AnalyticsEvent` cases (camelCase raw values are
/// emitted as snake_case via `eventName`).
private class DefaultAnalyticsService: AnalyticsService {
    func track(_ event: String, properties: [String: Any]) {
        FileLog.shared.addMessage("[VoicePipeline] event=\(event) properties=\(properties)")
        let analyticsEvent: AnalyticsEvent?
        switch event {
        case "voice_command_executed": analyticsEvent = .voiceCommandExecuted
        case "voice_router_latency": analyticsEvent = .voiceRouterLatency
        case "voice_recognition_latency": analyticsEvent = .voiceRecognitionLatency
        case "cloud_assistant_turn": analyticsEvent = .cloudAssistantTurn
        default: analyticsEvent = nil
        }
        guard let analyticsEvent else { return }
        let sendableProperties: [String: any Sendable] = properties.mapValues { value in
            if let string = value as? String { return string }
            if let double = value as? Double { return double }
            if let int = value as? Int { return int }
            if let bool = value as? Bool { return bool }
            return String(describing: value)
        }
        Analytics.track(analyticsEvent, properties: sendableProperties)
    }
}

/// Keeps the existing sharing objects and their source registrations alive with the service.
/// Holds the account model for the upload trigger's pending-off resend. The trigger is built
/// before the model (the model needs the queue the trigger was made for), so the resend reads
/// this box at WAKE time instead of capturing a model that does not exist yet.
/// TEMPORARY SEAM: the CAM++ model is not hosted yet (recognition-pipeline.md
/// "ASR Model Hosting" — the one-time R2 copy lands with the download slice).
/// Returning nil makes every check an error, which proceeds.
enum SpeakerCheckModel {
    static func load() async -> EmbeddingPass? { nil }
}

final class VoiceSharingAccountModelBox {
    var model: VoiceSharingAccountModel?
}

final class VoiceSharingLifetime {
    let settingsModel: VoiceSharingSettingsModel
    let uploadTrigger: VoiceSharingUploadTrigger
    private let enrollmentStore: VoiceSharingEnrollmentStore
    private let queue: VoiceSharingQueue
    private let enrollmentObserver: UUID
    private let foregroundObserver: NSObjectProtocol?
    private let signInObserver: NSObjectProtocol?
    private let pathMonitor: NWPathMonitor?
    private let notificationCenter: NotificationCenter

    init(settingsModel: VoiceSharingSettingsModel,
         uploadTrigger: VoiceSharingUploadTrigger,
         enrollmentStore: VoiceSharingEnrollmentStore,
         queue: VoiceSharingQueue,
         notificationCenter: NotificationCenter = .default) {
        self.settingsModel = settingsModel
        self.uploadTrigger = uploadTrigger
        self.enrollmentStore = enrollmentStore
        self.queue = queue
        self.notificationCenter = notificationCenter
        enrollmentObserver = enrollmentStore.addObserver { [weak settingsModel, weak uploadTrigger] _ in
            Task { await settingsModel?.refreshLiveState() }
            // Sign-in restored or an enrollment changed: the one entry point re-checks permission,
            // so no separate wake is needed for each source.
            uploadTrigger?.trigger()
        }
        // The advertised foreground wake. A backgrounded app may have missed the moment a retry
        // became due; returning to the foreground is the natural point to offer the queue again.
        foregroundObserver = notificationCenter.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak uploadTrigger] _ in
            uploadTrigger?.trigger()
        }
        signInObserver = notificationCenter.addObserver(
            forName: .userLoginDidChange, object: nil, queue: .main
        ) { [weak uploadTrigger] _ in
            uploadTrigger?.trigger()
        }
        // Network restored: recordings retained while offline should go out when the path is back,
        // rather than waiting for the next foreground or retry boundary.
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak uploadTrigger] (path: NWPath) in
            guard path.status == .satisfied else { return }
            uploadTrigger?.trigger()
        }
        monitor.start(queue: DispatchQueue(label: "fm.auris.voice-sharing-network"))
        pathMonitor = monitor
        // Startup: anything retained from a previous run is offered once, without waiting for an
        // unrelated event.
        uploadTrigger.trigger()
    }

    deinit {
        enrollmentStore.removeObserver(enrollmentObserver)
        if let foregroundObserver { notificationCenter.removeObserver(foregroundObserver) }
        if let signInObserver { notificationCenter.removeObserver(signInObserver) }
        pathMonitor?.cancel()
    }
}
