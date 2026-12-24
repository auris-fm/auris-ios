import Foundation
import PocketCastsUtils
import PocketCastsDataModel

protocol PlaybackContextProvider {
    func current() -> PlaybackContext?
}

protocol PlaybackStateProviding {
    var currentEpisode: BaseEpisode? { get }
    func currentTimeSeconds() -> TimeInterval
}

protocol FingerprintMappingProviding {
    func matchedReferenceTime(forPlaybackTime playbackTime: TimeInterval) -> TimeInterval?
    /// Reverse map: reference (transcript) time → playback time. Nil when unmapped.
    ///
    /// The map EXTRAPOLATES past its own anchors, so a non-nil answer is not by itself
    /// evidence that the target is matched. Use `isBracketedReference` for that question.
    func playbackTime(forReferenceTime referenceTime: TimeInterval) -> TimeInterval?
    /// The offset playback − reference already OBSERVED at the nearest covered point at or
    /// before `referenceTime` — the ads and gaps seen so far. Nil when nothing at or before
    /// the target is covered. An uncovered seek estimates the target with this offset.
    func observedOffsetSeconds(beforeReferenceTime referenceTime: TimeInterval) -> Double?
    /// Whether `referenceTime` sits on CONFIRMED matched content: bracketed by two committed
    /// anchors no further apart than a matched gap. The reference-side analogue of
    /// `FingerprintTimingManager.isWithinMatchedContent(forPlaybackTime:)`, and the real test of
    /// coverage: an ad-inserted passage past the last anchor is unbracketed, even though the
    /// reverse map happily extrapolates a position for it.
    ///
    /// Only the action conversion needs this question, and there is no default: a mapping
    /// that cannot answer it honestly must answer `false` explicitly. "Unknown" must never
    /// read as "covered" by accident, or a seek stops correcting, so the answer is not
    /// optional — a conformer has to pick an answer, and the safe one to pick is `false`.
    func isBracketedReference(_ referenceTime: TimeInterval) -> Bool
}

final class CloudPlaybackContextState {
    private static let recentReferenceLimit = 5
    private let lock = NSLock()
    private var recentReferencePositions: [Int64]
    private var previousReferencePositionMs: Int64?

    init(
        recentReferencePositions: [Int64] = [],
        previousReferencePositionMs: Int64? = nil
    ) {
        self.recentReferencePositions = recentReferencePositions
        self.previousReferencePositionMs = previousReferencePositionMs
    }

    func snapshot() -> (recentReferencePositions: [Int64], previousReferencePositionMs: Int64?) {
        lock.lock()
        defer { lock.unlock() }
        return (recentReferencePositions, previousReferencePositionMs)
    }

    func record(referencePositionMs: Int64, previousReferencePositionMs: Int64?) {
        lock.lock()
        defer { lock.unlock() }

        if let previousReferencePositionMs {
            self.previousReferencePositionMs = previousReferencePositionMs
        }

        recentReferencePositions.append(referencePositionMs)
        if recentReferencePositions.count > Self.recentReferenceLimit {
            recentReferencePositions.removeFirst(recentReferencePositions.count - Self.recentReferenceLimit)
        }
    }
}

extension PlaybackContext {
    /// A turn with no current episode: no id, no position. The cloud fields above are what
    /// carry the conversation identity, which is independent of episode availability.
    static let absent = PlaybackContext(
        episodeId: nil,
        podcastId: nil,
        referencePositionMs: nil,
        clientPositionMs: nil,
        recentReferencePositions: [],
        previousReferencePositionMs: nil
    )
}

struct DefaultPlaybackContextProvider: PlaybackContextProvider {
    let playbackState: PlaybackStateProviding
    let fingerprintMapper: FingerprintMappingProviding
    let cloudPlaybackContextState: CloudPlaybackContextState

    func current() -> PlaybackContext? {
        guard let episode = playbackState.currentEpisode else { return nil }

        let currentTimeSeconds = playbackState.currentTimeSeconds()
        let clientPositionMs = Self.milliseconds(fromSeconds: currentTimeSeconds)
        guard clientPositionMs >= 0 else { return nil }

        let referencePositionMs = fingerprintMapper
            .matchedReferenceTime(forPlaybackTime: currentTimeSeconds)
            .map(Self.milliseconds(fromSeconds:))

        let state = cloudPlaybackContextState.snapshot()
        let podcastId = podcastId(for: episode)

        return PlaybackContext(
            episodeId: episode.uuid,
            podcastId: podcastId,
            referencePositionMs: referencePositionMs,
            clientPositionMs: clientPositionMs,
            recentReferencePositions: state.recentReferencePositions,
            previousReferencePositionMs: state.previousReferencePositionMs
        )
    }

    private func podcastId(for episode: BaseEpisode) -> String? {
        let parentIdentifier = episode.parentIdentifier()
        return parentIdentifier == DataConstants.userEpisodeFakePodcastId ? nil : parentIdentifier
    }

    private static func milliseconds(fromSeconds seconds: TimeInterval) -> Int64 {
        Int64((seconds * 1000).rounded())
    }
}

extension PlaybackManager: PlaybackStateProviding {
    func currentTimeSeconds() -> TimeInterval {
        currentTime
    }
}

extension FingerprintTimingManager: FingerprintMappingProviding {}

/// The single entry point `VoiceControlService` needs from the executor. Extracted so the
/// service's routing branches can be driven with a chosen RESULT — including a failure — without
/// constructing every sink.
/// The executor's own structured verdict for a turn (spec: `execution.outcome` must be a
/// structured executor verdict, not a response-derived unknown). The states/reasons are the
/// record's enumerated vocabulary; `outcome` is the executor's settled disposition.
typealias ExecutionVerdict = VoiceSharingContributionEncoder.StageOutcome

protocol VoiceIntentExecuting: AnyObject {
    func execute(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> VoiceResponse
    func executeWithVerdict(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> (response: VoiceResponse, verdict: ExecutionVerdict)
    @MainActor func takeReleasedInterruptionFollowUp() -> CloudInterruptionState.ReleasedFollowUp?
    @MainActor func releaseRetainedAdmittedDispatch(utteranceId: String, origin: Int)
    @MainActor func retireRetainedDispatchesIfWindowChanged(to origin: Int?)
    func execute(_ intent: any VoiceIntent) async -> VoiceResponse
    /// The executor's decision site: returns the presentation AND the executor's own verdict
    /// for the same turn. A returned response alone is a presentation choice; this is the fact.
    func executeWithVerdict(_ intent: any VoiceIntent) async -> (response: VoiceResponse, verdict: ExecutionVerdict)

    /// The cloud route sink behind this executor, when it has one. Optional because the protocol is
    /// widened: a conformer that does not route cloud turns has no sink and must be able to say so.
    /// Production paths read this instead of force-downcasting `self`, so an unfamiliar conformer
    /// degrades to "no sink" rather than trapping the process.
    var cloudRouteSinkAccess: CloudRouteSink? { get }
    /// Early-connection lifecycle (task81). The concrete executor forwards to its cloud sink;
    /// conformers without a cloud sink do nothing, matching `cloudRouteSinkAccess`'s degrade rule.
    @MainActor func beginEarlyCloudConnection(tag: String)
    @MainActor func claimEarlyCloudConnection(tag: String?, utteranceId: String)
    @MainActor func discardEarlyCloudConnection(tag: String, reason: String)
    @MainActor func discardEarlyCloudConnection(openedBy utteranceId: String, reason: String)
}

extension VoiceIntentExecuting {
    func execute(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> VoiceResponse { await execute(intent) }
    func executeWithVerdict(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> (response: VoiceResponse, verdict: ExecutionVerdict) { await executeWithVerdict(intent) }
    @MainActor func takeReleasedInterruptionFollowUp() -> CloudInterruptionState.ReleasedFollowUp? { nil }
    @MainActor func releaseRetainedAdmittedDispatch(utteranceId: String, origin: Int) {}
    @MainActor func retireRetainedDispatchesIfWindowChanged(to origin: Int?) {}
    var cloudRouteSinkAccess: CloudRouteSink? { nil }
    @MainActor func beginEarlyCloudConnection(tag: String) {}
    @MainActor func claimEarlyCloudConnection(tag: String?, utteranceId: String) {}
    @MainActor func discardEarlyCloudConnection(tag: String, reason: String) {}
    @MainActor func discardEarlyCloudConnection(openedBy utteranceId: String, reason: String) {}
    /// Default bridge for conformers that have not adopted structured verdicts. CORRECTION (spec
    /// 6a033773): only the executor's OWN decisions are stated here — the error earcon is the
    /// failure the executor itself logs and acts on, and confirm-required is the executor's own
    /// decision not to act without confirmation. Every OTHER response is a presentation choice:
    /// a success-shaped presentation alone cannot prove action completion, so the verdict stays
    /// unknown until sinks report structured facts from their action results.
    func executeWithVerdict(_ intent: any VoiceIntent) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
        let response = await execute(intent)
        switch response {
        case .earcon(.error):
            return (response, ExecutionVerdict(state: "failed", reason: "action_failed", outcome: "failed"))
        case .earcon(.confirmRequired):
            // SPEC alignment 553ec4a6 (matches Android): a refusal is state `failed`, outcome
            // `refused`, reason `client_refused` — not a not_run, which states no outcome.
            return (response, ExecutionVerdict(state: "failed", reason: "client_refused", outcome: "refused"))
        default:
            return (response, ExecutionVerdict(state: "unknown", reason: "observation_unavailable"))
        }
    }
}

class VoiceIntentExecutor: VoiceIntentExecuting {
    private let playbackSink: VoicePlaybackSink
    private let effectsSink: VoiceEffectsSink
    private let volumeSink: VoiceVolumeSink
    private let sleepSink: VoiceSleepSink
    private let chapterSink: VoiceChapterSink
    private let bookmarkSink: VoiceBookmarkSink
    private let queueSink: VoiceQueueSink
    private let playbackQuerySink: VoicePlaybackQuerySink
    private let statsQuerySink: VoiceStatsQuerySink
    let cloudRouteSink: VoiceCloudRouteSink

    /// The sink this executor routes cloud playback through, so a test can reach the real
    /// producer the app built rather than constructing its own.
    var cloudRouteSinkForTesting: CloudRouteSink { cloudRouteSinkAccess! }

    /// See `VoiceIntentExecuting.cloudRouteSinkAccess`. This executor always has one, but the
    /// cast stays conditional so the protocol contract holds for every conformer.
    var cloudRouteSinkAccess: CloudRouteSink? { cloudRouteSink as? CloudRouteSink }

    /// Opens the cloud connection for an utterance the user has just finished speaking, before its
    /// turn exists (production wiring). The wake result is already positive and the endpoint has
    /// not fired, so the handshake overlaps the tail of the utterance instead of following it.
    ///
    /// Only the concrete sink can do this: the protocol has no early-open operation, because a
    /// sink that never talks to the cloud has nothing to open. A non-concrete sink therefore
    /// skips it rather than being forced to implement a no-op.
    /// Opens a connection carrying `tag`, which the caller minted so it could travel with the
    /// utterance while this call hops to main.
    @MainActor func beginEarlyCloudConnection(tag: String) {
        (cloudRouteSink as? CloudRouteSink)?.beginEarlyConnection(tag: tag)
    }

    /// Pins the held connection to the utterance whose turn will use it, at admission.
    @MainActor func claimEarlyCloudConnection(tag: String?, utteranceId: String) {
        (cloudRouteSink as? CloudRouteSink)?.claimEarlyConnection(tag: tag, utteranceId: utteranceId)
    }

    /// Closes the connection owned by `utteranceId`. Fenced: a drop for any other utterance is
    /// ignored, so a predecessor's late drop cannot close a successor's socket.
    /// Closes the connection identified by `tag`, when the owning utterance's identity may not
    /// exist yet — a turn that died before admission.
    @MainActor func discardEarlyCloudConnection(tag: String, reason: String) {
        (cloudRouteSink as? CloudRouteSink)?.discardEarlyConnection(tag: tag, reason: reason)
    }

    @MainActor func discardEarlyCloudConnection(openedBy utteranceId: String, reason: String) {
        (cloudRouteSink as? CloudRouteSink)?
            .discardEarlyConnection(openedBy: utteranceId, reason: reason)
    }

    /// Retires the sink's retained dispatches on the window boundary (production wiring). The
    /// sink transition is lock-guarded and nonisolated, so this stays synchronous — the window
    /// transition is atomic with the manager's origin clear (reviewer a2723c92).
    /// The follow-up an interruption acknowledgement released, waiting to be submitted on its own
    /// socket (cloud-assistant.md → Interruption, spec c5fe3416). Read-and-clear: the submitter
    /// takes it once, so a follow-up can never be submitted twice.
    @MainActor
    func takeReleasedInterruptionFollowUp() -> CloudInterruptionState.ReleasedFollowUp? {
        (cloudRouteSink as? CloudRouteSink)?.takeReleasedInterruptionFollowUp()
    }

    /// The pending interruption report for the next turn's authentication frame. Taken once.
    @MainActor
    func takePendingInterruptionReport() -> CloudInterruptionState.PendingReport? {
        (cloudRouteSink as? CloudRouteSink)?.takePendingInterruptionReport()
    }

    @MainActor
    func retireRetainedDispatchesIfWindowChanged(to origin: Int?) {
        (cloudRouteSink as? CloudRouteSink)?.retireRetainedDispatchesIfWindowChanged(to: origin)
    }

    /// Forwards a delayed admitted turn's release to the sink, so the sink's nameable index drops
    /// the entry at the ACTUAL admitted-work release rather than at some future window transition.
    /// Main-actor like its sibling: the release fires on the main thread (the signal's release is
    /// main-synchronized), so this is synchronous there.
    @MainActor
    func releaseRetainedAdmittedDispatch(utteranceId: String, origin: Int) {
        (cloudRouteSink as? CloudRouteSink)?.releaseRetainedAdmittedDispatch(
            utteranceId: utteranceId, origin: origin
        )
    }

    /// TEST-only: forwarded to the sink for the NEXT dispatch, so a case observes the identity
    /// prepared for ITS turn rather than a sink-wide "last prepared" value.
    private let playbackContextProvider: PlaybackContextProvider
    private let gracePeriodSignal: GracePeriodSignal
    private let analytics: VoiceAnalytics?
    /// The snapshot source for the guided first try's pre-call announcement (read before the
    /// sink call, on the turn's thread). Injectable so tests need no real player.
    private let playbackSnapshotSeconds: () -> Double

    init(
        playbackSink: VoicePlaybackSink,
        effectsSink: VoiceEffectsSink,
        volumeSink: VoiceVolumeSink,
        sleepSink: VoiceSleepSink,
        chapterSink: VoiceChapterSink,
        bookmarkSink: VoiceBookmarkSink,
        queueSink: VoiceQueueSink,
        playbackQuerySink: VoicePlaybackQuerySink,
        statsQuerySink: VoiceStatsQuerySink,
        cloudRouteSink: VoiceCloudRouteSink,
        playbackContextProvider: PlaybackContextProvider,
        gracePeriodSignal: GracePeriodSignal,
        analytics: VoiceAnalytics? = nil,
        playbackSnapshotSeconds: @escaping () -> Double = { PlaybackManager.shared.currentTime }
    ) {
        self.playbackSink = playbackSink
        self.effectsSink = effectsSink
        self.volumeSink = volumeSink
        self.sleepSink = sleepSink
        self.chapterSink = chapterSink
        self.bookmarkSink = bookmarkSink
        self.queueSink = queueSink
        self.playbackQuerySink = playbackQuerySink
        self.statsQuerySink = statsQuerySink
        self.cloudRouteSink = cloudRouteSink
        self.playbackContextProvider = playbackContextProvider
        self.gracePeriodSignal = gracePeriodSignal
        self.analytics = analytics
        self.playbackSnapshotSeconds = playbackSnapshotSeconds
    }

    func execute(_ intent: any VoiceIntent) async -> VoiceResponse {
        await executeCollectingFact(intent).response
    }

    func execute(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> VoiceResponse {
        await executeCollectingFact(intent, preparedObserver: preparedObserver).response
    }

    private func executeCollectingFact(
        _ intent: any VoiceIntent,
        preparedObserver: CloudRouteSink.PreparedObserver? = nil
    ) async -> (response: VoiceResponse, fact: SinkActionFact?) {
        var response: (response: VoiceResponse, fact: SinkActionFact?)
        var cloudOutcome: CloudRouteOutcome?
        switch intent {
        case let p as PlaybackIntent: response = executePlayback(p)
        case let e as EffectsIntent: response = (executeEffects(e), nil)
        case let v as VolumeIntent: response = (executeVolume(v), nil)
        case let s as SleepIntent: response = (executeSleep(s), nil)
        case let c as ChapterIntent: response = (executeChapter(c), nil)
        case let b as BookmarkIntent: response = (executeBookmark(b), nil)
        case let q as QueueIntent: response = (executeQueue(q), nil)
        case let pq as PlaybackQueryIntent: response = (executePlaybackQuery(pq), nil)
        case let sq as StatsQueryIntent: response = (executeStatsQuery(sq), nil)
        case let cr as CloudRouteIntent:
            // An absent context is a representable turn, not a refusal: the app's normal first
            // interaction has nothing playing, and the contract describes that as absent
            // context rather than as an invented episode and position. Refusing here is what
            // made the discovery turn unreachable on the client.
            let context = playbackContextProvider.current() ?? PlaybackContext.absent
            // ONE authoritative admission decides both wire and effect ownership (reviewer
            // b2c09394): `beginDispatch` returns an ownership TOKEN fenced by the live origin,
            // and that SAME token is passed to the dispatch. Only the token owner runs the wire
            // turn and repeats its effects; a duplicate whose admission is refused can never
            // start the owner's turn even if it reaches the sink.
            let ownership = cloudRouteSink.beginDispatch(utteranceId: cr.utteranceId, origin: cr.generation)
            let ownsEffects = ownership.ownsDispatch
            // OBSERVABLE dispatch ownership (nil in production). "Submitted exactly once" is not a
            // property the outbound frame count can attribute: it cannot say WHICH of two candidate
            // dispatches won, or whether the loser was refused or never ran. This reports the
            // executor's own admission decision so a control can assert both sides.
            VoiceControlTestObservers.dispatchOwnership?(
                "\(cr.utteranceId ?? "-"):\(ownsEffects ? "owner" : "duplicate")"
            )
            let result = await cloudRouteSink.routeToCloud(
                request: cr.request,
                tier: cr.tier,
                context: context,
                // The captured origin and selection, not live ones: the turn belongs to the
                // window and the selection it was issued under.
                origin: cr.generation,
                selection: cr.selection,
                // REQUEST ownership: the captured utterance's identity, so a duplicate
                // callback joins the in-flight request instead of minting another.
                utteranceId: cr.utteranceId,
                captureEpoch: cr.captureEpoch,
                preparedObserver: preparedObserver,
                sourceTranscript: cr.sourceTranscript,
                sourceLanguage: cr.sourceLanguage,
                latency: cr.latency,
                ownership: ownership
            )
            // A duplicate (a joined or settled copy of the owner's dispatch) observes
            // completion QUIETLY: it must not repeat the owner's analytics, grace renewal, or
            // rendered feedback (reviewer 0c546ce5 item 4).
            if !ownsEffects {
                FileLog.shared.addMessage("[VoicePipeline] Duplicate utterance completed quietly: \(cr.utteranceId ?? "?")")
                return (.silent, nil)
            }
            response = (result.response, result.fact)
            // Carried out of the switch rather than inferred from `response` below: the
            // rendered feedback cannot say what happened (a spoken error and a silent
            // success are both "no earcon"), and reading it as the outcome is how a
            // failed turn was recorded as a completed cloud route.
            cloudOutcome = result.outcome
        default: response = (.earcon(.error), nil)
        }

        let voiceResponse = response.response
        // Record analytics after every command
        analytics?.recordCommand(intent, response: voiceResponse)

        // Start grace period after any successful (non-error) command
        if let outcome = cloudOutcome {
            // The cloud turn's outcome decides this, not the response it rendered.
            switch outcome {
            case .completed:
                break   // falls through to the window decision below
            case .failed, .earlyClose, .refused:
                FileLog.shared.addMessage("[VoicePipeline] Cloud turn did not complete — no grace period")
                return (voiceResponse, response.fact)
            }
            guard let route = intent as? CloudRouteIntent else { return (voiceResponse, response.fact) }
            // Only a turn the server completed reaches the window decision. A window
            // without a generation cannot be attributed to any session, so it changes
            // no grace state rather than falling through to the generic reset.
            guard let generation = route.generation else {
                FileLog.shared.addMessage("[VoicePipeline] Cloud completion without a window identity — grace state untouched")
                return (voiceResponse, response.fact)
            }
            switch route.origin {
            case .modelCall:
                // Restores the allowance, but only inside its own window. One atomic
                // operation: checking then resetting separately leaves a gap in which
                // a privacy close could be undone.
                if gracePeriodSignal.recognizeCommandIfCurrentWindow(generation) {
                    FileLog.shared.addMessage("[VoicePipeline] Cloud turn completed — grace period")
                } else {
                    FileLog.shared.addMessage("[VoicePipeline] Cloud turn completed for an ended window — ignored")
                }
            case .routingFailure:
                // The conversation continues, but only for the window that issued
                // this dispatch, and without restoring the allowance that permitted
                // it (shared contract with Android).
                FileLog.shared.addMessage("[VoicePipeline] Fallback dispatch — grace period extended, budget kept spent")
                gracePeriodSignal.extendWindowKeepingEscalationSpent(underGeneration: generation)
            }
            return (voiceResponse, response.fact)
        } else if case .earcon(.error) = voiceResponse {
            FileLog.shared.addMessage("[VoicePipeline] Command failed — no grace period")
        } else {
            FileLog.shared.addMessage("[VoicePipeline] Command succeeded — grace period")
            gracePeriodSignal.onCommandRecognized()
        }

        // The end of the local path's latency timeline. Deliberately after the grace bookkeeping: a
        // reader timing this against the routing decision wants the point the action finished, not
        // the point it was decided.
        //
        // FAILED AND EXECUTED ARE SEPARATE EVENTS. The only failure signal this model carries is
        // the error earcon, and a refused or failed attempt never executed anything — reporting it
        // as `localActionExecuted` would tell a reader the app performed an action it declined to
        // perform, which reads as a zero-latency success.
        //
        // STATED LIMIT: the error earcon is not how the LOCAL sinks report most failures. They
        // return `.silent` or `.earcon(.success)` even when the action could not be performed — a
        // pause with nothing playing still returns `.earcon(.success)`. So `localActionExecuted`
        // means "the executor returned a non-error response", not "the app performed the action".
        // The only local path reaching the error earcon today is the unrecognised-intent `default`.
        // This line therefore separates the two events where the model can distinguish them; it
        // does not make the executed case a measurement of effect.
        if !(intent is CloudRouteIntent) {
            let stage = Self.localActionStage(for: voiceResponse)
            FileLog.shared.addMessage("[VoicePipeline] \(stage) intent=\(type(of: intent))")
        }

        return (voiceResponse, response.fact)
    }

    /// The verdict rides the ONE shared execution path: `executeCollectingFact` performs the
    /// turn exactly once (analytics + grace effects, ) and threads the sink's
    /// own fact invocation-locally; where the channel is silent the verdict is the TEMPORARY
    /// presentation bridge (labeled at its definition).
    func executeWithVerdict(_ intent: any VoiceIntent) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
        await executeWithVerdict(intent, preparedObserver: nil)
    }

    func executeWithVerdict(_ intent: any VoiceIntent, preparedObserver: CloudRouteSink.PreparedObserver?) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
        let (response, fact) = await executeCollectingFact(intent, preparedObserver: preparedObserver)
        guard let fact else {
            // Cloud turns with no stated fact are EXPLICITLY unknown: the
            // presentation bridge would recreate the action-failure claim the
            // sink just declined to make (error earcon on a server
            // admission/transport error — /516acc58).
            if intent is CloudRouteIntent {
                return (response, ExecutionVerdict(state: "unknown", reason: "observation_unavailable"))
            }
            return (response, Self.presentationBridgeVerdict(response))
        }
        return (response, ExecutionVerdict(
            state: fact.state, reason: fact.reason,
            outcome: fact.state == "completed" ? "executed"
                : fact.state == "failed" ? "failed" : "refused"))
    }

    private func executeWithVerdictViaBridge(_ intent: any VoiceIntent) async -> (response: VoiceResponse, verdict: ExecutionVerdict) {
        let response = await execute(intent)
        return (response, Self.presentationBridgeVerdict(response))
    }

    /// TEMPORARY bridge: the error earcon and
    /// confirm-required earcon are PRESENTATION classifications, kept only because they are the
    /// conclusions the executor itself currently acts on (it logs "Command failed" and withholds
    /// grace on exactly this value). They are not decision-site facts; the sink-side fact channel
    /// (SinkActionFact) replaces them as it reaches each sink. Everything else stays unknown.
    static func presentationBridgeVerdict(_ response: VoiceResponse) -> ExecutionVerdict {
        switch response {
        case .earcon(.error):
            return ExecutionVerdict(state: "failed", reason: "action_failed", outcome: "failed")
        case .earcon(.confirmRequired):
            return ExecutionVerdict(state: "failed", reason: "client_refused", outcome: "refused")
        default:
            return ExecutionVerdict(state: "unknown", reason: "observation_unavailable")
        }
    }

    /// Names what the local path did, from the only signal the response model carries. Split out
    /// so the classification can be controlled without capturing log output, and so the limit is
    /// in one place: "executed" states that the executor returned a non-error response, not that
    /// the app performed the action.
    static func localActionStage(for response: VoiceResponse) -> String {
        response == .earcon(.error) ? "localActionFailed" : "localActionExecuted"
    }

    private func executePlayback(_ intent: PlaybackIntent) -> (response: VoiceResponse, fact: SinkActionFact?) {
        // One of the guided first try's three commands ran by voice (onboarding.md: a line is
        // ticked only when a recognized voice command runs and the player's real state confirms
        // it). The apply is bracketed: ARM before the sink call, DISARM after it returns. The
        let counts: Bool
        switch intent {
        case .pause, .resume, .seekRelative(_, .forward): counts = true
        default: counts = false
        }
        // The guided first try confirms its lines by reading the player's CURRENT state, not
        // events (the sinks post state events both synchronously inside the call and
        // asynchronously after it, so events are not the truth). The snapshot is taken HERE,
        // before the sink call — after the call it would be the after-state, and pause would
        // never tick — and it is carried in the notification, because the confirmer only
        // polls, on the main thread; the turn itself can run on any thread.
        if counts {
            NotificationCenter.default.post(name: Constants.Notifications.voiceCommandWillApply,
                                            object: nil,
                                            userInfo: [Constants.Notifications.voiceCommandIntentKey: intent,
                                                       Constants.Notifications.voiceCommandSnapshotIsPlayingKey: playbackSink.isPlaying,
                                                       Constants.Notifications.voiceCommandSnapshotSecondsKey: playbackSnapshotSeconds()])
        }
        let applied: (response: VoiceResponse, fact: SinkActionFact?)
        switch intent {
        case .pause:
            applied = playbackSink.pauseWithFact()
        case .nextEpisode:
            applied = playbackSink.nextEpisodeWithFact()
        case .resume:
            applied = (playbackSink.resume(), nil)
        case .seekRelative(let delta, let direction):
            applied = (playbackSink.seekRelative(deltaSeconds: delta, direction: direction), nil)
        case .seekTo(let pos): applied = (playbackSink.seekTo(positionSeconds: pos), nil)
        }
        return applied
    }

    private func executeEffects(_ intent: EffectsIntent) -> VoiceResponse {
        switch intent {
        case .setSpeed(let speed): return effectsSink.setSpeed(speed)
        case .adjustSpeed(let delta): return effectsSink.adjustSpeed(delta: delta)
        case .setTrimMode(let mode): return effectsSink.setTrimMode(mode)
        case .setVolumeBoost(let enabled): return effectsSink.setVolumeBoost(enabled: enabled)
        case .query: return effectsSink.queryEffects()
        }
    }

    private func executeVolume(_ intent: VolumeIntent) -> VoiceResponse {
        switch intent {
        case .setVolume(let volume): return volumeSink.setVolume(volume)
        case .adjustVolume(let delta): return volumeSink.adjustVolume(delta: delta)
        case .query: return volumeSink.queryVolume()
        }
    }

    private func executeSleep(_ intent: SleepIntent) -> VoiceResponse {
        switch intent {
        case .set(let minutes): return sleepSink.set(minutes: minutes)
        case .endOfEpisode: return sleepSink.endOfEpisode()
        case .endOfChapter: return sleepSink.endOfChapter()
        case .addTime(let minutes): return sleepSink.addTime(minutes: minutes)
        case .cancel: return sleepSink.cancel()
        case .query: return sleepSink.query()
        }
    }

    private func executeChapter(_ intent: ChapterIntent) -> VoiceResponse {
        switch intent {
        case .next: return chapterSink.next()
        case .previous: return chapterSink.previous()
        case .byIndex(let index): return chapterSink.byIndex(index)
        case .byTitle(let title): return chapterSink.byTitle(title)
        case .openLink(let index, let query): return chapterSink.openLink(index: index, query: query)
        case .queryList: return chapterSink.queryList()
        case .queryCurrent: return chapterSink.queryCurrent()
        case .queryCount: return chapterSink.queryCount()
        case .queryNext: return chapterSink.queryNext()
        }
    }

    private func executeBookmark(_ intent: BookmarkIntent) -> VoiceResponse {
        switch intent {
        case .add(let title): return bookmarkSink.add(title: title)
        case .rename(let ref, let title): return bookmarkSink.rename(ref: ref, title: title)
        case .play(let ref): return bookmarkSink.play(ref: ref)
        case .delete(let ref): return bookmarkSink.delete(ref: ref)
        case .deleteAll: return bookmarkSink.deleteAll()
        case .queryList: return bookmarkSink.queryList()
        case .queryCount: return bookmarkSink.queryCount()
        case .queryNearby: return bookmarkSink.queryNearby()
        }
    }

    private func executeQueue(_ intent: QueueIntent) -> VoiceResponse {
        switch intent {
        case .addTop(let episode): return queueSink.addTop(episode: episode)
        case .addBottom(let episode): return queueSink.addBottom(episode: episode)
        case .remove(let episode): return queueSink.remove(episode: episode)
        case .moveToTop(let episode): return queueSink.moveToTop(episode: episode)
        case .moveToBottom(let episode): return queueSink.moveToBottom(episode: episode)
        case .clear: return queueSink.clear()
        case .removeByPodcast(let podcast): return queueSink.removeByPodcast(podcast: podcast)
        case .sort(let sortOrder): return queueSink.sort(sortOrder: sortOrder)
        case .queryContents: return queueSink.queryContents()
        case .queryNext: return queueSink.queryNext()
        case .queryLength: return queueSink.queryLength()
        case .queryIsQueued(let episode): return queueSink.queryIsQueued(episode: episode)
        }
    }

    private func executePlaybackQuery(_ intent: PlaybackQueryIntent) -> VoiceResponse {
        switch intent {
        case .whatsPlaying: return playbackQuerySink.whatsPlaying()
        case .currentPodcast: return playbackQuerySink.currentPodcast()
        case .position: return playbackQuerySink.position()
        case .timeRemaining: return playbackQuerySink.timeRemaining()
        case .episodeDuration: return playbackQuerySink.episodeDuration()
        case .publishDate: return playbackQuerySink.publishDate()
        case .episodeDescription: return playbackQuerySink.episodeDescription()
        case .downloadStatus: return playbackQuerySink.downloadStatus()
        case .episodeTitle: return playbackQuerySink.episodeTitle()
        }
    }

    private func executeStatsQuery(_ intent: StatsQueryIntent) -> VoiceResponse {
        switch intent {
        case .listeningTime(let period): return statsQuerySink.listeningTime(period: period)
        case .topPodcasts(let period): return statsQuerySink.topPodcasts(period: period)
        case .episodesFinished(let period): return statsQuerySink.episodesFinished(period: period)
        case .listeningStreak: return statsQuerySink.listeningStreak()
        case .subscriptionCount: return statsQuerySink.subscriptionCount()
        case .unplayedTotal: return statsQuerySink.unplayedTotal()
        case .downloadStats: return statsQuerySink.downloadStats()
        case .newEpisodes(let timeframe): return statsQuerySink.newEpisodes(timeframe: timeframe)
        case .timeSinceLastListen: return statsQuerySink.timeSinceLastListen()
        }
    }
}
