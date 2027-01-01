import Foundation
import PocketCastsUtils
import PocketCastsServer
import QuartzCore

/// Real cloud route sink: WebSocket client → audio player → action dispatch.
///
/// Cloud answers arrive as synthesised audio streamed over the WebSocket; the
/// client plays them directly through the shared audio output path. Text
/// accumulation (`.token`) is removed — cloud answers are played, not spoken.
/// How a cloud turn actually ended, reported separately from how it was rendered.
///
/// The rendered response cannot carry this: a spoken server error and a silent success
/// are both "no earcon", so a caller deciding what happened from the response shape gets
/// them backwards — which is how a failed turn was recorded as a completed cloud route
/// and reopened the grace window for a turn that never happened.
enum CloudRouteOutcome: Equatable {
    /// The server sent `done`: the turn completed.
    case completed
    /// The server reported an error, or the route could not be dialled.
    case failed(code: String?)
    /// The stream ended without `done`: a truncated turn, not a completion.
    case earlyClose
    /// Cloud is not configured, so no turn was attempted.
    case refused
}

/// A turn's terminal outcome together with the feedback it rendered.
struct CloudRouteResult: Equatable {
    let response: VoiceResponse
    let outcome: CloudRouteOutcome
    var fact: SinkActionFact? = nil
}

/// WHAT A BARGE-IN MAY DO WITH THE TURN IT FOUND, decided BEFORE anything is sent.
///
/// The two cases are not degrees of the same thing; they are different facts about the predecessor,
/// and they authorize opposite actions.
///
/// - `abandoned`: the predecessor's authentication send had not been invoked, so nothing of it was
///   ever submitted and the server holds no turn to settle. There is nothing to interrupt and no
///   history to correct, so the interrupting utterance goes out as a FRESH turn.
/// - `interruptSent`: the predecessor may have been admitted. It must be interrupted on its own
///   socket, and the interrupting utterance may be submitted only once that turn acknowledges.
private enum PriorTurnDisposition {
    case abandoned
    case interruptSent(CloudRouteClient.AppOperationResultSendReport)
}

/// Lock-guarded one-way flag: set synchronously from a cancellation handler, read from any task.
final class OwnerCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flagged = false
    func mark() { lock.lock(); flagged = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return flagged }
}

@MainActor
final class CloudRouteSink: VoiceCloudRouteSink,
                            CloudAudioPlayer.Delegate {

    /// The active turn's cancellation state, readable so a test can observe whether a refused
    /// turn cancelled its predecessor. The cancellation is a FLAG the running turn checks at its
    /// next event, so a held turn has not yet acted on it — reading the flag is what distinguishes
    /// "cancelled but not yet observed" from "never cancelled".
    /// Main-actor isolated like the rest of the sink: `activeTurn` is actor state, so the read
    /// must be too. A test awaits it through `MainActor.run`.
    var activeTurnIsCancelledForTesting: Bool? { activeTurn?.isCancelled }

    /// Whether an interruption report awaits a later EXPLICIT user request. A refusal retains the
    /// report but submits nothing, so the turn ends locally and there is no successor frame to
    /// observe it on (reviewer c38ff4ba item 2).
    @MainActor var hasPendingInterruptionReportForTesting: Bool { interruptionState.hasPendingReport }

    /// The client that owns this sink's socket registrations. Exposed so a control can retire one
    /// through the production retirement path and observe a genuinely `.undelivered` send.
    @MainActor var resultClientForTesting: CloudRouteClient? { resultSendClient }

    /// The selection the last turn arrived with, so a caller-level case can assert that the
    /// service derived it from the turn's own provenance rather than from live window state.
    /// Necessary because the two are indistinguishable from inside the sink when grace is active.
    @MainActor private(set) var lastSelectionForTesting: CloudConversationSelection?
    /// The ORIGIN the last turn arrived with, recorded at the same PRE-GUARD point as the selection.
    /// A caller-level case can therefore assert that the turn carried the generation captured at its
    /// callback — the raw `CloudRouteIntent.origin` — rather than whatever window is live later.
    @MainActor private(set) var lastOriginForTesting: Int?
    /// The ownership INSTANCE currently owning an utterance's record, for controls that must
    /// prove a stale token no longer owns it (reviewer b2c09394).
    func recordInstanceForTesting(utteranceId: String) -> UUID? {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        return recordForTesting(utteranceId: utteranceId)?.instance
    }
    /// True when a live record exists for the utterance.
    @MainActor
    func hasLiveRecordForTesting(utteranceId: String) -> Bool {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        return recordForTesting(utteranceId: utteranceId) != nil
    }
    /// Await a joiner's resolution against an admission token, for controls (reviewer 8501bd91).
    func joinForTesting(token: CloudDispatchOwnership.DispatchToken) async -> CloudRouteResult? {
        await resolveJoin(token: token)
    }
    /// The terminal result held on the record a token was admitted against, if any — so a control
    /// can observe the ORIGINAL owner's settlement rather than a generic refusal (reviewer
    /// be89233d). Nil when the token carries no record.
    func terminalResultForTesting(token: CloudDispatchOwnership.DispatchToken) -> CloudRouteResult? {
        token.record?.terminalResult
    }
    /// The record instance a token is bound to, for controls.
    func tokenRecordInstanceForTesting(token: CloudDispatchOwnership.DispatchToken) -> UUID? {
        token.record?.instance
    }
    /// A WEAK handle on the record a token was admitted against, so a control can prove the record
    /// is actually DEALLOCATED once the live-map entry and every token are gone (reviewer
    /// f3492082). Selecting `Live` here is what keeps the control honest about ARC.
    func weakRecordForTesting(token: CloudDispatchOwnership.DispatchToken) -> () -> UtteranceRecord? {
        weak var weakRecord = token.record
        return { weakRecord }
    }
    /// Whether the STALE owner started a wire turn: counted through the client factory.
    @MainActor var wireDispatchCountForTesting: Int { clientCreationCountForTesting }
    @MainActor var clientCreationCountForTesting: Int = 0

    /// REQUEST-SCOPED preparation observer: the dispatch supplies it, so the prepared identity is
    /// captured FOR that dispatch rather than read from a sink-wide "last" slot. A shared slot is a
    /// last-value property: with more than one turn on a sink it reports whichever ran most
    /// recently, which is the wrong subject for an identity comparison.
    typealias PreparedObserver = @MainActor (CloudPreparedConversation) -> Void

    /// The PRODUCTION client factory, extracted so the assembly reuses it VERBATIM and the test seam
    /// substitutes it. Production is unchanged: the default is this same factory.
    nonisolated static func productionClientFactory() -> () -> CloudRouteClient {
        {
            CloudRouteClient(
                baseURL: CloudConfig.shared.baseUrl,
                tokenProvider: CloudTokenProviderRouter.provider()
            )
        }
    }

    /// Begins the cloud connection for the utterance the user is finishing.
    ///
    /// Called when trailing silence begins on addressed speech — the wake result is already
    /// positive, the endpoint has not fired — so the handshake overlaps the tail of the utterance
    /// rather than following it. The turn that follows reuses this connection if it is still
    /// fresh, and replaces it silently if not.
    ///
    /// A repeat open is decided by the TAG: the same tag keeps the held connection and returns it,
    /// a different tag discards the held one and opens a new connection. Only one connection can be
    /// handed to a turn, so a later utterance's open replaces rather than accumulates.
    /// Opens a connection and returns the tag identifying it, or nil when none opened.
    ///
    /// The tag is minted HERE rather than supplied by the caller: the connection opens while the
    /// utterance is still being spoken, so the utterance's own identity does not exist yet (it is
    /// minted at admission, and deliberately so — retries of the same capture must carry it). The
    /// tag therefore identifies the CONNECTION, and the utterance it belongs to is pinned to it at
    /// admission with `claimEarlyConnection(tag:utteranceId:)`.
    ///
    /// Replacing a held connection rather than skipping is what keeps the tag honest: a held
    /// connection belongs to ONE utterance, so a new utterance must never inherit it.
    nonisolated static func mintEarlyConnectionTag() -> String { UUID().uuidString }

    /// Opens a connection carrying `tag`, without an owner.
    ///
    /// The owning utterance is pinned separately at admission. A connection that no turn admits
    /// therefore has no owner: it is not taken by anyone, and is replaced by the next open rather
    /// than being closed on a guess.
    @discardableResult
    func beginEarlyConnection(tag: String) -> String? {
        if let held = earlyRouteClient {
            // REPLACEMENT BELONGS TO A NEW UTTERANCE. Speech that resumes and pauses again is the
            // same utterance still being spoken — its second pause is not a new turn — so a
            // connection held for it stays. Discarding it would throw away a handshake already in
            // flight and pay for it twice.
            //
            // Identity is the CONNECTION's tag, not the owner. Two utterances that both open
            // before either is admitted have no owner yet, so treating equal (nil) owners as "the
            // same utterance" would keep the first socket while handing back the second tag —
            // a tag that does not identify the connection it was returned with.
            if tag == earlyRouteTag {
                FileLog.shared.addMessage(
                    "[CloudRoute] early connection kept — same connection \(tag.prefix(8)) opened again"
                )
                return earlyRouteTag
            }
            FileLog.shared.addMessage(
                "[CloudRoute] early connection replaced — one was held by \(earlyRouteUtteranceId ?? "no utterance yet")"
            )
            earlyRouteClient = nil
            earlyRouteTag = nil
            earlyRouteUtteranceId = nil
            pendingEarlyConnectionClaim = nil
            held.discardEarlyConnection(reason: "replaced by a later utterance")
        }
        // ONE ACCOUNT-STATE GATE (merge of the two PRs' guards): a cloud question needs a
        // signed-in account that has accepted the current Terms. Signed out and terms-held
        // are the two ways the account can be unready; signed out wins when both hold, since
        // terms cannot be accepted signed out and the sign-in sheet is the right response.
        if let block = accountBlock() {
            FileLog.shared.addMessage("[VoicePipeline] early connection skipped — \(block.logName)")
            return nil
        }
        guard isConfigured() else {
            FileLog.shared.addMessage("[VoicePipeline] early connection skipped — cloud not configured")
            return nil
        }
        let client = clientFactory()
        guard client.openEarlyConnection() else { return nil }
        earlyRouteClient = client
        earlyRouteTag = tag
        // Honour a claim that was already waiting for this connection.
        if let pending = pendingEarlyConnectionClaim, pending.tag == tag {
            earlyRouteUtteranceId = pending.utteranceId
            pendingEarlyConnectionClaim = nil
        } else {
            earlyRouteUtteranceId = nil
        }
        return tag
    }

    /// Pins the held connection to the utterance whose turn will use it.
    ///
    /// Called once, at admission, where the utterance's own identity is minted. After this the
    /// connection belongs to exactly that utterance: only a drop carrying the same tag may close
    /// it, and only that utterance's turn may take it.
    func claimEarlyConnection(tag: String?, utteranceId: String) {
        guard let tag else { return }
        // The claim can be enqueued before the open it belongs to: both are submitted to main from
        // the audio thread and independently. Recording the intent lets the open honour it, so the
        // connection is not left unowned just because of which hop ran first.
        if earlyRouteClient == nil {
            pendingEarlyConnectionClaim = (tag: tag, utteranceId: utteranceId)
            return
        }
        guard tag == earlyRouteTag else { return }
        guard earlyRouteUtteranceId == nil else { return }
        earlyRouteUtteranceId = utteranceId
        pendingEarlyConnectionClaim = nil
    }

    /// A claim that arrived before its connection opened, applied when it does.
    private var pendingEarlyConnectionClaim: (tag: String, utteranceId: String)?

    /// Abandons a connection that its own utterance did not end up using.
    ///
    /// Fenced by identity: only the utterance tagged on the connection may close it. Without the
    /// fence a predecessor whose drop arrives late would close the successor's socket, leaving that
    /// turn waiting on a handshake that was cancelled underneath it.
    ///
    /// An unused connection is not a leak worth chasing through every way a turn can end: opening
    /// the next one replaces it, and the server closes it on its own idle timeout. Cleanup exists
    /// for the caller that knows the turn is over, not as a tax on every exit.
    func discardEarlyConnection(openedBy utteranceId: String, reason: String) {
        if pendingEarlyConnectionClaim?.utteranceId == utteranceId {
            pendingEarlyConnectionClaim = nil
        }
        guard let client = earlyRouteClient else { return }
        guard earlyRouteUtteranceId == utteranceId else {
            FileLog.shared.addMessage(
                "[CloudRoute] early connection kept — drop for \(utteranceId) does not own it "
                    + "(\(earlyRouteUtteranceId ?? "none"))"
            )
            return
        }
        earlyRouteClient = nil
        earlyRouteTag = nil
        earlyRouteUtteranceId = nil
        client.discardEarlyConnection(reason: reason)
    }

    /// Closes the connection identified by `tag`, if it is still the one held.
    ///
    /// Used where the caller knows the connection but the owning utterance's identity may not
    /// exist yet (a turn that died before admission). Fencing on the tag rather than the utterance
    /// is what lets a delayed drop be honoured for its own connection and ignored for a
    /// successor's.
    func discardEarlyConnection(tag: String, reason: String) {
        // Retire a claim that was recorded before its open. The turn is gone, so its claim must go
        // too: leaving it would let a later open install an owner belonging to an abandoned turn.
        if pendingEarlyConnectionClaim?.tag == tag {
            pendingEarlyConnectionClaim = nil
        }
        guard let client = earlyRouteClient else { return }
        guard earlyRouteTag == tag else {
            FileLog.shared.addMessage(
                "[CloudRoute] early connection kept — drop for tag \(tag.prefix(8)) is not the held one"
            )
            return
        }
        earlyRouteClient = nil
        earlyRouteTag = nil
        earlyRouteUtteranceId = nil
        client.discardEarlyConnection(reason: reason)
    }

    /// Whether an early connection is currently held, and which utterance owns it. Used by controls.
    var hasEarlyConnectionForTesting: Bool { earlyRouteClient != nil }
    var earlyConnectionOwnerForTesting: String? { earlyRouteUtteranceId }
    var earlyConnectionTagForTesting: String? { earlyRouteTag }

    private let clientFactory: () -> CloudRouteClient

    /// The client holding a connection opened before this turn existed, waiting to be used or
    /// replaced. Cleared when a turn takes it, so one connection cannot span two turns.
    ///
    /// Tagged with the utterance that opened it. Without the tag, cleanup for a predecessor that
    /// never reached the cloud could close a successor's socket — the same "one utterance using
    /// another's state" defect the early result had, in the opposite direction.
    private var earlyRouteClient: CloudRouteClient?

    /// The utterance whose early open produced `earlyRouteClient`, or nil when none is held.
    private var earlyRouteUtteranceId: String?

    /// Identifies the connection itself, minted when it opens. Survives until the connection is
    /// taken or closed; the utterance that owns it is pinned separately at admission.
    private var earlyRouteTag: String?

    /// ONE ACCOUNT-STATE GATE: the two ways a cloud question's account can be unready.
    enum AccountBlock {
        /// No signed-in account: the sign-in line is spoken and the sheet is presented.
        case signedOut
        /// accounts.md "Updated terms": the account is held on the phone until the current
        /// Terms are accepted; the interim cloud-error line is spoken and the notice re-opens.
        case termsNotCurrent

        /// The log line fragment for an early connection the gate skipped.
        var logName: String {
            switch self {
            case .signedOut: return "signed out"
            case .termsNotCurrent: return "updated terms not accepted"
            }
        }

        /// The spoken-template key refused with. Signed out speaks the sign-in line; the
        /// terms hold keeps the interim cloud-error line until a wording is chosen.
        var spokenTemplateKey: String {
            switch self {
            case .signedOut: return "general.sign_in_required"
            case .termsNotCurrent: return "cloud_error_internal_error"
            }
        }
    }

    /// Read at the moment of use: sign-in and terms acceptance can both flip mid-session.
    private let accountBlock: () -> AccountBlock?
    /// Called when a question is refused by the account gate. Production opens the sign-in
    /// sheet or the updated-terms notice; nil in direct-constructed tests. The sink is
    /// MainActor-isolated, so the hook runs on the main actor directly — no hop.
    private let onAccountBlocked: ((AccountBlock) -> Void)?
    private let isConfigured: () -> Bool
    /// Prepares the conversation identity for each turn.
    private let conversationManager: CloudConversationManager
    /// Consulted by the dispatch fence: does this exact turn still hold admitted work under
    /// `origin`? Nil means the sink was constructed without one and fences on the live origin
    /// alone (the pre-existing behaviour).
    private let admittedWorkAuthority: (() -> GracePeriodSignal.AdmittedWorkAuthority?)?
    /// Called at the send boundary: the turn's request is committed to the wire.
    private let dispatchAdmissionBoundary: ((String) -> Void)?

    /// TEST-only: an interleaving barrier invoked inside the coherent admission block, before the
    /// decision reads. Nil in production.
    @MainActor var admissionInterleavingBarrierForTesting: (() -> Void)?

    /// What selected the current turn. Defaults to a wake word: a turn with no reported
    /// selection is a new user act, and create-then-resume is the safe direction — resuming
    /// a conversation nobody opened would attach an utterance to someone else's history.
    private let conversationSelectionProvider: () -> CloudConversationSelection
    /// Cross-turn interruption state: the retained follow-up and the pending report.
    private let interruptionState: CloudInterruptionState

    /// Invoked when a HELD FOLLOW-UP is discarded (suppressed) instead of handed to the bridge
    /// (retained-follow-up ownership transfer): the reservation holder
    /// releases the utterance's admission records through it.
    var onHeldFollowUpDiscarded: ((String) -> Void)? {
        get { interruptionState.onFollowUpDiscarded }
        set { interruptionState.onFollowUpDiscarded = newValue }
    }
    /// The predecessor whose interrupt frame an ONSET barge-in already sent. Set only between the
    /// onset send and `emitBargeIn`'s decision; the state's own resolution clears the underlying
    /// emission claim, after which this must not re-authorize anything.
    @MainActor private var onsetInterruptedRequestId: String?
    /// The engine's latest-started speech epoch, read DIRECTLY at render (constructor-
    /// injected): the parity window keys on the newest speech in flight at the render instant,
    /// so a speech that started just before the render is included even if its onset callback
    /// (echo-gated, main-queue hopped) has not reached the sink yet.
    @MainActor private let speechEpochOfSpeechInFlight: (() -> UInt64)?

    /// The capture epoch of a supersession whose interrupted turn ALREADY rendered its own error
    /// while its speech was still in progress (first report wins). The next utterance completing
    /// from that capture is discarded silently and never submitted; consuming it clears the
    /// window, so later speech dispatches as a fresh question.
    @MainActor private var stragglerCaptureEpoch: UInt64?

    /// The onset's in-flight interrupt send, kept so a successor arriving while the send is still
    /// pending can await its ACTUAL report instead of assuming `.submitted`.
    @MainActor private var onsetSendTask: Task<CloudRouteClient.AppOperationResultSendReport, Never>?

    /// How long a successor waits for the interrupted turn's terminal before giving up on the
    /// acknowledgement: long enough for a normal settle, short enough that a dead turn cannot wedge
    /// the sink. On expiry the hold is dropped and the expiry is logged, never assumed away.
    static let interruptionAcknowledgementTimeout: TimeInterval = 10

    /// The bound this sink actually waits, defaulting to the production value. Injected so a control
    /// can drive the expiry without waiting out ten seconds.
    private let interruptionAcknowledgementTimeout: TimeInterval

    /// Codes the contract marks **Required**: the client must carry a code-specific template in
    /// the user's own language, so a missing one is an observable client GAP rather than an
    /// ordinary earcon (cloud-assistant.md, error vocabulary). `conversation_expired` is Required
    /// and rendered; `connection_lost` is client-authored and has no row in the server table, but
    /// it is spoken feedback the user is owed, so its absence is recorded on the same footing.
    /// Generic codes are deliberately absent: their earcon is the specified behaviour, not a gap.
    static let requiredTemplateCodes: Set<String> = [
        "limit_exceeded", "no_answer", "retrieval_unavailable", "speech_unavailable",
        "queue_overflow", "budget_exceeded", "turn_conflict", "corrupt_record",
        "conversation_expired", "connection_lost",
    ]

    /// The conversation a report may be attributed to. A refusal is recorded from the FAILING
    /// turn, which is the same conversation as the turn it interrupted (a barge-in continues the
    /// conversation), so this is the id the retained report must carry.
    ///
    /// Stamped when `connected` arrives, not when a turn is sent: an id for a conversation the
    /// server has not admitted is provisional, and a stamp taken from it made the next turn treat
    /// a live conversation as changed and discard a report it owed.
    @MainActor private var lastAdmittedConversationId: String?

    /// The turn socket currently open, so an ordering control can establish that a PRIOR turn is
    /// genuinely in flight before it starts a successor. Without this the interruption path never
    /// runs in a test and a control about interruption ordering passes vacuously.
    @MainActor
    var activeResultSocketForTesting: AppOperationResultSocket? { activeResultSocket }

    /// The interruption state this sink carries, so a service-level control can observe the
    /// cross-turn state the production service actually uses rather than assuming its contents.
    @MainActor
    var interruptionStateForTesting: CloudInterruptionState { interruptionState }

    /// ONE pre-effect hold, used only by controls to strike cancellation deterministically between
    /// the durable claim and the effect. Production never sets it (nil = no pause). The hold is
    /// AWAITED, so the OWNER really suspends here — "the consumer is held" is a fact about the
    /// owner, not about some detached task. Its implementation must be cancellation-INSENSITIVE
    /// (explicit release only), so owner cancellation cannot open it; the caller performs the
    /// ordinary post-suspension cancellation check once it returns.
    var effectGate: ((_ operationId: String) async -> Void)?
    /// The CURRENT turn's cancellation mark, installed by the owning task's handler. Held work
    /// reads it after any suspension; cleared when the turn ends.
    private var currentOwnerCancelFlag: OwnerCancelFlag?

    var ownerCancelledNowForCurrentTurn: Bool { currentOwnerCancelFlag?.isSet ?? false }
    private let playbackSink: VoicePlaybackSink
    private let fingerprintMapper: FingerprintMappingProviding
    private let seekCorrectionTickInterval: TimeInterval
    private let seekCorrectionScheduler: ((TimeInterval, @escaping () -> Void) -> Any?)?
    /// Stops a correction tick token. Tests inject a counter; production invalidates Timers.
    private let seekCorrectionTickCanceller: ((Any?) -> Void)?
    /// The correction window's clock (injected for tests; `CACurrentMediaTime` in
    /// production). Monotonic, never wall time: a wall-clock change mid-session must not
    /// shorten or stretch a correction window.
    private let seekCorrectionNow: () -> TimeInterval
    /// The episode the correction belongs to (injected for tests; the manager's current
    /// episode uuid in production). A correction must never seek a different episode.
    private let seekCorrectionEpisodeId: (() -> String?)?
    /// A correction that has not converged this long after the action's seek gives up.
    private let seekCorrectionWindowSeconds: TimeInterval = 60
    /// Wall-clock cap on a correction session's total age, so a session opened while the
    /// episode stays paused ends even though its playing-time window never fills.
    private let seekCorrectionSessionMaxSeconds: TimeInterval = 120
    /// The uncovered-target seek awaiting its convergence corrections, per ACTION.
    private struct PendingSeekCorrection {
        let targetReferenceMs: Int64
        var correctionsRemaining: Int
        /// Where the head should be if nothing but our own seeks moved it since; also the
        /// reference point the window's movement test compares against (a paused head never
        /// passes it).
        var expectedPlaybackSeconds: Double
        /// Where this action's LAST seek landed: the estimate at first, each corrective
        /// destination after. The correction rule measures the mapped target against this,
        /// not against the drifting head.
        var lastSeekLanding: Double
        /// The cap anchor on the monotonic clock: the seek time, overwritten by the answer
        /// hold's release when that comes later — the cap counts 120 s from the LATER of the
        /// two. Stamped by `restoreTransientAudioState` at every site that ends the pause.
        var capAnchorSeconds: TimeInterval
        /// PLAYING time accumulated toward the window: intervals between polls during which
        /// the head advanced count in full; paused intervals do not.
        var playingSeconds: TimeInterval
        /// The session clock's reading at the previous poll, for the interval above.
        var lastTickAt: TimeInterval
        /// The episode playing when the action sought. Nil only when no identity source exists.
        let episodeId: String?
    }
    private var pendingSeekCorrection: PendingSeekCorrection?
    /// True only WITHIN a `playbackSink.seekTo` call the sink itself issues: the seek event
    /// posts synchronously on main inside that call, so an event arriving while this is set
    /// is the sink's own. Cleared as soon as the call returns. Same shape as Android's
    /// `ownSeekInFlight`.
    private var ownSeekInFlight = false
    private var seekEventObserver: NSObjectProtocol?
    private var correctionTickToken: Any?
    private let playbackPositionMs: () -> Int64
    private let cloudPlaybackContextState: CloudPlaybackContextState
    private let analytics: VoiceAnalytics?
    /// Renders structured `search_results_v1` results. False until the discovery
    /// renderer lands (Item 5 slice 2) — the capability is only advertised when
    /// the client can actually render result/empty/unavailable.
    private let rendersStructuredResults: Bool
    /// Typed-only route hint for the current turn. Free-text turns pass nil and
    /// keep today's interpretation path.
    private let routeHintProvider: () -> CloudRouteHint?

    /// Renders negotiated discovery results. Present only when the UI can show
    /// result/empty/unavailable states — the same condition that justifies
    /// advertising `search_results_v1`.
    private weak var resultsPresenter: DiscoveryResultsPresenting?
    /// Spoken templates for client-authored codes. Injectable so the locale rule
    /// (speak only in the user's own language; earcon otherwise) is testable.
    private let spokenTemplates: SpokenTemplateResolver
    /// The app's live, app-owned confirmation (`pending_confirmation` / `pending_resolution`).
    /// Read at prepare, settled by a matching resolution or by the turn's end. Exposed read-only
    /// so the service's routing path and the conversation-lifetime cancellation reach the SAME
    /// store (the sink owns it, like the interruption state).
    var pendingConfirmations: PendingConfirmationStore { pendingConfirmationsStore }
    private let pendingConfirmationsStore: PendingConfirmationStore
    /// The feedback send path used on `confirm` of `feedback.send` — the form's own reporter,
    /// with `source: voice_feedback`.
    private let feedbackSender: (@MainActor (String, String) async -> FeedbackReporter.Outcome)?
    /// The app's UI language (primary subtag) for `ui_language` on each turn; nil/unknown omits it.
    private let uiLanguageProvider: () -> String?

    /// Audio player for cloud-delivered speech.
    private let audioPlayer: CloudAudioPlayer
    private let playbackManager: PlaybackManager?
    /// Injectable episode-AVAILABILITY source (test seam); nil falls back to the manager.
    private let episodeAvailable: (() -> Bool)?

    /// Playback position captured before `seek_to` / `play_quote` for `stop_quote`.
    private var preQuotePositionMs: Int64?
    /// True when this turn paused playback so we can restore on done/error.
    private var didAutoPause = false
    /// Whether the host was playing when the turn took its hold. The user's own
    /// pause stays the user's; only a hold that stopped running playback is
    /// released by the turn's end (Task 12).
    private var wasPlayingBeforeHold = false
    /// A pause the USER made while the answer hold was active (UI, lock screen,
    /// headset, voice — any host pause event after our own hold pause). The
    /// hold's release honors it: no resume (cloud-assistant.md → playback hold).
    private var userPausedDuringAnswerHold = false
    /// Source of host pause events while the hold is active. Required: production passes
    /// the playbackPaused notification observer, tests a no-op or a fake.
    private let hostPauseObserver: HostPauseObserving

    /// Set when the turn has completed and the player is draining: the hold is
    /// released from `audioPlayerDidStop` rather than at `done`.
    ///
    /// It records WHICH turn deferred, not merely THAT one did. The player's stop notification
    /// carries no turn identity, and a turn's audio can still be draining after a later turn has
    /// taken over the hold, so acting on the flag alone let an older turn's notification restore
    /// playback that the newer turn was deliberately holding.
    /// The deferred restoration, carrying the identity captured WHEN its drain was scheduled:
    /// which turn deferred and which drain it waits on. Neither alone suffices — the current owner
    /// can be the same turn when a foreign notification arrives, and a drain identity alone cannot
    /// say whether this turn still owns the release.
    private var restoreHeldForPlayerDrain: (owner: CloudTurnToken, drainEpoch: Int)?

    /// A turn's latency record, held because its `done` arrived while audio was outstanding and
    /// not yet audible. A short reply's whole stream can end before the first buffer reaches the
    /// player, and a record written at `done` then says `first_audible=absent` for audio that plays.
    /// Written exactly once: when the first audible instant lands, or when playback settles with
    /// nothing marked, or when the next turn starts (a flush, so a record is never left behind).
    /// The argument is the instant taken, nil when none was.
    private var heldLatencyRecord: ((Double?) -> Void)?
    /// The drain this record waits on, bound when the turn schedules it. A stop for an EARLIER
    /// drain (the interrupted turn's cancel, arriving after a follow-up's `done`) says nothing
    /// about this turn's audio and must not write the record; any stop at or after this epoch
    /// proves the output quiesced, the same monotonic rule the playback restore uses.
    private var heldLatencyDrainEpoch: Int?

    private func writeHeldLatencyRecord(firstAudible: Double?) {
        guard let held = heldLatencyRecord else { return }
        heldLatencyRecord = nil
        heldLatencyDrainEpoch = nil
        latencyPlaybackFailureStamp = nil
        held(firstAudible)
    }

    /// Set while THIS sink's turn holds a latency record: stamps `playback_failed` /
    /// `dropped_frames` onto that record when the player reports a failed answer. Bound when
    /// the record is held, cleared when it settles any other way.
    private var latencyPlaybackFailureStamp: ((Int) -> Void)?
    /// THIS sink's live playback hold. Acquired at the turn's admitted dispatch; ownership
    /// TRANSFERS atomically (begin-successor before end-predecessor) when a new turn is admitted,
    /// so a successor never runs hold-free between turns. Released at every terminal: error,
    /// superseded/earlyClose, done-without-pending, and the real drain/stop.
    private var heldPlaybackToken: GracePeriodSignal.PlaybackHoldToken?
    /// A rolled-back admission's hold, kept live until the retire stop it is waiting on
    /// CONFIRMS (review 8eb9fb44): the hold is the last live one over the predecessor's
    /// still-outstanding output, so its release responsibility transfers to the stop
    /// confirmation instead of firing at rollback time.
    private var pendingHoldRelease: (hold: GracePeriodSignal.PlaybackHoldToken, epoch: Int)?
    var pendingHoldReleaseEpochForTesting: Int? { pendingHoldRelease?.epoch }
    private let onGracePlaybackHoldBegin: ((Int?) -> GracePeriodSignal.PlaybackHoldToken?)?
    private let onGracePlaybackHoldEnd: ((GracePeriodSignal.PlaybackHoldToken?) -> Void)?
    /// The in-flight turn. A new turn supersedes it: the older turn stops
    /// consuming its stream and stops touching playback/analytics state, so two
    /// overlapping turns (double wake, barge-in) cannot interleave actions or
    /// double-restore the pause.
    private var activeTurn: CloudTurnToken?
    /// PLAYBACK ownership, distinct from consumer-Task lifetime (review 14f66b72): a turn that
    /// finished its NETWORK work can still own pending player audio (a deferring drain), so a
    /// successor must retire THAT even though `activeTurn` is already gone. Set at each
    /// admission transfer; never cleared on completion — retirement is by the next transfer.
    private var playbackOwner: CloudTurnToken?

    /// Cancellation handle for one logical turn.
    final class CloudTurnToken: Hashable {
        private let lock = NSLock()
        private var cancelled = false
        /// The retire identity captured for THIS turn at the successor's admission transfer
    /// (review 14f66b72): stored ON the token so it lives exactly as long as the suspended
    /// turn that must await it — no shared table to reap, and no reap can discard it early.
    private let tokenLock = NSLock()
    private var capturedRetireEpochStorage: Int?
    /// The grace playback hold THIS turn acquired at its admitted dispatch. Carried on the token so
    /// a deferred release, which runs after the turn returned, still ends only its own hold.
    var acquiredHold: GracePeriodSignal.PlaybackHoldToken?
    var capturedRetireEpoch: Int? {
        get { tokenLock.lock(); defer { tokenLock.unlock() }; return capturedRetireEpochStorage }
        set { tokenLock.lock(); capturedRetireEpochStorage = newValue; tokenLock.unlock() }
    }
    /// Identity for the captured-retire table: object identity (a token is never reused).
        nonisolated func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
        nonisolated static func == (lhs: CloudTurnToken, rhs: CloudTurnToken) -> Bool {
            lhs === rhs
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        // MARK: - Effect admission after an interruption
        //
        // `cloud-assistant.md` → Interruption: once a successor has interrupted this turn, its
        // late frames are REJECTED — "the client stops local output and clears buffered answer
        // audio while retaining captured user input". Effects already executed are kept, but
        // nothing NEW may run after the interrupt is SENT.
        //
        // Cancellation is NOT that moment. The successor sends the interrupt and then WAITS for
        // this turn's terminal before cancelling it, so between the send and the terminal the
        // interrupted turn is still live and would otherwise admit an action that had already
        // arrived on its socket. The mark is therefore set at the SEND, and `executeAction`
        // refuses on it — the same refusal path as an owner cancellation, so the turn is
        // classified as an incomplete turn rather than a completed one.
        private var effectsClosedStorage = false

        /// No further effect of this turn may run: a successor has interrupted it.
        var effectsClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return effectsClosedStorage
        }

        /// Idempotent: the first interrupt of this turn closes it, later ones change nothing.
        func closeEffects() {
            lock.lock()
            effectsClosedStorage = true
            lock.unlock()
        }

        // MARK: - Interruption acknowledgement latch
        //
        // When a successor interrupts this turn, it must NOT proceed until this turn's terminal
        // has actually arrived (reviewer ff00457c item 1). Cancelling immediately ends the receive
        // loop through the owner-cancel path, so the `done`/`error` branches that carry the
        // interruption transitions are never reached and the acknowledgement is silently skipped.
        //
        // The latch CARRIES A BOUND RESOLUTION, not a bare boolean (reviewer eaa8c06a). A boolean
        // let both `.done` and `.error` wake the successor, which then unconditionally proceeded to
        // authenticate: a refusal therefore promoted an unacknowledged utterance into an ordinary
        // turn, and so did a timeout and an undelivered send. The resolution is now explicit and
        // only `.acknowledged` may lead to submission.
        //
        // Bounded by the waiter's own timeout, so a server that never answers cannot wedge the
        // sink. One-shot: the ticket has exactly one winner, so a terminal landing at the same
        // instant as the timer cannot double-resume.
        private var resolution: InterruptionResolution?

        /// How this turn resolved for an interruption waiter.
        enum InterruptionResolution: Equatable {
            /// A `done` arrived — even a `completed` one. This is the only outcome that may submit
            /// the held follow-up.
            case acknowledged
            /// An `error` terminal: the server refused the interruption. Nothing may be submitted.
            case refused
            /// No resolution: the bound expired, or the send never reached the server. Nothing may
            /// be submitted, and the held input must not be promoted to an ordinary turn.
            case failed
        }

        private var acknowledgementTicket: AcknowledgementTicket?

        /// Park until this turn's interruption resolves, or the bound expires.
        ///
        /// The result must be acted on, not treated as success: `.refused` and `.failed` both
        /// forbid submission. Deliberately a single one-shot continuation rather than a task group
        /// racing a sleep — a group that resumed a parked waiter after the timeout branch had
        /// already won would resume a continuation whose task had been cancelled, which is
        /// undefined. The ticket pattern here has exactly one winner.
        func awaitAcknowledgement(timeout: TimeInterval) async -> InterruptionResolution {
            let ticket = AcknowledgementTicket()
            return await withCheckedContinuation { continuation in
                lock.lock()
                if let resolution {
                    lock.unlock()
                    continuation.resume(returning: resolution)
                    return
                }
                ticket.continuation = continuation
                // Arm the bound under the lock, so its field write cannot race a settlement
                // reading the ticket's fields (a TSan-reported race lived exactly here). The
                // bound only sleeps and then re-enters the one-shot transition below, so a
                // terminal landing at the same instant still cannot double-resume.
                ticket.timer = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    _ = self?.settleAcknowledgement(.failed)
                }
                acknowledgementTicket = ticket
                lock.unlock()
            }
        }

        /// One-shot settlement of the acknowledgement wait. Returns the value the waiter was
        /// resumed with, or nil when another path already settled it.
        @discardableResult
        private func settleAcknowledgement(_ outcome: InterruptionResolution) -> InterruptionResolution? {
            // Collect and CLEAR the ticket's fields under the lock: both sides touch them from
            // different executors (the wait parks on the route's task, the terminal lands on
            // main), and the unlocked tail was the other half of the TSan-reported race. The
            // resume itself still happens outside the lock — resuming under a lock risks a
            // deadlock if the resumed task re-enters synchronously.
            lock.lock()
            // FIRST settlement wins, and it is recorded even with nobody waiting, so a waiter that
            // parks later reads it immediately.
            guard resolution == nil else {
                lock.unlock()
                return nil
            }
            resolution = outcome
            let ticket = acknowledgementTicket
            acknowledgementTicket = nil
            ticket?.timer?.cancel()
            let parkedContinuation = ticket?.continuation
            ticket?.continuation = nil
            lock.unlock()
            parkedContinuation?.resume(returning: outcome)
            return outcome
        }

        /// The turn settled with a terminal. `.acknowledged` for `done` (even `completed`),
        /// `.refused` for an `error`. Idempotent: a late second terminal settles nothing.
        func markAcknowledgement(_ outcome: InterruptionResolution) {
            _ = settleAcknowledgement(outcome)
        }
    }


    private final class AcknowledgementTicket: @unchecked Sendable {
        var continuation: CheckedContinuation<CloudTurnToken.InterruptionResolution, Never>?
        var timer: Task<Void, Never>?
    }

    // `nonisolated`: the sink conforms to `CloudAudioPlayer.Delegate`, which is
    // `@MainActor`, so `CloudRouteSink` is implicitly main-actor-isolated. The
    // assembly that builds it is not, and construction only stores dependencies
    // (no main-actor state is touched), so the initializer is safe to call from
    // any context.
    nonisolated init(
        clientFactory: @escaping () -> CloudRouteClient = CloudRouteSink.productionClientFactory(),
        // ONE ACCOUNT-STATE GATE (merge of the two PRs' guards): a question needs an account,
        // so a signed-out or terms-held turn is refused with the block's spoken line plus the
        // matching hook (sign-in sheet / updated-terms notice) instead of the bare error
        // earcon. Local playback commands never reach this sink, so only questions gate.
        // Signed out wins when both hold (terms cannot be accepted signed out). The default is
        // no gate at all: the assembly always wires the real account-state closure, and tests
        // pass `nil` so behavior matches whatever account state the test means to describe.
        accountBlock: (() -> AccountBlock?)? = nil,
        onAccountBlocked: ((AccountBlock) -> Void)? = nil,
        isConfigured: @escaping () -> Bool = { !CloudConfig.shared.baseUrl.isEmpty },
        audioPlayer: CloudAudioPlayer? = nil,
        playbackManager: PlaybackManager? = nil,
        playbackSink: VoicePlaybackSink,
        fingerprintMapper: FingerprintMappingProviding,
        playbackPositionMs: @escaping () -> Int64,
        episodeAvailable: (() -> Bool)? = nil,
        cloudPlaybackContextState: CloudPlaybackContextState,
        analytics: VoiceAnalytics? = nil,
        rendersStructuredResults: Bool = false,
        routeHintProvider: @escaping () -> CloudRouteHint? = { nil },
        resultsPresenter: DiscoveryResultsPresenting? = nil,
        spokenTemplates: SpokenTemplateResolver = SpokenTemplateResolver(),
        operationResultConsumer: CloudOperationResultConsuming? = nil,
        interruptionAcknowledgementTimeout: TimeInterval = CloudRouteSink.interruptionAcknowledgementTimeout,
        operationJournal: OperationJournal? = nil,
        // Last so a call site can always supply them after whatever other defaults it uses.
        conversationManager: CloudConversationManager = CloudConversationManager(),
        conversationSelectionProvider: @escaping () -> CloudConversationSelection = { .wakeWord },
        // Interruption state (cloud-assistant.md → Interruption, spec c5fe3416): the retained
        // follow-up and the pending report, held ACROSS turn boundaries. A default instance keeps
        // direct-constructed test sinks working; production passes the service's one instance so
        // two turns of the same app session share it.
        interruptionState: CloudInterruptionState = CloudInterruptionState(),
        // Grace contract (token ownership holds): from the ADMITTED dispatch through done and the
        // actual drain/stop, the turn's window expiry is SUSPENDED and resumes EXACTLY once when
        // the last hold releases. Identity is bound at acquisition (live generation only); release
        // is per-token, so a stale terminal never clears another owner's hold. Optional so
        // direct-constructed sinks in tests opt in.
        // SEEK CORRECTION (timeline-alignment.md § Action position conversion): an uncovered
        // reference target seeks its estimate and is corrected after matching converges. The
        // poll runs on this scheduler; production repeats on a timer, tests drive ticks.
        seekCorrectionTickInterval: TimeInterval = 1.0,
        seekCorrectionScheduler: ((TimeInterval, @escaping () -> Void) -> Any?)? = { interval, fire in
            let timer = Timer(timeInterval: interval, repeats: true) { _ in fire() }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        },
        seekCorrectionTickCanceller: ((Any?) -> Void)? = nil,
        seekCorrectionNow: (() -> TimeInterval)? = nil,
        seekCorrectionEpisodeId: (() -> String?)? = nil,
        onGracePlaybackHoldBegin: ((Int?) -> GracePeriodSignal.PlaybackHoldToken?)? = nil,
        onGracePlaybackHoldEnd: ((GracePeriodSignal.PlaybackHoldToken?) -> Void)? = nil,
        // Carries ADMITTED-WORK authority to the dispatch fence. A turn admitted before the
        // deadline stays eligible through recognition (voice-control-core.md:270), so its claim
        // can be granted after the window expires and the live origin has moved on. The fence
        // must therefore admit an origin that this turn still HOLDS, not only the origin that is
        // live now — otherwise the granted claim is refused one step later. Retirement
        // (privacy/route) still refuses, because a retired turn is not admitted work. Absent by
        // default, so a direct-constructed sink keeps the live-origin-only fence.
        admittedWorkAuthority: (() -> GracePeriodSignal.AdmittedWorkAuthority?)? = nil,
        // Called ONCE per turn at the send boundary (the point after which a newer wake treats
        // the turn as barge-in), so the grace signal records the dispatch for BOTH dispatch
        // paths: the model-chosen cloud route and the escalation route.
        dispatchAdmissionBoundary: ((String) -> Void)? = nil,
        // PARITY WINDOW (cloud-assistant.md, Interruption; same rule as Android): the engine's latest-started
        // speech epoch, read DIRECTLY at render - not a copy fed by onset callbacks, whose
        // echo gate and main-queue hop can leave a just-started speech out of a fed copy. The
        // straggler window keys on this value at the moment the interrupted turn renders its
        // error. Default nil, so a direct-constructed sink without an engine keeps the
        // onset-fed fallback.
        speechEpochOfSpeechInFlight: (() -> UInt64)? = nil,
        // Host pause events while the turn's hold is active (cloud-assistant.md → playback
        // hold). Required: production passes the playbackPaused notification observer, tests
        // a no-op or a fake — no sink may silently lose the rule.
        hostPauseObserver: HostPauseObserving,
        // The app's live app-owned confirmation (voice-intents.md > Multi-Turn and Confirmation).
        // The sink begins one when a cloud `action` names an operation that requires confirmation,
        // carries it on every turn while it lives, and executes it only on a matching
        // `pending_resolution`. Production passes the shared store; a direct-constructed sink
        // gets its own.
        pendingConfirmations: PendingConfirmationStore = PendingConfirmationStore(),
        // The crash-reporting SDK's feedback send path, the SAME one the form uses
        // (feedback-and-error-triage.md, What the apps send): a confirmed voice feedback goes
        // through here tagged `source: voice_feedback` instead of `help_feedback`. Returns the
        // Outcome; nil (the default) means no sender is wired and a confirmed send fails.
        feedbackSender: (@MainActor (String, String) async -> FeedbackReporter.Outcome)? = nil,
        // The app's UI language (the primary subtag of its current UI locale), sent as
        // `ui_language` when known (cloud-assistant.md > API, the language rule). Read per turn.
        uiLanguageProvider: @escaping () -> String? = { CloudRouteSink.uiLanguageFromLocale() }
    ) {
        self.onGracePlaybackHoldBegin = onGracePlaybackHoldBegin
        self.onGracePlaybackHoldEnd = onGracePlaybackHoldEnd
        self.admittedWorkAuthority = admittedWorkAuthority
        self.dispatchAdmissionBoundary = dispatchAdmissionBoundary
        self.speechEpochOfSpeechInFlight = speechEpochOfSpeechInFlight
        self.hostPauseObserver = hostPauseObserver
        self.pendingConfirmationsStore = pendingConfirmations
        self.feedbackSender = feedbackSender
        self.uiLanguageProvider = uiLanguageProvider
        self.clientFactory = clientFactory
        self.accountBlock = accountBlock ?? { nil }
        self.onAccountBlocked = onAccountBlocked
        self.isConfigured = isConfigured
        self.conversationManager = conversationManager
        self.conversationSelectionProvider = conversationSelectionProvider
        self.interruptionState = interruptionState
        self.interruptionAcknowledgementTimeout = interruptionAcknowledgementTimeout

        self.playbackManager = playbackManager
        self.playbackSink = playbackSink
        self.fingerprintMapper = fingerprintMapper
        self.seekCorrectionTickInterval = seekCorrectionTickInterval
        self.seekCorrectionScheduler = seekCorrectionScheduler
        self.seekCorrectionTickCanceller = seekCorrectionTickCanceller
        self.seekCorrectionNow = seekCorrectionNow ?? { CACurrentMediaTime() }
        self.seekCorrectionEpisodeId = seekCorrectionEpisodeId
        self.playbackPositionMs = playbackPositionMs
        self.episodeAvailable = episodeAvailable
        self.cloudPlaybackContextState = cloudPlaybackContextState
        self.analytics = analytics
        self.rendersStructuredResults = rendersStructuredResults
        self.routeHintProvider = routeHintProvider
        self.resultsPresenter = resultsPresenter
        self.operationResultConsumer = operationResultConsumer
        self.operationJournal = operationJournal
        self.spokenTemplates = spokenTemplates
        // Assigned last, and its delegate is set after every stored property is
        // initialized: `audioPlayer.delegate = self` reads `self` to make the
        // delegate reference, which Swift forbids before the initializer fully
        // initializes `self`.
        let resolvedAudioPlayer = audioPlayer ?? CloudAudioPlayer()
        self.audioPlayer = resolvedAudioPlayer
        resolvedAudioPlayer.delegate = self
        // Assigned last: the escaping closure captures `self`, which Swift forbids before
        // every stored property is initialized.
        seekEventObserver = NotificationCenter.default.addObserver(
            forName: Constants.Notifications.playbackSeekPerformed,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let target = note.userInfo?[Constants.Notifications.playbackSeekTargetSecondsKey] as? TimeInterval
            else { return }
            MainActor.assumeIsolated {
                self.handlePlaybackSeekEvent(targetSeconds: target)
            }
        }
    }

    /// Renders a negotiated discovery result (result / no-match). Rendering
    /// never initiates playback — selection goes through
    /// `DiscoverySelectionHandler`.
    func presentDiscoveryResults(_ model: DiscoveryResultsViewModel) {
        resultsPresenter?.present(model)
    }

    // REQUEST OWNERSHIP (owner delta 3484cbc/5eca874, reviewer 39beabc7/a2723c92): one logical
    // dispatch per utterance. A duplicate invocation for the SAME utterance joins the owner (in
    // flight) or observes its settled result — never a second wire request. INDEPENDENT
    // utterances dispatch independently.
    //
    // RETENTION. Per-utterance OWNERSHIP records live for the WINDOW's lifetime with no cap and
    // no eviction. A window change does not destroy in-flight records: a held duplicate joiner
    // must still be settled by its owner, so in-flight records survive retirement and are
    // settled with that owner's result; only SETTLED records and effect claims retire. Each
    // record carries an ownership INSTANCE, so a late owner completing after its window retired
    // cannot publish into the successor's map — it settles its own waiters and stops.
    private let ownershipLock = NSLock()

    /// One OWNERSHIP record per utterance dispatch. It carries the ownership INSTANCE that
    /// admission tokens bind to and ONE terminal state. LIFETIME is arc: the sink's live map holds
    /// the record until retirement detaches it, and each ADMITTED caller'S TOKEN holds it while
    /// that caller is still resolving (`DispatchToken.record`). A detached record is therefore
    /// deallocated exactly when its live-map entry and its last outstanding token are both gone —
    /// no counter, no second map (reviewer be89233d/f3492082).
    final class UtteranceRecord {
        let origin: Int?
        let instance = UUID()
        /// The record's ONE terminal state: nil until it settles, then the result it settled with.
        /// A retired record keeps its terminal result for its admitted joiners.
        var terminalResult: CloudRouteResult?
        /// Admitted callers parked awaiting this record's terminal result.
        var waiters: [CheckedContinuation<CloudRouteResult, Never>] = []
        /// True when retirement detached this record from the live map. A detached record answers
        /// only its admitted callers and never stands in for a successor's map entry.
        var detached = false
        init(origin: Int?) { self.origin = origin }
    }
    /// Records keyed by (utterance id, origin). This is the only index: an id may be live in two
    /// windows at once (a delayed admitted turn and a successor reusing the id), and each must
    /// keep its own ownership until its own token releases it. There is no second id-keyed map:
    /// a single id slot either hides a delayed turn's record behind a successor's or vice versa.
    private var recordsByIdentity: [RecordKey: UtteranceRecord] = [:]

    /// Identifies one dispatch's ownership: an utterance id is only unique WITHIN a window, so the
    /// origin is part of the identity.
    struct RecordKey: Hashable {
        let utteranceId: String
        let origin: Int
    }
    /// Retirement detaches records from the live map; each record is held only by the ownership
    /// tokens that were admitted against it (owner + joiners), and is released by the last of
    /// them to resolve. There is no separate long-lived map to leak.
    /// The window identity the retained SETTLED results belong to.
    private var retainedOrigin: Int?

    /// Retires the retained dispatch state when the grace window changes (or ends). SETTLED
    /// results and effect claims retire with the window — a new window starts clean. IN-FLIGHT
    /// records are RETAINED so their held joiners are still settled by their owner; they accept
    /// no new joiners and cannot publish into the new window.
    /// TEST seam: whether a record is nameable for this EXACT identity.
    func hasRecordForTesting(utteranceId: String, origin: Int) -> Bool {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        return recordsByIdentity[RecordKey(utteranceId: utteranceId, origin: origin)] != nil
    }

    /// TEST seam resolution: the record of the LIVE origin for this id, or the only entry when
    /// just one exists. There is no id-keyed slot behind this.
    private func recordForTesting(utteranceId: String) -> UtteranceRecord? {
        let liveOrigin = conversationManager.liveOriginForTesting
        let entries = recordsByIdentity.filter { $0.key.utteranceId == utteranceId }
        if entries.count == 1 { return entries.first?.value }
        return entries.first { $0.key.origin == liveOrigin }?.value
    }

    /// Releases the index entry of a DELAYED admitted turn whose final owner has gone. The record
    /// object itself is not detached: already-issued tokens and parked waiters keep it alive and
    /// resolve exactly as before. Only its nameability ends, and only for the non-live origin — a
    /// live-window turn's settled dedup lifetime is unchanged.
    func releaseRetainedAdmittedDispatch(utteranceId: String, origin: Int) {
        ownershipLock.lock(); defer { ownershipLock.unlock() }
        guard origin != conversationManager.liveOriginForTesting else { return }
        recordsByIdentity.removeValue(forKey: RecordKey(utteranceId: utteranceId, origin: origin))
    }

    func retireRetainedDispatchesIfWindowChanged(to origin: Int?) {
        ownershipLock.lock()
        if origin != retainedOrigin {
            // Every record belongs to the OLD window. Detach them all from the live map: a
            // detached record accepts no new joiners and, crucially, must not block a same-id
            // utterance in the NEW window. Each detached record is still reachable through the
            // ownership TOKENS admitted against it, so its admitted callers resolve against it and
            // it is RELEASED by the last of them (reviewer be89233d) — no immortal second map.
            //
            // A RECORD of admitted work is the exception, and it is not an immortal second map:
            // the same token lifetime that keeps it reachable through its token must also keep it
            // NAMEABLE by id, or a repeated callback for that delayed turn would find no record
            // and mint a FRESH one — fresh ownership for work that already owns a dispatch. Its
            // origin is no longer live and it can only be reached by the utterance that holds the
            // reservation, so it neither blocks a new window's same-id utterance nor grows
            // unboundedly: it is released exactly like every other record, by its token.
            let authority = admittedWorkAuthority?()
            var retained: [(RecordKey, UtteranceRecord)] = []
            for (key, record) in recordsByIdentity {
                let isAdmittedElsewhere = key.origin != origin
                    && authority?.isAdmittedWork(key.utteranceId, key.origin) == true
                if isAdmittedElsewhere {
                    // Still nameable by its own identity so a repeated callback JOINS it.
                    retained.append((key, record))
                } else {
                    record.detached = true
                    recordsByIdentity.removeValue(forKey: key)
                }
            }
        }
        retainedOrigin = origin
        ownershipLock.unlock()
    }

    /// Admits a dispatch for the utterance and returns its ownership token ATOMICALLY, fenced by
    /// the LIVE origin, which is validated BEFORE any record is inspected so a stale caller can
    /// never observe or join a successor's record (reviewer 8501bd91).
    ///
    /// The returned token CARRIES the record it was admitted against, so a caller that pauses and
    /// resumes after a window change still resolves against ITS OWN record — a reused utterance id
    /// is never mistaken for the same owner (reviewer 8501bd91/be89233d).
    func beginDispatch(utteranceId: String?, origin: Int?) -> CloudDispatchOwnership {
        guard let utteranceId else {
            // No identity: legacy per-call effects, no join semantics, no retained record.
            return .owner(.init(utteranceId: "", instance: UUID(), record: nil))
        }
        // COHERENT ADMISSION (review 4d474d80/086c0172): the decision reads main-bound state
        // (origin liveness, the turn's admitted-work answer), so it must run ON the main queue,
        // and its publication (recordsByIdentity) must be atomic with that decision or a
        // retirement between snapshot and publication could admit a stale origin. Both are
        // achieved by performing decision AND publication in ONE main-queue block, guarded by
        // `ownershipLock` taken ON main. Lock order stays safe in both directions: every other
        // `ownershipLock` holder never hops to main while holding the lock (verified: the waiter
        // continuation path, `settle`, and the test accessors are main-sync-free under the lock),
        // so an off-main holder cannot deadlock against this main-queue admission; and this block,
        // once running on main, performs no further cross-queue hops. Retirement that lands before
        // the block runs is simply observed by the decision; retirement after publication settles
        // through the normal ownership path.
        // CLOUD-BOUND, recorded before the admission decision: the dispatch is happening for this
        // utterance either way, and the router's terminal will consult this to decide whether a
        // locally-handled turn may drop its instants.
        guard let origin else { return .refused }
        let decideAndPublish: () -> CloudDispatchOwnership = {
            // TEST HOOK (review 5fa6e007): an explicit interleaving barrier INSIDE the coherent
            // block — production nil. A control can pause the admission mid-decision, perform a
            // window retirement, and release, proving the decision observes the retirement because
            // it reads state INSIDE the block (never from a pre-block snapshot).
            self.admissionInterleavingBarrierForTesting?()
            let originIsLive = origin == self.conversationManager.liveOriginForTesting
            let turnHoldsAdmittedWork: Bool = {
                guard let authority = self.admittedWorkAuthority?() else { return false }
                return authority.isAdmittedWork(utteranceId, origin)
            }()
            self.ownershipLock.lock()
            defer { self.ownershipLock.unlock() }
            guard originIsLive || turnHoldsAdmittedWork else { return .refused }
            // ORIGIN-BOUND ownership: a retained record is only the SAME ownership if it belongs to
            // THIS request's origin. A retained record of a different origin must not be joined or
            // observed — otherwise a new-window request that happens to reuse the id would inherit
            // (or be settled by) the earlier window's turn. It is a different turn entirely.
            // The authoritative lookup is (id, origin): an id may be live in two windows at once, and
            // each owns its own record until its own token releases it. Looking up by id alone would
            // let a successor's turn take over the earlier turn's record — making the earlier id
            // unnameable while its token is still live, so its repeated callback would acquire a
            // FRESH owner instead of joining the original.
            let key = RecordKey(utteranceId: utteranceId, origin: origin)
            if let existing = self.recordsByIdentity[key] {
                if let terminal = existing.terminalResult { return .settled(terminal) }
                return .join(.init(utteranceId: utteranceId, instance: existing.instance, record: existing))
            }
            let record = UtteranceRecord(origin: origin)
            self.recordsByIdentity[key] = record
            return .owner(.init(utteranceId: utteranceId, instance: record.instance, record: record))
        }
        if Thread.isMainThread { return decideAndPublish() }
        var disposition: CloudDispatchOwnership!
        DispatchQueue.main.sync { disposition = decideAndPublish() }
        return disposition
    }

    /// Public dispatch entry, fenced by the ownership TOKEN from `beginDispatch`. Only the token
    /// owner runs the wire turn; `.join` awaits the owner's record; `.settled` observes the
    /// retained result; `.refused` dispatches WITHOUT utterance identity (the bound refuses it
    /// downstream) rather than borrowing another caller's ownership.
    func routeToCloud(
        request: String,
        tier: CloudTier,
        context: PlaybackContext,
        origin: Int?,
        selection: CloudConversationSelection?,
        utteranceId: String? = nil,
        captureEpoch: UInt64? = nil,
        preparedObserver: PreparedObserver? = nil,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        latency: LatencyHandle = LatencyHandle(),
        ownership: CloudDispatchOwnership? = nil
    ) async -> CloudRouteResult {
        guard let utteranceId else {
            return await routeToCloudOwned(
                request: request, tier: tier, context: context, origin: origin,
                selection: selection, utteranceId: nil, preparedObserver: preparedObserver,
                sourceTranscript: sourceTranscript, sourceLanguage: sourceLanguage, latency: latency
            )
        }
        // FIRST REPORT WINS, PARITY RULE: every utterance whose speech started no later than
        // the newest speech in flight when the interrupted turn rendered its error is a
        // straggler - discarded silently, never submitted. The window stays OPEN across
        // discards: one speech can shed several utterances, and closing on the first would
        // submit its second. The first utterance of LATER speech closes the window - that is
        // a fresh question. A turn with no epoch (no speech segment) submits.
        if let captureEpoch, let armedEpoch = stragglerCaptureEpoch {
            if captureEpoch > armedEpoch {
                stragglerCaptureEpoch = nil
            } else {
                FileLog.shared.addMessage(
                    "[VoicePipeline] utterance \(utteranceId) discarded silently - its capture's "
                    + "interrupted turn already reported its own error (first report wins)"
                )
                // The caller may already hold an ADMITTED dispatch for this utterance (its
                // ownership token predates the routing). Settle its record here: the discard
                // ends the utterance, so its record must not sit unsettled in the live map
                // until the window changes.
                if case let .owner(token) = ownership, let record = token.record {
                    settle(record, with: CloudRouteResult(response: .silent, outcome: .refused))
                }
                return CloudRouteResult(response: .silent, outcome: .refused)
            }
        }
        let disposition: CloudDispatchOwnership = ownership ?? beginDispatch(utteranceId: utteranceId, origin: origin)
        switch disposition {
        case let .settled(result):
            return result
        case let .join(token):
            return await resolveJoin(token: token)
        case .refused:
            return await routeToCloudOwned(
                request: request, tier: tier, context: context, origin: origin,
                selection: selection, utteranceId: nil, preparedObserver: preparedObserver,
                sourceTranscript: sourceTranscript, sourceLanguage: sourceLanguage, latency: latency
            )
        case let .owner(token):
            // A join for a straggler epoch cannot happen: the discard above precedes beginDispatch.
            guard token.utteranceId == utteranceId else {
                return await resolveJoin(token: token)
            }
            return await ownDispatch(
                token: token, request: request, tier: tier, context: context, origin: origin,
                selection: selection, utteranceId: utteranceId, captureEpoch: captureEpoch,
                preparedObserver: preparedObserver,
                sourceTranscript: sourceTranscript, sourceLanguage: sourceLanguage, latency: latency
            )
        }
    }

    /// Settles ONE admitted caller against the record its TOKEN was issued for. A record that is
    /// terminal answers immediately; otherwise the caller parks on that record. Either way the
    /// caller RELEASES its reference, so a detached terminal record is dropped once no admitted
    /// caller needs it (reviewer be89233d).
    private func resolveJoin(token: CloudDispatchOwnership.DispatchToken) async -> CloudRouteResult {
        guard let record = token.record else {
            return CloudRouteResult(response: .earcon(.error), outcome: .refused)
        }
        let result: CloudRouteResult = await withCheckedContinuation { (continuation: CheckedContinuation<CloudRouteResult, Never>) in
            ownershipLock.lock()
            if let terminal = record.terminalResult {
                ownershipLock.unlock()
                continuation.resume(returning: terminal)
            } else {
                record.waiters.append(continuation)
                ownershipLock.unlock()
            }
        }
        return result
    }

    /// Runs the WIRE turn for the token owner. Liveness is decided against the LIVE map, not the
    /// token, because retirement may have intervened between admission and this entry.
    private func ownDispatch(
        token: CloudDispatchOwnership.DispatchToken,
        request: String,
        tier: CloudTier,
        context: PlaybackContext,
        origin: Int?,
        selection: CloudConversationSelection?,
        utteranceId: String,
        captureEpoch: UInt64? = nil,
        preparedObserver: PreparedObserver?,
        sourceTranscript: String?,
        sourceLanguage: String?,
        latency: LatencyHandle = LatencyHandle()
    ) async -> CloudRouteResult {
        guard let record = token.record else {
            return CloudRouteResult(response: .earcon(.error), outcome: .refused)
        }
        // Is this token's record STILL the live record for the utterance? A detached record (its
        // window closed) or a replaced one means this caller no longer owns a live turn.
        let isLive: Bool = {
            ownershipLock.lock(); defer { ownershipLock.unlock() }
            guard recordsByIdentity.values.contains(where: { $0 === record }) else { return false }
            return true
        }()
        guard isLive else {
            // The window closed (or the record was replaced) between admission and dispatch: this
            // caller owns no live turn. Settle EVERY admitted caller (itself included) with the
            // record's terminal result and release, so nothing is abandoned (reviewer be89233d).
            // THE HOP INTO THE SINK (design S0): the off-main `beginDispatch` decision and this
            // main-actor hop can span a wake, whose detach is exactly the not-live case. A turn
            // the fence refuses is stale work: SILENT — never the error earcon.
            let staleAtDispatch: Bool = {
                guard let origin, let authority = admittedWorkAuthority?() else { return false }
                return authority.isStaleBySupersession(utteranceId, origin)
            }()
            let settlement = CloudRouteResult(
                response: staleAtDispatch ? .silent : .earcon(.error),
                outcome: .refused
            )
            settle(record, with: settlement)
            return settlement
        }

        let result = await routeToCloudOwned(
            request: request, tier: tier, context: context, origin: origin,
            selection: selection, utteranceId: utteranceId, captureEpoch: captureEpoch,
            preparedObserver: preparedObserver,
            sourceTranscript: sourceTranscript, sourceLanguage: sourceLanguage, latency: latency
        )
        settle(record, with: result)
        return result
    }

    /// Terminal settlement of a record: the result is stored ONCE on the record's own instance,
    /// every parked waiter is resumed with it, and the record leaves the live map if it was
    /// detached (a stale owner must never stand in for a successor's map entry). The record itself
    /// survives until its last admitted caller releases it (reviewer be89233d).
    private func settle(_ record: UtteranceRecord, with result: CloudRouteResult) {
        ownershipLock.lock()
        if record.terminalResult == nil { record.terminalResult = result }
        let settlement = record.terminalResult!
        let waiters = record.waiters
        record.waiters = []
        // A record that is NO LONGER the live one for its utterance (a successor holds the id) must
        // not stand in for the successor: drop the map entry so the successor is unaffected.
        for (key, live) in recordsByIdentity where live === record && record.detached {
            recordsByIdentity.removeValue(forKey: key)
        }
        ownershipLock.unlock()
        waiters.forEach { $0.resume(returning: settlement) }
    }

    /// The response for a turn whose held utterance was DISCARDED (refusal or acknowledgement
    /// expiry): the bare error earcon - the local generic failure the contract reports and the
    /// listener is owed (cloud-assistant.md, Interruption; matches Android). A turn a newer wake
    /// fenced during the acknowledgement wait is stale work: it drops SILENTLY, because the error
    /// earcon is exactly what a superseded turn must never play - the newer wake owns the user's
    /// ear now.
    private func discardedFollowUpResponse(
        utteranceId: String?,
        origin: Int?,
        forInterrupt interruptedRequestId: String?
    ) -> VoiceResponse {
        if let origin,
           let utteranceId,
           admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
            FileLog.shared.addMessage(
                "[CloudRoute] held follow-up discarded for a superseded turn - silent: \(utteranceId)"
            )
            return .silent
        }
        // FIRST REPORT WINS: once a failure has been reported for this interrupt (the
        // interrupted turn's own error terminal already rendered), any later failure for it
        // renders nothing. This discard IS the report when none has rendered yet, so it marks
        // the interrupt here - that marking is what makes a later failure for the same
        // interrupt render nothing.
        if let interruptedRequestId {
            if interruptionState.errorAlreadyReported(forRequestId: interruptedRequestId) {
                FileLog.shared.addMessage(
                    "[CloudRoute] held follow-up discarded for turn \(interruptedRequestId) - "
                    + "silent: a failure was already reported for this interrupt"
                )
                return .silent
            }
            interruptionState.markErrorReported(forRequestId: interruptedRequestId)
        }
        return .earcon(.error)
    }

    private func routeToCloudOwned(
        request: String,
        tier: CloudTier,
        context: PlaybackContext,
        origin: Int?,
        selection: CloudConversationSelection?,
        utteranceId: String?,
        captureEpoch: UInt64? = nil,
        preparedObserver: PreparedObserver?,
        sourceTranscript: String?,
        sourceLanguage: String?,
        latency: LatencyHandle = LatencyHandle()
    ) async -> CloudRouteResult {
        // Recorded before any guard: what selected this turn is a property of the TURN, not of
        // whether the sink happens to be configured. Recording after the configured check made
        // the seam blind to exactly the refused turns a caller-level case most needs to observe.
        MainActor.assumeIsolated {
            lastSelectionForTesting = selection ?? (try? conversationSelectionProvider())
            lastOriginForTesting = origin
        }
        // MISSING-ID REFUSAL (reviewer 9ab31c6d): a dispatch without an admitted utterance
        // identity has no honest `request_id` to present, so it is refused BEFORE prepare,
        // before any client creation, and before touching successor-owned state — the sink
        // never lets the turn reach the wire under a fabricated identity.
        guard let utteranceId else {
            return CloudRouteResult(response: .silent, outcome: .refused)
        }
        // REFUSED BEFORE A TURN IS BUILT (signed out, terms not current, cloud not configured, or
        // the origin not live): the reply could not reach the cloud coordinator, so the pending
        // flow is cancelled and nothing executes (voice-intents.md > Multi-Turn and Confirmation).
        // ONE ACCOUNT-STATE GATE: a question needs a signed-in account with current Terms,
        // so an unready turn is refused here — BEFORE prepare and before the wire — with the
        // block's line spoken in the user's own locale (untranslated locales keep the error
        // earcon per the spoken-template rule) and the matching hook presented (sign-in sheet
        // or updated-terms notice). Local playback commands never reach this sink, so only
        // questions are gated.
        if let block = accountBlock() {
            pendingConfirmations.cancel()
            let line = spokenTemplates.resolveForUserLocale(block.spokenTemplateKey)
            onAccountBlocked?(block)
            return CloudRouteResult(
                response: line.isEmpty ? .earcon(.error) : .spoken(line),
                outcome: .refused
            )
        }
        guard isConfigured() else {
            pendingConfirmations.cancel()
            // Same rule as the error path: a client-authored message is spoken
            // only in the user's own locale (spec ruling 2026-09-24).
            let comingSoon = spokenTemplates.resolveForUserLocale("general.cloud_coming_soon")
            return CloudRouteResult(
                response: comingSoon.isEmpty ? .earcon(.error) : .spoken(comingSoon),
                outcome: .refused
            )
        }

        // The conversation identity is prepared FIRST, before anything this turn can disturb.
        // A nil result means the origin is not live: this turn has no claim on any conversation,
        // so it is refused — and it must be refused before touching successor-owned state. The
        // supersede block below cancels the in-flight turn and claims `activeTurn`; running that
        // for a turn that is then refused would let a stale dispatch CANCEL a live successor and
        // leave the sink pointing at a token nobody will ever complete.
        let effectiveSelection = selection ?? conversationSelectionProvider()
        let conversation: CloudPreparedConversation
        do {
            guard let prepared = conversationManager.prepare(
                // The captured selection when the caller supplied one; the provider is the
                // fallback for callers that did not, which is the late-reading behaviour this
                // replaces.
                selection: effectiveSelection,
                origin: origin,
                // REQUEST ownership: a repeated callback for the SAME utterance reuses the
                // already-prepared wire identity instead of minting another request.
                utteranceId: utteranceId
            ) else {
                // The origin is not live: no turn will be built, so the reply cannot reach the
                // cloud coordinator. The pending flow is cancelled and nothing executes.
                pendingConfirmations.cancel()
                return CloudRouteResult(response: .silent, outcome: .refused)
            }
            conversation = prepared
            preparedObserver?(prepared)
        }

        // The client that opened early is the client this turn uses: a connection is only usable
        // by the transport that holds it, so creating a second client here would discard the
        // handshake the early open paid for and leave its socket orphaned.
        let client: CloudRouteClient
        // ONE CONNECTION, ONE TURN: the connection may only be consumed by the utterance it
        // belongs to. A turn that arrives while another utterance owns it takes a fresh client
        // instead of sending on a socket opened for a different command — and leaves that
        // connection for its own turn, or for the server to close.
        // ONE OWNER FOR THE UNCONSUMED CONNECTION: armed at
        // adoption, disarmed when the producer starts (the transport owns the connection from
        // there and reads `earlyConnection` off-main). Fires on EVERY sink exit in between —
        // stale or live — so neither a fenced turn nor a genuine failure leaks the socket.
        var connectionUnconsumed = false
        defer {
            if connectionUnconsumed {
                client.discardEarlyConnection(reason: "turn ended before its connection was consumed")
            }
        }
        if let earlyClient = earlyRouteClient, earlyRouteUtteranceId != nil, earlyRouteUtteranceId == utteranceId {
            client = earlyClient
            connectionUnconsumed = true
            // The connection now belongs to this turn. The tag and owner go with it, so a
            // predecessor settling later cannot claim or close what this turn is using.
            earlyRouteClient = nil
            earlyRouteTag = nil
            earlyRouteUtteranceId = nil
        } else {
            if earlyRouteClient != nil {
                FileLog.shared.addMessage(
                    "[CloudRoute] early connection not taken — owned by \(earlyRouteUtteranceId ?? "none"), "
                        + "not \(utteranceId ?? "-")"
                )
            }
            MainActor.assumeIsolated { clientCreationCountForTesting += 1 }
            client = clientFactory()
            // A plain client holds no early connection, so the janitor is a no-op for it; arm it
            // anyway so the flag's lifetime does not depend on which branch adopted.
            connectionUnconsumed = true
        }
        let routeContext = CloudRouteContext(from: context)

        // GRACE contract, acquisition at the ADMITTED dispatch: the window's expiry is held from
        // here — before any cloud/streamed audio — through done and the actual drain/stop.
        // Atomic transfer of ownership: the successor's hold is begun before the predecessor's is
        // released, so there is never a hold-free instant between turns in which the clock could
        // re-arm mid-flight.
        let admittedHoldOrigin = origin
        let admittedHold = onGracePlaybackHoldBegin?(admittedHoldOrigin)
        // THE HOLD THIS TURN IS RESPONSIBLE FOR. A begin can be refused — the window is not live for
        // this turn's captured generation — and then no transfer happens and the predecessor's token
        // stays current. This turn still supersedes that predecessor and retires its output, so it
        // INHERITS the hold: ownership must follow responsibility, or the live hold ends up with no
        // owner at all (the predecessor's releases are ownership-gated and its drain record is
        // overwritten by this turn's).
        let turnHold = admittedHold ?? heldPlaybackToken
        if let admittedHold {
            let predecessor = heldPlaybackToken
            heldPlaybackToken = admittedHold
            onGracePlaybackHoldEnd?(predecessor)
        }

        let turnToken = CloudTurnToken()
        // THE SETTLE — the ONE exit for every pre-commit fence refusal in this function
        // (design: a single owner for an undispatched turn). Silent, never user feedback.
        // Playback resumes ONLY when this turn owns the window (`activeTurn === turnToken`)
        // and, when a stop was awaited, that stop is confirmed; the S1–S3 sites pass
        // `owner: nil`, so they resume nothing — the predecessor restores its own pause. The
        // hold releases identity-gated in every case.
        func settle(owner: CloudTurnToken?, awaitedStopEpoch: Int?) -> CloudRouteResult {
            if let owner, activeTurn === owner,
               awaitedStopEpoch == nil || audioPlayer.confirmedStopEpoch() >= awaitedStopEpoch! {
                restoreTransientAudioState(owning: turnHold)
            }
            if let acquired = heldPlaybackToken, acquired === turnHold {
                heldPlaybackToken = nil
                onGracePlaybackHoldEnd?(acquired)
            }
            return CloudRouteResult(response: .silent, outcome: .refused)
        }

        // INTERRUPT THE OPEN PRIOR SOCKET (cloud-assistant.md → Interruption, spec c5fe3416).
        //
        // Barge-in means the user spoke over an answer. That is a DIFFERENT act from a local
        // supersede: it must tell the SERVER to stop generating and settle the turn as
        // `interrupted`, on the prior turn's still-open socket, before that turn's terminal. The
        // server ignores a post-terminal interrupt, so this is a one-shot send with no retry —
        // `claimInterruptEmission` makes "one shot" a property of the state rather than of caller
        // discipline, and a claim made after the terminal returns false.
        //
        // Ordering is load-bearing and deliberate: the claim + send happen before `cancel` below.
        // Cancelling first would retire the socket registration the frame needs (and could race
        // the server's own terminal), turning every barge-in into a lost interrupt.
        // THE EAGER PATH MAY HAVE ALREADY RUN (spec e38a790a / reviewer bea7a291). The service
        // calls `emitBargeIn` at input admission, AHEAD of its serial chain, because a barge-in
        // must reach the wire while the predecessor socket is still open — and the serial chain
        // otherwise delays this turn until that socket has closed. Here we only ADOPT that
        // emission; emitting a second time is impossible anyway (`claimInterruptEmission` is one
        // shot), but asking the state rather than re-claiming keeps the reason explicit.
        // A FOLLOW-UP SUBMISSION is not A NEW barge-IN. When this utterance is the retained
        // follow-up being submitted after its acknowledgement, the interruption already happened:
        // claiming another one would interrupt whatever is now live and hold this same utterance
        // AGAIN, which is how one utterance became two submissions (reviewer eaa8c06a, observed on
        // the wire as u-barge authenticating as its own turn and again as the follow-up).
        //
        // The binding tells us which turn this utterance interrupted. The submission is the
        // NORMAL dispatch of that utterance, so this turn proceeds as an ordinary turn carrying
        // no interruption of its own.
        let isRetainedFollowUpSubmission = interruptedRequestIdForUtterance(utteranceId) != nil
        var interruptedRequestIdForThisTurn: String? = nil
        // Named when an interruption was attempted against a predecessor that may already have been
        // admitted and could not be told. Distinct from `interruptedRequestIdForThisTurn` because the
        // two authorize opposite dispositions: one waits for an acknowledgement, the other submits
        // nothing at all. Reading the request id from this variable rather than from the held
        // follow-up is deliberate — the hold is already gone by the time the disposition is acted on.
        var interruptUndeliveredForRequestId: String? = nil
        // The predecessor's token, captured BEFORE the interrupt send (see the claim block).
        var interruptedPriorToken: CloudTurnToken? = nil
        // FIRST REPORT WINS, PARITY RULE: every utterance whose speech started no later than
        // the newest speech in flight when the interrupted turn rendered its error is a
        // straggler of that reported supersession - discarded silently, never submitted. The
        // window stays OPEN across discards (one speech can shed several utterances); the
        // first utterance of LATER speech closes it - that is a fresh question. A turn with no
        // epoch (no speech segment) submits.
        if !isRetainedFollowUpSubmission,
           let priorRequestId = activeResultSocket?.requestId,
           let armedStragglerEpoch = stragglerCaptureEpoch,
           onsetInterruptedRequestId == priorRequestId,
           let captureEpoch,
           interruptionState.errorAlreadyReported(forRequestId: priorRequestId) {
            if captureEpoch > armedStragglerEpoch {
                stragglerCaptureEpoch = nil
            } else {
                FileLog.shared.addMessage(
                    "[VoicePipeline] utterance \(utteranceId ?? "-") discarded silently - the "
                    + "interrupted turn \(priorRequestId) already reported its own error"
                )
                return CloudRouteResult(response: .silent, outcome: .refused)
            }
        }
        if !isRetainedFollowUpSubmission,
           let priorRequestId = activeResultSocket?.requestId,
           let priorOwner = activeResultSocketOwner,
           !priorOwner.isCancelled,
           // An ONSET barge-in already claimed this predecessor's emission (the claim slot is
           // taken, so this turn's own claim attempt would fail). The contract obligations are
           // NOT discharged: this turn must still run the hold/acknowledgement flow below —
           // skipping it dispatched the utterance as an ordinary turn over a turn the server
           // still holds. `interruptPriorTurn` detects the onset marker and awaits the real
           // send report instead of re-sending the frame.
           onsetInterruptedRequestId == priorRequestId
               || interruptionState.claimInterruptEmission(forRequestId: priorRequestId) {
            interruptedRequestIdForThisTurn = priorRequestId
            // CAPTURE BEFORE THE SEND, not after it. The send is async, so a terminal that lands
            // while it is in flight ends the predecessor's route and clears the sink's active
            // turn; reading `activeTurn` afterwards saw nil, skipped the acknowledgement wait,
            // and dispatched this turn as an ordinary one. The token outlives its turn and the
            // latch returns a resolution recorded while nobody waited, so this capture covers
            // every interleaving. It is `activeResultSocketOwner` — the token the guard above
            // just checked and the owner of the socket being interrupted — not `activeTurn`,
            // which is set earlier and equals that owner only by an unwritten invariant.
            interruptedPriorToken = priorOwner
            interruptionState.hold(
                request: request,
                utteranceId: utteranceId,
                origin: origin,
                latency: latency,
                forRequestId: priorRequestId
            )
        let interruptionResolution = await interruptPriorTurn(forRequestId: priorRequestId)
            // FENCE AT THE SEND'S RETURN: the onset or interrupt send
            // can span a wake. Before ANY branch below mutates shared state or returns user
            // feedback, the fence is rechecked — non-reverting, so a retired turn is refused
            // equally. The PREDECESSOR's interruption settles by its OWN identity, per the
            // send's result: abandoned → nothing; undelivered → suppress; delivered → suppress
            // the held follow-up NOW, and stop the predecessor's local output only if it still
            // owns playback (spec ruling: the server was told the user interrupted, and
            // the newer wake is itself an interruption).
            if let origin,
               admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
                switch interruptionResolution {
                case .abandoned:
                    break
                case .interruptSent(.undelivered), .interruptSent(.submitted):
                    interruptionState.suppressHeldFollowUp(forRequestId: priorRequestId)
                    if case .interruptSent(.submitted) = interruptionResolution,
                       playbackOwner === interruptedPriorToken {
                        // The DELIVERED interrupt told the server the user interrupted; stop the
                        // predecessor's output. The cleanup is HOLD-ONLY and identity-gated
                        // Releasing the hold CANNOT re-arm the current
                        // window (the hold's generation must be live to matter), and the
                        // transient audio state is NOT restored — this turn never touches the
                        // podcast pause the PREDECESSOR's window owns.
                        audioPlayer.cancel()
                        // IMMEDIATE identity-gated hold-only end: the
                        // hold ends HERE, never deferred — and the transient audio state is NOT
                        // restored: the podcast pause belongs to the PREDECESSOR's window, and
                        // this turn's cleanup must not reach across into it.
                        if let acquired = heldPlaybackToken, acquired === turnHold {
                            heldPlaybackToken = nil
                            onGracePlaybackHoldEnd?(acquired)
                        }
                        return CloudRouteResult(response: .silent, outcome: .refused)
                    }
                }
                FileLog.shared.addMessage(
                    "[CloudRoute] dispatch dropped at the interrupt send's return (origin superseded by a newer wake) — \(utteranceId ?? "-")"
                )
                return settle(owner: nil, awaitedStopEpoch: nil)
            }
            switch interruptionResolution {
            case .abandoned:
                // THE PREDECESSOR NEVER AUTHENTICATED. Nothing of it was submitted, so the server
                // is not generating an answer to talk over and holds no turn to settle. Its hold
                // is released and the input it would have retained is dropped on the way out, so
                // this utterance continues as an ORDINARY NEW TURN: it claims no interruption and
                // carries no interruption report, because there is no settled history to correct.
                interruptedRequestIdForThisTurn = nil
            case .interruptSent(.undelivered):
                // THE PREDECESSOR MAY HAVE BEEN ADMITTED and the interrupt could not reach it. The
                // hold is already released (nothing is coming to settle it), which suppresses
                // this utterance; the arm below ends the turn locally.
                interruptedRequestIdForThisTurn = nil
                interruptUndeliveredForRequestId = priorRequestId
            case .interruptSent(.submitted):
                break
            }
        }

        // THE INTERRUPTION DECIDED AGAINST WAITING, SO ONE THING HAPPENED, AND IT ENDS THE
        // TURN HERE rather than falling through into this utterance's own dispatch:
        //
        //  - `interruptedRequestIdForThisTurn` is nil because the interrupt was undelivered and the
        //    hold was released. No acknowledgement can arrive — there is no live registration to
        //    receive a terminal on — so the utterance must END LOCALLY: nothing of it may be
        //    submitted, because submitting it would assert a settlement that never happened.
        //
        // The abandonment arm does NOT land here: a turn that never authenticated has no settlement
        // to wait for and no history to correct, so it is submitted as an ordinary new turn.
        if let undeliveredPriorRequestId = interruptUndeliveredForRequestId {
            FileLog.shared.addMessage(
                "[VoicePipeline] interruption UNDELIVERABLE for turn \(undeliveredPriorRequestId) — "
                + "the predecessor may have been admitted and cannot be told; utterance \(utteranceId) "
                + "dropped, nothing submitted, local generic failure"
            )
            interruptionState.suppressHeldFollowUp(forRequestId: undeliveredPriorRequestId)
            // Whatever this turn already acquired is retired here: admission happens before the
            // interruption block, so the hold and playback ownership are already this turn's.
            restoreTransientAudioState(owning: turnHold)
            let lost = spokenTemplates.resolveForUserLocale("cloud_error_connection_lost")
            return CloudRouteResult(
                response: lost.isEmpty ? .earcon(.error) : .spoken(lost),
                outcome: .failed(code: "connection_lost")
            )
        }

        if interruptedRequestIdForThisTurn != nil, let priorToken = interruptedPriorToken {
            // KEEP THE INTERRUPTED TURN'S RECEIVE ALIVE UNTIL ITS TERMINAL (reviewer ff00457c
            // item 1), now that the interrupt has been SENT. The interrupt needs that turn's
            // terminal to resolve the hold, and the `cancel()` below would otherwise end its
            // receive loop through the owner-cancel path — skipping the very branch that records
            // the acknowledgement, so the acknowledgement would silently never happen.
            //
            // Two things are kept SEPARATE on purpose: playback quiescence (the stop requested
            // below) and the prior TRANSPORT's lifetime (this wait). Waiting for the terminal does
            // not reintroduce the audio overlap the quiescence wait exists to prevent.
            //
            // A turn that cannot answer must not wedge the successor: the wait is BOUNDED, and its
            // expiry is acted on — the hold is dropped, since no terminal is coming to resolve it,
            // and this turn proceeds as an ordinary new turn rather than pretending it settled.
            // STOP LOCAL OUTPUT IMMEDIATELY, BEFORE THE WAIT (reviewer eaa8c06a item 3).
            //
            // The contract's barge-in rule is "the client IMMEDIATELY stops local output and clears
            // buffered answer audio while retaining captured user input" (cloud-assistant.md →
            // Interruption). The stop used to live in the supersede block BELOW this wait, so the
            // answer kept playing for the whole acknowledgement wait — up to the full bound — which
            // is the exact overlap the rule exists to prevent. Stopping only the OUTPUT keeps the
            // receiver alive for the terminal this wait is waiting for; those are different
            // concerns and are now ordered accordingly.
            let bargeInStopEpoch = audioPlayer.cancel()

            let resolution = await priorToken.awaitAcknowledgement(
                timeout: interruptionAcknowledgementTimeout
            )
            switch resolution {
            case .acknowledged:
                // The only outcome that may submit. The follow-up was already released by the
                // terminal branch; this turn proceeds.
                break
            case .refused:
                FileLog.shared.addMessage(
                    "[VoicePipeline] interruption REFUSED for turn "
                    + "\(interruptedRequestIdForThisTurn ?? "nil") — retained utterance "
                    + "DISCARDED and suppressed; it must never be submitted"
                )
                // SUPPRESS, not merely release: a refusal is a server answer, and the contract
                // says never to treat it as settlement or submit the held utterance. This
                // utterance's turn is already queued, so releasing alone let it reach the wire.
                interruptionState.suppressHeldFollowUp(
                    forRequestId: interruptedRequestIdForThisTurn ?? ""
                )
                // Capture the interrupted id BEFORE clearing it: the discard response's
                // first-report-wins check keys on it.
                let refusedInterruptRequestId = interruptedRequestIdForThisTurn
                interruptedRequestIdForThisTurn = nil
                // END LOCALLY (reviewer c38ff4ba item 2). Clearing the id and falling through
                // made THIS turn continue into its own dispatch, authenticating the very
                // utterance the refusal discarded. A refusal is a server answer about the
                // interruption; it is not settlement and it authorizes nothing, so nothing may
                // be submitted for it — including this turn's own successor frame.
                _ = await audioPlayer.awaitActualStop(after: bargeInStopEpoch, timeout: 0.25)
                // This turn ENDS here, so the hold it took at admission must end with it — on the
                // CONFIRMED stop, never before: releasing while output still plays would re-arm the
                // window's allowance mid-flight. Returning without this left the window holding with
                // no expiry timer, so the grace period could not end on its own.
                releaseOwnHoldAfterStop(turnHold, stopEpoch: bargeInStopEpoch)
                // The held utterance is discarded here, and a discard is REPORTED, never silent: the
                // contract says "discard the retained next utterance and report local generic
                // failure" (cloud-assistant.md, Interruption) - the bare error earcon, like every
                // other local generic failure and like Android. A refusal is a server answer the
                // listener never otherwise hears about, so silence would read as a dead app.
                // UNLESS this turn itself was superseded while it waited: a newer wake fenced it
                // during the acknowledgement wait, and a stale turn drops SILENTLY - the error
                // earcon is exactly what a superseded turn must never play.
                return CloudRouteResult(
                    response: discardedFollowUpResponse(
                        utteranceId: utteranceId, origin: origin,
                        forInterrupt: refusedInterruptRequestId
                    ),
                    outcome: .refused
                )
            case .failed:
                // Timeout or an undelivered send: no acknowledgement can ever arrive, so this
                // must END locally. It must not be promoted to an ordinary turn — the user's
                // utterance was an interruption of a turn whose fate is now unknown, and
                // submitting it would assert a settlement that never happened.
                FileLog.shared.addMessage(
                    "[VoicePipeline] interruption NOT acknowledged for turn "
                    + "\(interruptedRequestIdForThisTurn ?? "nil") after "
                    + "\(interruptionAcknowledgementTimeout)s — held follow-up dropped, "
                    + "nothing submitted, local generic failure"
                )
                interruptionState.suppressHeldFollowUp(
                    forRequestId: interruptedRequestIdForThisTurn ?? ""
                )
                // Capture the interrupted id BEFORE clearing it: the discard response's
                // first-report-wins check keys on it, exactly like the refusal branch above.
                // Otherwise a non-canonical error terminal arriving after the expiry renders
                // its own template too - two failure sounds for one interrupt.
                let expiredInterruptRequestId = interruptedRequestIdForThisTurn
                interruptedRequestIdForThisTurn = nil
                _ = await audioPlayer.awaitActualStop(after: bargeInStopEpoch, timeout: 0.25)
                // This turn ENDS here, so the hold it took at admission must end with it — on the
                // CONFIRMED stop, never before: releasing while output still plays would re-arm the
                // window's allowance mid-flight. Returning without this left the window holding with
                // no expiry timer, so the grace period could not end on its own.
                releaseOwnHoldAfterStop(turnHold, stopEpoch: bargeInStopEpoch)
                // Same reporting duty on the expiry path: timeout or an undelivered send, the held
                // utterance is discarded and the listener hears the error earcon - not silence
                // (cloud-assistant.md, Interruption; matches Android). A turn a newer wake fenced
                // during the wait drops silently, as above.
                return CloudRouteResult(
                    response: discardedFollowUpResponse(
                        utteranceId: utteranceId, origin: origin,
                        forInterrupt: expiredInterruptRequestId
                    ),
                    outcome: .refused
                )
            }
        }

        // SUPERSESSION RECHECK AFTER THE ACKNOWLEDGEMENT WAIT — the wait above can span a
        // wake, and EVERYTHING below strikes shared state first: cancelling the active turn,
        // transferring ownership, pausing playback. A turn the wake fenced is stale work that
        // has not dispatched; it must not cancel a successor that dispatched during the wait.
        // The transport boundary below keeps covering wakes during the token lookup.
        if let origin,
           admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
            FileLog.shared.addMessage(
                "[CloudRoute] dispatch dropped after the acknowledgement wait (origin superseded by a newer wake) — \(utteranceId ?? "-")"
            )
            return settle(owner: nil, awaitedStopEpoch: nil)
        }
        // Supersede any in-flight turn (double wake / barge-in) before touching
        // shared per-turn state. Only a turn that will actually run supersedes.
        let playbackPredecessor = playbackOwner
        activeTurn?.cancel()
        // Transfer happens AT ADMISSION, before the quiescence wait: a turn that supersedes US
        // while we wait must observe itself as the owner (review 14f66b72).
        activeTurn = turnToken
        turnToken.acquiredHold = turnHold
        playbackOwner = turnToken
        // ATOMIC RETIRE + QUIESCENCE AT ADMISSION (reviews 9fc2603e / 14f66b72): the successor
        // retires the PLAYBACK predecessor's output HERE — before this turn can admit any audio
        // of its own — and WAITS for the confirmed stop before admitting, because `cancel` only
        // QUEUES a runner stop: frames admitted before the runner processes it would be shed by
        // the queued stop. The identity is captured at the transfer and associated with the
        // predecessor's token; the superseded turn's own cleanup awaits that captured identity.
        // Sequential turns (no playback predecessor, or nothing pending) retire nothing: an
        // extra stop request would only shift confirmed-stop identities under existing deferral
        // records.
        // THE INTERRUPTION POINT FOR SETTLED PLAYBACK (reviewer eaa8c06a item 4).
        //
        // If the predecessor settled with audio still outstanding, THIS successor stopping it is
        // the moment the user stopped hearing the answer — the fact the contract owes the server.
        // The predecessor could not know it at its own `done`, which is why the binding was
        // recorded there and the report is created here.
        if let playbackPredecessor, audioPlayer.hasOutstandingOutput,
           let interruptedPlayback = interruptionState.takeBufferedPlayback(
               ifOwnedBy: playbackPredecessor
           ) {
            interruptionState.recordPendingReport(
                CloudInterruptionState.PendingReport(
                    requestId: interruptedPlayback.requestId,
                    playbackPositionMs: interruptedPlayback.playbackPositionMs,
                    conversationId: interruptedPlayback.conversationId
                )
            )
            FileLog.shared.addMessage(
                "[VoicePipeline] buffered playback of turn \(interruptedPlayback.requestId) "
                + "interrupted by a successor — report queued for the next authentication frame"
            )
        }
        if let playbackPredecessor, audioPlayer.hasOutstandingOutput {
            // CLEANUP BEFORE THE FIRST AWAIT (review 05d27ddb): this turn already acquired its
            // token, playback ownership, and the admitted hold. A return from INSIDE this block
            // (timeout or superseded-while-waiting) bypasses the turn-wide defer below, so the
            // scoped defer here retires exactly what this turn acquired — never a strand.
            let retireEpoch = audioPlayer.cancel()
            // Identity lives ON the predecessor's token (review 4fc59e2c): a suspended turn
            // always finds its own identity, however many transfers happen meanwhile.
            playbackPredecessor.capturedRetireEpoch = retireEpoch
            var returnedEarly = true
            defer {
                // SUCCESS fall-through: B keeps what it acquired.
                if returnedEarly {
                    if activeTurn === turnToken { activeTurn = nil }
                    // Playback ownership reverts to the predecessor: this turn admitted
                    // nothing, so the next successor must gate on the SAME outstanding output
                    // this turn saw.
                    if playbackOwner === turnToken { playbackOwner = playbackPredecessor }
                    // HOLD RESPONSIBILITY (review 8eb9fb44): the predecessor's own hold was
                    // already ended at the atomic transfer, so THIS hold is the last live one.
                    // Ending it while the predecessor's stop is unconfirmed would leave the
                    // output with NO hold and re-arm the allowance mid-flight. If the stop is
                    // already confirmed, end it now; otherwise the release responsibility
                    // rides the stop confirmation (audioPlayerDidStop) — never a timer, never
                    // an allowance renewal.
                    if let acquired = heldPlaybackToken, acquired === admittedHold {
                        if audioPlayer.confirmedStopEpoch() >= retireEpoch {
                            heldPlaybackToken = nil
                            onGracePlaybackHoldEnd?(acquired)
                        } else {
                            pendingHoldRelease = (hold: acquired, epoch: retireEpoch)
                        }
                    }
                }
            }
            var quiesced = false
            for _ in 0..<8 {
                if await audioPlayer.awaitActualStop(after: retireEpoch, timeout: 0.25) {
                    quiesced = true
                    break
                }
                // Revalidate between bounds: a newer turn may have superseded US while we
                // waited; then THIS turn must not admit either.
                guard activeTurn === turnToken else { break }
            }
            guard activeTurn === turnToken, quiesced else {
                // Ownership-safe disposition: never admit over a predecessor that is not
                // confirmed quiescent, and never run as a superseded-while-waiting turn.
                // Reported like every other terminal: a turn that never reached audio is the case
                // the record exists for, so it must not be the one that goes unrecorded.
                return CloudRouteResult(response: .silent, outcome: .earlyClose)
            }
            // SUPERSESSION RECHECK AFTER PLAYBACK QUIESCENCE — a wake alone leaves
            // `activeTurn` unchanged, so the guard above passes a turn the wake fenced.
            // Everything from here on mutates shared state (cancelling the pending seek
            // correction, discarding a pending interruption report, publishing the result
            // binding), so the fence is rechecked BEFORE any of it. The rollback touches only
            // what this turn still owns: it passed the ownership guard, so it owns the pause
            // and the hold.
            if let origin,
               admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
                FileLog.shared.addMessage(
                    "[CloudRoute] dispatch dropped after the playback quiescence wait (origin superseded by a newer wake) — \(utteranceId ?? "-")"
                )
                return settle(owner: turnToken, awaitedStopEpoch: retireEpoch)
            }
            // Success: the scoped rollback above must not fire on fall-through — B keeps the
            // active ownership, playback ownership, and admitted hold through its stream
            // (review 4fc59e2c).
            returnedEarly = false
        }
        // THE SEND BOUNDARY LIVES IN THE TRANSPORT (voice-intents.md Executor step 1 +
        // cloud-assistant.md barge-in). The waits above — the predecessor's acknowledgement, the
        // playback quiescence — AND the token lookup that follows routeWithResultSocket can all
        // span a newer wake. Marking the dispatch HERE would preserve an unsent turn: the producer
        // task still awaits the token before it writes the authentication frame. So both the stale
        // recheck and the dispatch mark are ordered at the client's authentication-send boundary
        // (`onAuthenticationSend` below): after the token await, before the frame can leave. A turn
        // refused there has provably submitted nothing; a turn that passes is marked dispatched in
        // the same breath, so a later wake reaches it as barge-in.

        // THE MODE IS DECIDED HERE, at the send, from what this turn actually continues.
        //
        // Preparation happens at the top of this function, before the supersede block above waits
        // for a predecessor to quiesce: a conversation is only resumable once the server has
        // acknowledged ONE of its turns, and that frame may arrive while this turn waits. Preparing
        // the mode therefore decided on evidence that was stale by the time the turn went out. The
        // identity (request id, conversation id) is still the prepared one — a retry must reuse it
        // — but whether it is a `resume` is read now.
        let sentConversation = conversationManager.dialed(
            prepared: conversation,
            selection: effectiveSelection,
            origin: origin
        )
        let turn = CloudTurnEnvelope.make(
            capabilities: CloudClientCapabilities.advertised(rendersStructuredResults: rendersStructuredResults),
            routeHint: routeHintProvider(),
            conversation: sentConversation
        )
        // This turn's wire identity, used by the interruption state to bind an acknowledgement or a
        // refusal to the follow-up it resolves.
        let turnRequestId = turn.requestId
        // The conversation this turn carries, used to stamp an interruption report so the report
        // can be discarded if the user abandons that conversation.
        let turnConversationId = sentConversation.conversationId
        // Whether this turn ESTABLISHED the conversation rather than continuing one. A `resume`
        // names a handle that was already acknowledged, so admission evidence adds nothing there.
        let turnOpenedConversation = sentConversation.mode == CloudConversationManager.create
        // Every terminal exit finalizes this request's unresolved hold. Done/refusal already
        // resolve it; cancellation and truncated streams must discard it rather than strand B.
        defer {
            interruptionState.recordRefusal(
                forRequestId: turnRequestId,
                retainingReport: .init(
                    requestId: turnRequestId,
                    playbackPositionMs: nil,
                    conversationId: turnConversationId
                )
            )
            turnToken.markAcknowledgement(.failed)
        }

        // NOTHING is retained for replay. An earlier version kept the prepared request so a retry
        // could re-drive it, and that retention IS what made replay possible: a completed or
        // possibly-submitted request left on the books is exactly what a replay path would find.
        // With no producer able to establish that a frame was never submitted, the honest state is
        // to retain nothing, and there is no retry entry point left to consume one.
        //
        // The sink therefore has ONE path: prepare a turn, dispatch it, handle its events, report
        // its outcome. Nothing here implies a second attempt is possible.

        // Per-turn quote state is turn-scoped: without this reset a `stop_quote`
        // in a turn that issued no `play_quote` would seek to a previous turn's
        // captured position (task #12 PR review).
        preQuotePositionMs = nil
        // A correction belongs to the action that opened it, never across turns: a newer voice
        // turn supersedes any pending correction (timeline-alignment.md step 4). Without this,
        // the new turn's own pause/resume around its answer would leave the old session alive.
        cancelPendingSeekCorrection(reason: "superseded by a newer voice turn")
        // Action outcomes are INVOCATION-LOCAL to this turn: the aggregate fact
        // is built only from the actions this turn actually ran, and two
        // overlapping turns on one sink can never see each other's entries.
        var turnActionFacts: [SinkActionFact] = []

        // Hold the place for the turn: the server decides when the assistant
        // speaks, so the client does not pause on its own for a turn that may
        // not produce audio. The hold is only ours to release if it stopped
        // playback that was already running.
        //
        // A superseded turn leaves its hold in place (it returns without
        // restoring, deliberately: the winning turn does that). `isPlaying` is
        // therefore already false, and reading it here would lose the hold —
        // the user would be left paused for good. Inherit the outstanding hold
        // instead, so this turn releases it exactly once at its own end.
        if didAutoPause && wasPlayingBeforeHold {
            // Turn B started while A's hold was still in effect: B owns the
            // release now (A must not also resume — see the supersede tests).
            didAutoPause = true
        } else {
            wasPlayingBeforeHold = playbackSink.isPlaying
            if wasPlayingBeforeHold {
                _ = playbackSink.pause()
                didAutoPause = true
                // From here until the release, ANY host pause event is the user's: our own
                // pause already happened (and posts before this observer starts), so the
                // observer can only see pauses we did not cause.
                userPausedDuringAnswerHold = false
                hostPauseObserver.start { [weak self] in
                    self?.userPausedDuringAnswerHold = true
                }
            }
        }

        // The pending interruption report rides THIS turn's authentication frame
        // (cloud-assistant.md → Interruption, spec c5fe3416): taken once, so a turn attaches it a
        // single time. Taken here — at the turn's own wire construction — rather than earlier, so a
        // report cannot be consumed by a turn that never reaches the socket.
        // ABANDONMENT check first (`cloud-assistant.md` → Interruption: abandoning the
        // conversation discards the report). A report describes ONE conversation's settled
        // history; attaching it to a turn that opened or switched to a DIFFERENT conversation
        // would ask the server to correct turns it never settled. Detected here, at the wire
        // construction for this turn, using the conversation id this turn will actually carry.
        if let carriedConversationId = interruptionState.pendingReportConversationId,
           carriedConversationId != turnConversationId {
            interruptionState.discardPendingReport()
            FileLog.shared.addMessage(
                "[VoicePipeline] pending interruption report discarded — conversation changed "
                + "from \(carriedConversationId) to \(turnConversationId)"
            )
        }
        let pendingInterruptReport = interruptionState.takePendingReport()
        // READ ONCE, AT PREPARE, like the language: the turn carries the confirmation the app
        // held when it was built (`pending_confirmation`, cloud-assistant.md > Turn control
        // fields). A transport retry re-carries the same record; a confirmation that ended before
        // this turn prepared is not sent, and the server answers nothing about it.
        let turnPendingConfirmation = pendingConfirmations.current()?.wireValue
        let boundaryRefusal = BoundaryRefusalFlag()
        // The transport's COMMITMENT flag: set only when the authentication-send gate allowed
        // the frame. "Not committed" — not the error code — is what a fenced turn keys on (S7).
        let transportCommitted = BoundaryRefusalFlag()
        // The producer starts here: the transport owns the connection from this instant, so
        // the sink's janitor disarms — `earlyConnection` is read off-main once
        // the producer runs).
        connectionUnconsumed = false
        let routed = client.routeWithResultSocket(
            request: request,
            context: routeContext,
            turn: turn,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            uiLanguage: uiLanguageProvider(),
            pendingConfirmation: turnPendingConfirmation,
            pendingInterruptReport: pendingInterruptReport,
            // The send's own instant, reported by the transport once the authenticated frame is
            // out — NOT inferred from the first reply frame, which would fold the server's
            // admission into the client's share of the turn.
            onRequestSent: { sentAt in latency.context?.requestSentAt = sentAt },
            // Confirm the report only once it actually left: a failed connection or token fetch
            // must not destroy a correction the user still owes the server.
            onReportAttached: { [weak self] requestId in
                await MainActor.run { self?.interruptionState.confirmReportAttached(requestId: requestId) }
            },
            onAuthenticationSend: { [weak self] lifetime in
                guard let self else { return false }
                // ONE ORDERED TRANSITION, one main-actor hop: the stale recheck, the dispatch
                // mark, and the transport's commitment to send. Wakes are processed on the main
                // actor too, so nothing can land between the check and the mark; commitment
                // (`authSendInvoked`) is set INSIDE this block, only when the send is allowed,
                // so a socket whose authentication will be refused stays abandonment-eligible —
                // a barge-in never interrupts a turn that is about to be refused.
                return await MainActor.run {
                    if let origin,
                       self.admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
                        boundaryRefusal.mark()
                        // ONE SETTLER: the restore and hold release go
                        // through the same ownership-gated settler as every other pre-commit
                        // exit. Ownership is read while the tokens are still in place — settle
                        // restores only what THIS turn owns; a successor that took playback
                        // also took over the pause. The token clears run after.
                        _ = settle(owner: turnToken, awaitedStopEpoch: nil)
                        if self.activeTurn === turnToken { self.activeTurn = nil }
                        if self.playbackOwner === turnToken { self.playbackOwner = nil }
                        FileLog.shared.addMessage(
                            "[CloudRoute] dispatch dropped at the authentication boundary (origin superseded by a newer wake) — \(utteranceId ?? "-")"
                        )
                        return false
                    }
                    // THE COMMITMENT FIRST, THE MARK SECOND — same hop. A lifetime that was
                    // already abandoned (a barge-in won the boundary) must never have this turn
                    // marked dispatched: nothing will go out for it. Once commitment succeeds,
                    // the mark lands in the same breath, so a later wake reaches the turn as
                    // barge-in, never as a re-fence.
                    guard lifetime?.beginAuthenticationSend() ?? true else { return false }
                    transportCommitted.mark()
                    self.dispatchAdmissionBoundary?(utteranceId)
                    return true
                }
            }
        )
        // The turn's own result socket: sends bind to THIS registration, so a superseded turn's
        // late results can never ride a successor's socket.
        activeResultBinding = ResultSocketBinding(socket: routed.resultSocket, owner: turnToken, client: client)

        // The consumer takes ownership of the turn socket here: the bounded never-consumed
        // cleanup no longer applies, however long this turn's awaited effect/result takes.
        routed.resultSocket.claimConsumerOwnership()
        // Cancellation cleanup is bound to the task that owns consumer execution, not to
        // AsyncStream termination (which never fires on task cancellation). A cancellation
        // handler installed on the OWNING task fires `onCancel` synchronously at cancel time —
        // the only legal observation of another task's cancellation — marks the flag, and retires
        // the ORIGINAL registration immediately. The journal is deliberately untouched: a
        // claimed-but-unfinished operation stays `.in_progress` on disk, so a restart
        // reconstructs `unknown` — never a fabricated `cancelled`.
        let ownerCancelledFlag = OwnerCancelFlag()
        // Nonisolated local copy for the cancellation handler: the handler runs on the owning
        // task and cannot touch main-actor state. The socket object itself is Sendable and its
        // close is idempotent and identity-bound, so this copy retires exactly THIS turn's
        // registration and nothing else.
        let turnSocket = routed.resultSocket
        currentOwnerCancelFlag = ownerCancelledFlag

        // ONE turn-wide cleanup covering every exit — normal end, break, early return, error,
        // token cancellation: retire the registration idempotently. Never per-action: a second
        // action, audio, and done must all keep riding the same live socket. Prompt retirement on
        // OWNER cancellation is not delivered by a poller here — it is performed synchronously by
        // the owning task's cancellation handler below (the only legal observation of another
        // task's cancellation), so no unstructured polling task exists to mask it.
        defer {
            routed.resultSocket.finishTurn()
            // Identity-guarded: a successor that already published ITS cancel flag is never
            // cleared by this turn's exit.
            if currentOwnerCancelFlag === ownerCancelledFlag {
                currentOwnerCancelFlag = nil
            }
            // A finished turn's socket must not stay named as the turn to interrupt: a barge-in
            // reads the socket to learn WHICH turn it is interrupting, and a retired registration
            // can neither deliver the interrupt nor acknowledge it. Identity-guarded, so a
            // successor that already published its own socket is never cleared.
            if activeResultBinding?.socket === routed.resultSocket {
                activeResultBinding = nil
            }
            // A turn that ENDS (any exit) leaves no predecessor behind: the retire-at-admission
            // must fire only when a successor actually SUPERSEDES a still-running turn, never
            // for a sequential turn that starts after the previous one fully returned.
            if activeTurn === turnToken {
                activeTurn = nil
            }
        }
        // Loop-exit immediate check: `onCancel` fires synchronously at cancel time and marks the
        // flag; when the suspended loop returns here after cancellation, retire the ORIGINAL
        // registration NOW — before any release-dependent held work can reach its effect check.
        if ownerCancelledFlag.isSet || Task.isCancelled {
            activeResultSocket?.finishTurn()
        }
        // A previous turn's record still held for its first audible instant is written now, as
        // it stands: this turn is about to own the player, which clears that mark.
        writeHeldLatencyRecord(firstAudible: nil)
        // The turn's client-side latency record: created when the request goes out and emitted
        // ONCE at the terminal, whether or not audio was ever heard.
        let latencyRecord = CloudTurnLatencyRecord(
            requestId: turnRequestId,
            endOfSpeech: latency.context?.endOfSpeech,
            endpointDecision: latency.context?.endpointDecisionAt,
            followUpHeld: latency.context?.followUpHeld ?? false
        )
        // Local names the closure and the loop below share. Swift forbids a local function that
        // captures a local declared before it, so the state lives in an explicit box.
        let audioCountersAtStart = audioPlayer.audioCountersSnapshot
        let latencyState = TurnLatencyState(record: latencyRecord, emitted: false, audioCounters: audioCountersAtStart)
        // The player-failure stamp lives on the SINK (the delegate callback runs on the main
        // queue, outside this scope). Bound NOW, not at `done`: a streamed answer exhausts
        // the start budget about 1.25 s after its first frames, while the stream is still
        // running — the callback then arrives before any record is held, and the failure
        // must already be on the record the terminal will emit.
        latencyPlaybackFailureStamp = { dropped in
            latencyState.record.playbackFailed = true
            latencyState.record.droppedFrames = dropped
        }
        let snapshotAudioCounters: () -> Void = {
            latencyState.audioCountersAtLastTouch = self.audioPlayer.audioCountersSnapshot
        }
        // Snapshot the audible instant WHILE audio is still playing. Teardown clears the player's
        // mark, so a terminal that cancels before emitting would otherwise lose it.
        let noteAudioStillPlaying: () -> Void = {
            snapshotAudioCounters()
            guard latencyState.firstAudible == nil else { return }
            latencyState.firstAudible = self.audioPlayer.firstAudibleHostSeconds
        }
        let emitLatencyRecord: (String) -> Void = { outcome in
            guard !latencyState.emitted else { return }
            latencyState.emitted = true
            // This turn's record has settled: a late player-failure callback must not stamp
            // the NEXT turn's record.
            self.latencyPlaybackFailureStamp = nil
            // The send instant is read at the TERMINAL, from the sink's own record, because the
            // transport reports it asynchronously: binding it earlier would sometimes report the
            // reply's arrival instead.
            self.emitTurnLatencyRecord(
                latencyState.record,
                requestSent: latency.context?.requestSentAt,
                outcome: outcome,
                firstAudible: latencyState.firstAudible ?? self.audioPlayer.firstAudibleHostSeconds,
                audioCountersAtStart: audioCountersAtStart,
                audioCountersAtEnd: latencyState.audioCountersAtLastTouch
            )
        }
        var turnResult: CloudRouteOutcome?
        var turnResponse: VoiceResponse = .silent
        // The app-owned confirmation this turn carried, and what the server resolved it to.
        // `pendingResolutionSeen` makes a second `pending_resolution` in one turn a refusal:
        // the contract sends at most one, and a duplicate must never execute twice.
        var pendingResolutionSeen = false
        var pendingResolutionFeedback: VoiceResponse?
        // The read-back a confirmed-required operation earns: the turn speaks it as its own
        // outcome instead of staying silent (voice-intents.md > feedback).
        var pendingConfirmationFeedback: VoiceResponse?
        var carriedPendingConfirmationId: String? = turnPendingConfirmation?.pendingId
        // A resolution that MATCHED the carried record settled it; any other resolution (a
        // stale pending_id) leaves it for the end-of-turn cancel below.
        var carriedResolved = false
        // The pending confirmation THIS turn began (`feedback.send`). It is live only if its
        // read-back is this turn's own spoken outcome: the terminal has to reach
        // `done`/`completed` and speak it. Any other exit — an `error` terminal, an interrupted
        // `done`, an early close, an owner cancel, a boundary refusal — drops the read-back, so
        // the listener never heard the question and the record must not survive to be confirmed
        // unheard.
        var begunPendingConfirmationId: String?
        var deliveredBegunReadback = false
        var receivedAudio = false
        defer {
            if !deliveredBegunReadback, let begun = begunPendingConfirmationId {
                pendingConfirmations.cancelIfMatching(begun)
            }
        }
        await withTaskCancellationHandler {
            turnLoop: for await event in routed.stream {
                // Snapshot the audible instant at every event: the terminals below cancel the
                // player, which clears its mark, before they write the record.
                noteAudioStillPlaying()
                // Superseded mid-stream: stop consuming so this turn cannot execute
                // late actions or overwrite the new turn's state. The stream's own
                // termination closes the transport. (`break turnLoop` — a bare
                // `break` inside the switch would only leave the switch.)
                // OWNER-CANCELLATION gate before any admission: connected/audioFrame/action/done/
                // error and their result sends all refuse buffered work once the owning Task is
                // cancelled — not only action/done. Post-loop classification returns earlyClose.
                if ownerCancelledFlag.isSet || Task.isCancelled || turnToken.isCancelled { break turnLoop }
                switch event {
                case let .connected(codec):
                    // The server names the codec for this turn's binary frames;
                    // the player decodes at that rate rather than the hardware's.
                    audioPlayer.setNegotiatedCodec(codec)
                    // A NEW TURN for the audio player too: its failed-start budget and any
                    // terminal failure left by an earlier turn must not shadow this one.
                    audioPlayer.beginTurn()
                    // THE CONVERSATION BECAME REAL. `connected` is sent only after admission, so
                    // this frame — not the send that preceded it — is the client's only evidence
                    // that the server holds the conversation this turn named. Recorded where the
                    // frame arrives: a create the server refused is never made the window's
                    // conversation, and the next utterance opens a fresh one instead of resuming
                    // a thread that never existed.
                    // The STAMP follows the same rule. It lives on the interruption state and
                    // decides whether a pending report is abandoned as belonging to a different
                    // conversation; stamping it at send time told the next turn its conversation
                    // had changed and threw the report away.
                    lastAdmittedConversationId = turnConversationId
                    conversationManager.acknowledge(conversationId: turnConversationId)
                case let .audioFrame(frame):
                    // Owner cancellation gates buffered audio admission too: a frame drained
                    // after cancel must not reach the player.
                    if ownerCancelledFlag.isSet || Task.isCancelled { break turnLoop }
                    // SAME RULE FOR OUTPUT AS FOR EFFECTS. The contract has the interrupted turn
                    // clear buffered answer audio; a frame drained after the interrupt was sent
                    // would `enqueue` and re-arm playback, so audio the user already took back
                    // briefly resumes. Closed effects therefore stop DELIVERY too: once the
                    // interrupt is out, nothing of this turn reaches the user except its
                    // terminal, which is what releases the successor.
                    //
                    // `continue`, NOT `break`. A late `.audioFrame` is the NORMAL case: right
                    // after the interrupt the server is still flushing audio it had already
                    // produced. Breaking here would stop this turn reading the terminal that
                    // releases the successor's held follow-up, so the successor would never get
                    // its acknowledgement and the turn would end as earlyClose as if the
                    // connection had failed. The frame is dropped and the loop keeps draining.
                    if turnToken.effectsClosed { continue }
                    audioPlayer.enqueue(frame)
                    receivedAudio = true
                    noteAudioStillPlaying()
                case let .action(tool, action, params, operationId, capabilityVersion):
                    // BUFFERED admission check: an event drained from the buffer after the owner
                    // was cancelled must not admit any later effect or a completed result. The
                    // handler's mark (or Task.isCancelled) stops consumption here; the turn is
                    // classified earlyClose below, never `completed`.
                    //
                    // `effectsClosed` covers the window the owner-cancel mark cannot: a successor
                    // has SENT its interrupt but has not cancelled this turn yet (it is waiting on
                    // this turn's terminal, which is why the receive is still alive). The
                    // contract forbids a late frame of an interrupted turn from taking effect, so
                    // an action drained here is refused rather than executed.
                    if ownerCancelledFlag.isSet || Task.isCancelled { break turnLoop }
                    if turnToken.effectsClosed {
                        // REFUSE the effect and KEEP CONSUMING. Breaking here would end this
                        // turn's receive before its own terminal arrives — and that terminal is
                        // exactly what the interrupting successor is parked on, so the successor
                        // would never be released.
                        FileLog.shared.addMessage(
                            "[VoicePipeline] late action of interrupted turn \(turnRequestId) "
                            + "rejected: the interrupt was already sent"
                        )
                        continue
                    }
                    if tool == "feedback" {
                        // An app-confirmed operation: never executed on arrival. It plays the
                        // CONFIRM_REQUIRED earcon, begins the pending confirmation for the EXACT
                        // operation and its arguments, and speaks the app's own read-back.
                        let begun = await beginFeedbackConfirmation(
                            action: action, params: params, sourceLanguage: sourceLanguage,
                            operationId: operationId, capabilityVersion: capabilityVersion
                        )
                        if let begun {
                            begunPendingConfirmationId = begun.pendingId
                            pendingConfirmationFeedback = .combined(
                                earcon: .confirmRequired,
                                spoken: SpokenLine(
                                    text: begun.question,
                                    language: begun.languageTag,
                                    pendingId: begun.pendingId
                                )
                            )
                        }
                        turnActionFacts.append(SinkActionFact(state: begun == nil ? "not_run" : "completed", reason: begun == nil ? "precondition_failed" : nil))
                    } else {
                        turnActionFacts.append(await executeAction(
                            tool: tool, action: action, params: params,
                            operationId: operationId, capabilityVersion: capabilityVersion
                        ))
                    }
                case let .pendingResolution(pendingId, outcome):
                    // THE SERVER'S ANSWER TO THIS TURN'S `pending_confirmation`
                    // (cloud-assistant.md > Confirmation and clarification ownership). It
                    // authorizes nothing by itself: `confirm` executes only when its pending_id
                    // matches the app's own live record, and every other outcome cancels the flow
                    // without executing anything. A late frame of an interrupted turn must not
                    // execute either — the interrupt took that turn back.
                    if ownerCancelledFlag.isSet || Task.isCancelled { break turnLoop }
                    if turnToken.effectsClosed { continue }
                    if pendingResolutionSeen {
                        // at most once per turn: a duplicate never executes a second time
                        FileLog.shared.addMessage(
                            "[VoicePipeline] duplicate pending_resolution refused (turn \(turnRequestId))"
                        )
                        continue
                    }
                    pendingResolutionSeen = true
                    switch outcome {
                    case .confirm:
                        // BOUND TO THE EXACT RECORD: a confirm naming another (stale) pending_id
                        // executes nothing and leaves the live one alone.
                        if let confirmed = pendingConfirmations.takeMatching(pendingId) {
                            if pendingId == carriedPendingConfirmationId { carriedResolved = true }
                            pendingResolutionFeedback = await executeConfirmedOperation(confirmed)
                        } else {
                            FileLog.shared.addMessage(
                                "[VoicePipeline] pending_resolution confirm ignored: no live pending record for this id"
                            )
                        }
                    case .deny, .cancel:
                        // Cancelled without executing; the server adds no speech for deny/cancel,
                        // so the app speaks nothing.
                        if pendingConfirmations.cancelIfMatching(pendingId) != nil,
                           pendingId == carriedPendingConfirmationId {
                            carriedResolved = true
                        }
                    case .newCommand:
                        // Cancel the pending flow without executing it, then handle the rest of
                        // the turn as an ordinary request (the turn's own audio and result line).
                        if pendingConfirmations.cancelIfMatching(pendingId) != nil,
                           pendingId == carriedPendingConfirmationId {
                            carriedResolved = true
                        }
                    }
                // .token is no longer accumulated — cloud answers are played as
                // audio, not text (spec: "cloud answers are played, not spoken").
                case .token:
                    break
                case let .result(result):
                    // Structured results are rendered as they arrive; the turn still
                    // completes on `done` with the same restore/analytics behavior.
                    //
                    // OUTPUT, like audio: a result drained after this turn's interrupt was sent
                    // must not be presented, or the user sees content from a question they took
                    // back. `continue` rather than `break`: a result owes nothing downstream and
                    // the terminal still has to arrive to release the successor.
                    if turnToken.effectsClosed { continue }
                    presentDiscoveryResults(DiscoveryResultsViewModel(result: result))
                case let .done(usage, outcome):
                    // Buffered-`done` admission check: a cancelled owner must not report a
                    // completed result for an event drained after cancellation (mirrors the
                    // action guard above; earlyClose classification follows below).
                    // THE terminal landed — signal before any cancellation guard below. A
                    // successor that interrupted this turn is parked on this latch, and the whole
                    // point of the latch is that the terminal ARRIVED; whether this turn then
                    // reports completion is a separate question it answers for itself.
                    //
                    // `.acknowledged`, not `.refused`: a `done` is the acknowledgement even when it
                    // carries `outcome: completed`, which the contract is explicit about
                    // ("do not wait for a second terminal or reopen the closed socket").
                    turnToken.markAcknowledgement(.acknowledged)
                    if ownerCancelledFlag.isSet || Task.isCancelled { break turnLoop }
                    guard !turnToken.isCancelled else { break turnLoop }
                    // INTERRUPTION, ACKNOWLEDGEMENT-FIRST ORDERING (cloud-assistant.md →
                    // Interruption, spec c5fe3416): this `done` — even with `outcome: completed` —
                    // IS the acknowledgement the retained follow-up was waiting for. The contract
                    // forbids waiting for a second terminal or reopening the socket, so this is
                    // settled here: record the pending report for the NEXT turn, and release the
                    // held follow-up for submission on its own new socket. Both are idempotent;
                    // the release returns non-nil exactly once, so two terminals cannot submit it
                    // twice.
                    recordInterruptionAcknowledgement(
                        requestId: turnRequestId,
                        conversationId: turnConversationId
                    )
                    // INTERRUPTED `done` (`cloud-assistant.md` → event table and Interruption):
                    // "discard output and release this turn's audio ownership without draining".
                    // The user took this answer back, so playing its buffered tail out to the end
                    // is exactly what must not happen. Shed it here — a cancel, not a finish — and
                    // wait for the ACTUAL stop before releasing the window, on the same identity
                    // rules as every other terminal. The turn is not a completion either.
                    if outcome == .interrupted {
                        // The user took the answer back: a pending confirmation this turn carried
                        // that the server never resolved is cancelled with it (and the read-back
                        // was interrupted at its source).
                        if let carried = carriedPendingConfirmationId, !carriedResolved {
                            pendingConfirmations.cancelIfMatching(carried)
                        }
                        analytics?.recordCloudAssistantTurn(
                            outcome: "interrupted",
                            inputTokens: usage.inputTokens,
                            outputTokens: usage.outputTokens
                        )
                        // Counters BEFORE the stop wait: the stop itself is this turn's clear, and
                        // a successor admitted during the wait would add its own. The audible
                        // instant is already captured by the loop-top snapshot on every event.
                        let stopEpoch = audioPlayer.cancel()
                        snapshotAudioCounters()
                        if await audioPlayer.awaitActualStop(after: stopEpoch) {
                            // Revalidate after the suspension: a successor may own the window now.
                            if activeTurn == nil || activeTurn === turnToken {
                                restoreTransientAudioState(owning: turnHold)
                            }
                        } else {
                            let stillOwner = activeTurn == nil || activeTurn === turnToken
                            if stillOwner && restoreHeldForPlayerDrain == nil {
                                restoreHeldForPlayerDrain = (owner: turnToken, drainEpoch: stopEpoch)
                            }
                        }
                        // "Measure every turn" (`cloud-assistant.md` → Conversational latency): an
                        // interrupted turn sent a request and may have been heard, so it contributes
                        // its line like any other terminal. A missing line is indistinguishable from
                        // a turn that never ran.
                        emitLatencyRecord("interrupted")
                        turnResult = .earlyClose
                        turnResponse = .silent
                        break turnLoop
                    }
                    // Audio received but not yet audible: hold the record for the mark (see
                    // `heldLatencyRecord`). Anything else - no audio, or already marked - is final now.
                    noteAudioStillPlaying()
                    if receivedAudio, latencyState.firstAudible == nil, audioPlayer.hasOutstandingOutput {
                        heldLatencyRecord = { mark in
                            if latencyState.firstAudible == nil { latencyState.firstAudible = mark }
                            emitLatencyRecord("done")
                        }
                    } else {
                        emitLatencyRecord("done")
                    }
                    analytics?.recordCloudAssistantTurn(
                        outcome: "done",
                        inputTokens: usage.inputTokens,
                        outputTokens: usage.outputTokens
                    )
                    // Restore playback only once the answer has stopped coming out
                    // of the speaker: `done` means the server has finished sending,
                    // not that the client has finished playing, so restoring here
                    // would resume the episode under the answer's tail. With nothing
                    // left to play the drain is a no-op and the restore is immediate.
                    // The Swift queue can already be empty while the node still has scheduled audio.
                    let needsDeferral = audioPlayer.hasOutstandingOutput
                    // A coalesced request has no notification of its own. Bind the hold to the
                    // stop owner captured atomically with this request, not its superseded epoch.
                    let scheduledDrain = audioPlayer.finishWithStopBinding()
                    if heldLatencyRecord != nil { heldLatencyDrainEpoch = scheduledDrain.stopEpoch }
                    if needsDeferral {
                        restoreHeldForPlayerDrain = (owner: turnToken, drainEpoch: scheduledDrain.stopEpoch)
                        // The hold was acquired at this turn's admitted dispatch; it RETAINS
                        // through done into the actual drain and releases at the real stop.
                    } else {
                        restoreTransientAudioState(owning: turnHold)
                    }
                    // BUFFERED playback after `done` (`cloud-assistant.md` → Interruption:
                    // "Buffered audio may still play after `done` closes the socket. Report that
                    // interruption in the next turn's authentication frame instead"). The socket
                    // is closed but the user is still HEARING the answer, so the fact that only
                    // part of it was heard is still owed to the server — and there is no
                    // interruption left to report it, because the turn already settled.
                    //
                    // Recorded here, at the terminal, because this is the only point that knows
                    // both that the turn settled and that audio remains: `needsDeferral` is that
                    // measurement. A report that named a turn whose audio had already drained
                    // would tell the server the user heard less than they did.
                    if needsDeferral {
                        // BIND THE REPORT'S PRODUCER TO THIS TURN (reviewer eaa8c06a item 4).
                        //
                        // The report is owed when the user stops hearing THIS turn's audio short
                        // of its end. That cannot be known at `done`: `done` only says the server
                        // finished sending and audio remains, not whether the user ever
                        // interrupts the remainder. Recording the report HERE claimed an
                        // interruption that may never happen, and gating on
                        // `interruptedRequestIdForThisTurn` skipped the case entirely — an
                        // ordinary turn that settled with buffered audio had no id, so no report
                        // producer existed at all when a later turn DID interrupt its playback.
                        //
                        // So bind the OWNERSHIP now and create the report at the interruption,
                        // where the fact is actually established.
                        interruptionState.recordBufferedPlaybackOwner(
                            CloudInterruptionState.BufferedPlayback(
                                requestId: turnRequestId,
                                playbackPositionMs: nil,
                                conversationId: turnConversationId,
                                owner: turnToken
                            )
                        )
                        // The turn that interrupted it, if any, is still owed a report immediately:
                        // its interruption was already acknowledged at the socket.
                        if let interrupted = interruptedRequestIdForThisTurn {
                            interruptionState.recordPendingReport(
                                CloudInterruptionState.PendingReport(
                                    requestId: interrupted,
                                    playbackPositionMs: nil,
                                    conversationId: turnConversationId
                                )
                            )
                        }
                    }
                    turnResult = .completed
                    // A `pending_resolution` this turn carried decides what the app says itself:
                    // the result line on `confirm`, silence on deny/cancel, and the ordinary
                    // outcome on new_command. A confirmation the app just BEGAN: the
                    // CONFIRM_REQUIRED earcon + read-back (voice-intents.md > feedback).
                    if let pendingResolutionFeedback {
                        turnResponse = pendingResolutionFeedback
                        // A pending the app began THIS turn (the same turn cannot also resolve
                        // it) is not affected by its own resolution feedback. A carried pending
                        // whose resolution was `confirm` executed into the result line above.
                    } else if let pendingConfirmationFeedback {
                        turnResponse = pendingConfirmationFeedback
                        deliveredBegunReadback = true
                    } else {
                        turnResponse = .silent
                    }
                    break turnLoop
                case .admittedOnRetry:
                    // THE SERVER HOLDS THIS CONVERSATION even though this turn's answer went to a
                    // dead socket (`cloud-assistant.md` → conversation mode). Admission is a fact
                    // about the server, not about the socket that carried the reply, so the handle
                    // becomes resumable here exactly as it does on `connected`. Without this the
                    // next follow-up opened a fresh conversation and the user's thread restarted.
                    //
                    // The turn's OWN outcome is untouched: the loss is still reported below, because
                    // the answer really was lost. Only a create can be admitted this way — a resume
                    // was already acknowledged, and the transport only emits this for a frame this
                    // client itself re-sent.
                    if turnOpenedConversation {
                        lastAdmittedConversationId = turnConversationId
                        conversationManager.acknowledge(conversationId: turnConversationId)
                    }
                case let .error(_, code, _):
                    // AN ENDED CONVERSATION IS NOT A BROKEN ONE: the server no longer holds this
                    // id, so every later resume of it is refused the same way. Leave it here, at
                    // the code that says so, and the next request opens a new conversation. No
                    // other failure code may do this — a transport failure says nothing about the
                    // server's conversation, and dropping the handle there would abandon a
                    // conversation that is still alive.
                    //
                    // SCOPED TO THE ID THIS TURN SENT: a delayed turn of an earlier window can be
                    // told its conversation ended after a newer window has opened its own.
                    // Releasing everything here would drop the conversation the user is actually
                    // in, and their next follow-up would silently start over.
                    if code == "conversation_expired" {
                        conversationManager.forget(conversationId: turnConversationId)
                    }
                    // FIRST REPORT WINS bookkeeping BEFORE the acknowledgement settles: the
                    // successor's discard wakes on the mark below, so the report must already be
                    // visible to it, or the discard would render a second failure.
                    let wasEverHeld = interruptionState.wasEverHeldByASuccessor(
                        forRequestId: turnRequestId
                    )
                    // THE REMOTE MESSAGE IS NEVER SPOKEN (cloud-assistant.md, spec 961fab07): the
                    // wire `message` is bounded OPERATOR DIAGNOSTICS — "never spoken or used to
                    // select client feedback". So `message` is deliberately NOT read here. What the
                    // user hears is resolved LOCALLY from the stable code: every code maps to its
                    // own `cloud_error_<code>` template in the user's own locale. A code with no
                    // template in that locale (a Required code whose translation is missing is a
                    // client GAP, not permission to substitute generic feedback) falls back to the
                    // error earcon — never to English prose, and never to the remote text. The gap
                    // is RECORDED below: calling it observable without a log line made the claim
                    // false, since nothing distinguished a missing translation from a code that
                    // was never meant to speak. `limit_exceeded` (spec 27ced9b) is Required and
                    // names Auris and its daily allowance; it is one of these templates, not a
                    // special case.
                    let spokenTemplatesResolved = spokenTemplates.resolveForUserLocale(
                        "cloud_error_\(code)"
                    )
                    // FIRST REPORT WINS: a failure already reported for this interrupt (a
                    // refusal whose discard rendered first) renders nothing here.
                    let alreadyReported = interruptionState.errorAlreadyReported(
                        forRequestId: turnRequestId
                    )
                    // THE TWO CANONICAL FAILURES (cloud-assistant.md): an `internal_error`
                    // terminal with a successor-held follow-up renders NOTHING - the successor's
                    // discard of the held utterance is the one report (it marks the interrupt
                    // when it renders). ANY OTHER error terminal renders as that code requires
                    // even when a successor holds: its code-specific line is the informative
                    // failure, and the successor's discard then stays silent, having found the
                    // failure already reported.
                    // Codes whose report, when a successor holds, is the successor's DISCARD
                    // (not this turn's): `internal_error` is one of the two canonical failures -
                    // the discard's generic failure is the report - `connection_lost` is
                    // client-authored transport loss and predates this rule, and a REFUSAL
                    // (`invalid_request` for the interrupt) reports through the discard's earcon
                    // too: the retained utterance is discarded and the local generic failure is
                    // the one report (cloud-assistant.md, Interruption).
                    let heldSilence = wasEverHeld
                        && (code == "internal_error" || code == "connection_lost"
                            || code == "invalid_request")
                    if !alreadyReported && !heldSilence {
                        interruptionState.markErrorReported(forRequestId: turnRequestId)
                        // The speech that triggered the onset is still in progress (no utterance
                        // held): it completes AFTER this report, and it belongs to this
                        // supersession, not to a fresh question.
                        if !wasEverHeld,
                           onsetInterruptedRequestId == turnRequestId,
                           let armedEpoch = speechEpochOfSpeechInFlight?() {
                            stragglerCaptureEpoch = armedEpoch
                        }
                    }
                    // ANY ERROR TERMINAL drops the pending interruption report: an error terminal
                    // tells the client nothing about whether the interrupted exchange was stored,
                    // so the report would have nothing to correct.
                    if interruptionState.hasPendingReport {
                        interruptionState.discardPendingReport()
                        FileLog.shared.addMessage(
                            "[VoicePipeline] pending interruption report dropped - turn "
                            + "\(turnRequestId) ended with error code \(code)"
                        )
                    }
                    // INTERRUPTION, REFUSAL-FIRST ORDERING (cloud-assistant.md → Interruption,
                    // spec c5fe3416): a refusal before any terminal acknowledgement DISCARDS the
                    // retained follow-up and retains the pending interruption report for a later
                    // explicit user request. Never treat refusal as settlement, and never submit
                    // the held utterance — so this is the one path that drops it. A refusal IS
                    // `invalid_request` for the interrupt; any other error terminal is NOT a
                    // refusal and retains nothing - an error terminal says nothing about whether
                    // the exchange was stored, so the report was already dropped above and has
                    // nothing to correct. This runs BEFORE the acknowledgement settles, so a
                    // successor waking on the refusal finds the retained report in place.
                    // Only a GENUINE refusal retains a report for a later explicit user request
                    // (cloud-assistant.md, Interruption): `invalid_request` for the interrupt. Every other code -
                    // including a lost transport - drops the pending report above and retains
                    // nothing, because the client cannot tell whether the exchange was stored.
                    recordInterruptionRefusal(
                        requestId: turnRequestId,
                        interruptedRequestId: interruptedRequestIdForThisTurn,
                        code: code,
                        retainingReport: code == "invalid_request"
                    )
                    // A terminal — refused or failed — settles the latch too: a waiter must not be
                    // left parked because the answer was an error rather than a `done`. It settles
                    // as `.refused`, so a successor DISCARDS the held follow-up instead of
                    // submitting an utterance the server never acknowledged (reviewer eaa8c06a).
                    turnToken.markAcknowledgement(.refused)
                    // A cancelled owner (cloud-token supersession OR the caller's own
                    // Task.cancel) classifies as an incomplete turn via the owner-cancel path
                    // below — never as a connection failure it did not observe.
                    guard !turnToken.isCancelled && !Task.isCancelled else { break turnLoop }
                    // A WAKE FENCED THIS TURN AND ITS CREDENTIAL RESOLVED TO NOTHING: the
                    // transport reports `unauthorized` BEFORE the authentication-send gate can
                    // run, so the fence is applied HERE. A stale turn drops SILENTLY — the
                    // error earcon is exactly what a superseded turn must never play. A LIVE
                    // turn keeps the genuine unauthorized below, untouched.
                    if !transportCommitted.marked,
                       let origin,
                       admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
                        // STALE AND NOT COMMITTED (design S7): the fence keys on "not committed",
                        // not the error code — a wake during the token lookup surfaces as
                        // `unauthorized`, but `connection_lost` and `invalid_request` reach this
                        // loop just as uncommitted. A fenced turn drops SILENTLY; a live turn
                        // keeps the genuine failure below, untouched.
                        FileLog.shared.addMessage(
                            "[CloudRoute] dispatch dropped: turn superseded before commitment (code=\(code)) — \(utteranceId ?? "-")"
                        )
                        // The turn still owns its pause here (a dispatched successor would
                        // have cancelled the token above); the settler's ownership-gated
                        // restore and hold release apply unchanged.
                        let settled = settle(owner: turnToken, awaitedStopEpoch: nil)
                        turnResponse = settled.response
                        turnResult = .earlyClose
                        break turnLoop
                    }
                    // GRACE stop order: release waits for the ACTUAL stop this cancel requested
                    // (identity-bound). On a timeout the confirmed stop notification itself
                    // releases via the deferral record — never an unconfirmed resume.
                    let stopEpoch = audioPlayer.cancel()
                    snapshotAudioCounters()
                    if await audioPlayer.awaitActualStop(after: stopEpoch) {
                        // REVALIDATE after the suspension: a successor may have started while
                        // this turn was suspended on the stop wait. Release only if the captured
                        // turn is still this turn's own.
                        guard activeTurn == nil || activeTurn === turnToken else { break turnLoop }
                        restoreTransientAudioState(owning: turnHold)
                    } else {
                        // Defer to the confirmed stop — but ownership holds in BOTH branches: a
                        // successor B that started (or already finished) while A was suspended owns
                        // the window, so A defers only if it still owns the release and no
                        // successor's deferral would be overwritten.
                        let stillOwner = activeTurn == nil || activeTurn === turnToken
                        if stillOwner && restoreHeldForPlayerDrain == nil {
                            restoreHeldForPlayerDrain = (owner: turnToken, drainEpoch: stopEpoch)
                        }
                    }
                    emitLatencyRecord("error")
                    analytics?.recordCloudAssistantTurn(outcome: "error", inputTokens: nil, outputTokens: nil)
                    turnResult = .failed(code: code)
                    // The RENDER decision uses the bookkeeping computed above, BEFORE the
                    // acknowledgement settled: an already-reported failure renders nothing, an
                    // `internal_error` with a successor-held follow-up renders nothing (the
                    // successor's discard is the one report), and any other code renders as it
                    // requires - even when a successor holds, because its code-specific line is
                    // the informative failure the discard would only duplicate.
                    let spoken = (alreadyReported || heldSilence)
                        ? nil
                        : spokenTemplatesResolved
                    if let spoken, spoken.isEmpty, Self.requiredTemplateCodes.contains(code) {
                        FileLog.shared.addMessage(
                            "[VoicePipeline] cloudErrorTemplateMissing code=\(code) utterance=\(utteranceId)"
                        )
                    }
                    if let spoken {
                        turnResponse = spoken.isEmpty ? .earcon(.error) : .spoken(spoken)
                    } else {
                        turnResponse = .silent
                    }
                    break turnLoop
                }
            }
        } onCancel: {
            // Fires SYNCHRONOUSLY at owning-Task cancellation — the only legal observation of
            // another task's cancel. Cancellation itself performs the cleanup: mark the flag AND
            // retire the ORIGINAL registration immediately, even while the consumer stays
            // suspended in held work (retirement must not wait for eventual loop exit). The
            // lifetime close is idempotent and identity-checked, so the turn-wide defer and any
            // later path re-running it is harmless; a successor turn's socket is never touched.
            ownerCancelledFlag.mark()
            turnSocket.finishTurn()
        }
        // BOUNDARY REFUSAL, handled AFTER the stream has ended: the producer was fenced at the
        // authentication-send boundary and committed nothing. Every fallback cleanup below
        // touches shared audio or playback state a successor turn may already own — skipped
        // entirely here. The turn-wide defer still runs, identity-guarded: it retires only
        // THIS turn's socket, cancel flag, and binding.
        if boundaryRefusal.marked {
            // The gate refused: committed nothing, and the gate's own closure already restored
            // what this turn owned. End silently with the refusal recorded.
            interruptionState.recordRefusal(
                forRequestId: turnRequestId,
                retainingReport: .init(
                    requestId: turnRequestId,
                    playbackPositionMs: nil,
                    conversationId: turnConversationId
                )
            )
            turnToken.markAcknowledgement(.failed)
            return CloudRouteResult(response: .silent, outcome: .earlyClose, fact: Self.aggregateActionFact(turnActionFacts))
        }
        // A TURN THAT CARRIED A PENDING CONFIRMATION AND ENDED WITHOUT A MATCHING RESOLUTION
        // CANCELS IT AND EXECUTES NOTHING (cloud-assistant.md), including when it ended in error,
        // cancellation or a truncated stream. Matching the exact record the turn named means a
        // late exit cannot cancel a successor's confirmation; a resolution that WAS seen has
        // already taken or kept its own outcome.
        if let carried = carriedPendingConfirmationId, !carriedResolved {
            pendingConfirmations.cancelIfMatching(carried)
        }
        // UNCOMMITTED AND FENCED, WITHOUT THE GATE'S REFUSAL: the stream
        // ended eventlessly — abandoned before its bind, or the commitment lost to a winning
        // abandonment before the fence was marked. The ONE settler applies: ownership-gated
        // restore of the pause this turn still owns, identity-gated hold release, silent end.
        if !transportCommitted.marked,
           let origin,
           admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
            FileLog.shared.addMessage(
                "[CloudRoute] dispatch dropped: stream ended uncommitted for a wake-superseded turn — \(utteranceId ?? "-")"
            )
            let settled = settle(owner: turnToken, awaitedStopEpoch: nil)
            return CloudRouteResult(response: settled.response, outcome: .earlyClose, fact: Self.aggregateActionFact(turnActionFacts))
        }
        // The stream ended or the owner was cancelled: the early-close classification below
        // cancels the player, so take the instant first.
        noteAudioStillPlaying()
        if let turnResult {
            return CloudRouteResult(response: turnResponse, outcome: turnResult, fact: Self.aggregateActionFact(turnActionFacts))
        }
        if turnToken.isCancelled || ownerCancelledFlag.isSet {
            // OWNER CANCELLATION (review dee03708/fa03b7f9): the cancelled turn's OWNED output
            // still has to STOP, and the actual stop must complete before the window's host
            // playback resumes over it. The successor owns the WINDOW (pause/restore/analytics),
            // so this turn releases only if it still owns the captured release — but its own
            // audio dies here, identity-bound, not whenever the successor's drain happens to
            // shed it. Superseded is not a completion either.
            //
            // AUDIO OWNERSHIP (review 9fc2603e): this turn NEVER cancels the shared player on
            // the superseded path — the successor retired this turn's output AT ADMISSION
            // (before admitting its own), so a cancel here could only destroy successor-owned
            // audio. If no successor ran (plain Task cancellation), this turn is still the
            // owner and requests the stop itself. TIMEOUT disposition: a timeout is not a
            // confirmed stop — the turn returns earlyClose WITHOUT restoring the host playback
            // and records a deferral so the confirmed stop notification releases the window;
            // never an unconfirmed release.
            if activeTurn === turnToken {
                let stopEpoch = audioPlayer.cancel()
                snapshotAudioCounters()
                if await audioPlayer.awaitActualStop(after: stopEpoch) {
                    guard activeTurn == nil || activeTurn === turnToken else {
                        emitLatencyRecord("early_close")
        return CloudRouteResult(response: .silent, outcome: .earlyClose, fact: Self.aggregateActionFact(turnActionFacts))
                    }
                    restoreTransientAudioState(owning: turnHold)
                } else {
                    // Timeout: the stop notification owns the release via the deferral — same
                    // ownership rules as the error path (only if still owner, never overwrite a
                    // successor's deferral).
                    let stillOwner = activeTurn == nil || activeTurn === turnToken
                    if stillOwner && restoreHeldForPlayerDrain == nil {
                        restoreHeldForPlayerDrain = (owner: turnToken, drainEpoch: stopEpoch)
                    }
                }
            } else {
                // Superseded: await the identity captured for THIS token at the transfer
                // (review 14f66b72) — never the shared latest counter, which later stops move.
                if let capturedEpoch = turnToken.capturedRetireEpoch {
                    turnToken.capturedRetireEpoch = nil // consumed: nothing leaks
                    // Bounded: the confirmed stop lands via the normal path; if every bound
                    // expires the disposition is explicit — this turn releases NOTHING (the
                    // successor owns the window) and reports an incomplete turn, never claiming
                    // a quiescence that was not confirmed.
                    var quiesced = false
                    for _ in 0..<8 {
                        if await audioPlayer.awaitActualStop(after: capturedEpoch, timeout: 0.25) {
                            quiesced = true
                            break
                        }
                    }
                    _ = quiesced // disposition is: no release either way; earlyClose below
                }
                // No captured entry: nothing was retired for this turn (it owned no pending
                // playback at supersession) — nothing to await.
            }
            emitLatencyRecord("early_close")
        return CloudRouteResult(response: .silent, outcome: .earlyClose, fact: Self.aggregateActionFact(turnActionFacts))
        }
        // DEFECT 3 (reviewer 7fc40b74) + review 24f236de: stop THIS turn's OWNED output and
        // AWAIT the identity-bound stop completion BEFORE releasing the host playback and the
        // hold. A truncated stream can leave enqueued cloud audio in the player; resuming the
        // episode under it would overlap two outputs. On a timeout the confirmed stop
        // notification releases via the deferral record. Successor-safe: the cancel touches only
        // audio this turn enqueued.
        let stopEpoch = audioPlayer.cancel()
        snapshotAudioCounters()
        if await audioPlayer.awaitActualStop(after: stopEpoch) {
            // REVALIDATE after the suspension (review 5295572f): a successor B can start while
            // this turn was suspended on the stop wait; release ONLY the own token. A successor
            // still gets its own truncation release (the earlyClose return below stands).
            if activeTurn == nil || activeTurn === turnToken {
                restoreTransientAudioState(owning: turnHold)
            }
        } else {
            let stillOwner = activeTurn == nil || activeTurn === turnToken
            if stillOwner && restoreHeldForPlayerDrain == nil {
                restoreHeldForPlayerDrain = (owner: turnToken, drainEpoch: stopEpoch)
            }
        }
        // The stream ended without `done`: the turn was truncated, which is not a
        // completion and must not restore the allowance as though the model answered.
        emitLatencyRecord("early_close")
        return CloudRouteResult(response: .silent, outcome: .earlyClose, fact: Self.aggregateActionFact(turnActionFacts))
    }

    /// One turn's latency bookkeeping. A reference type because the request instant and the
    /// emission guard are written and read across the turn's stream loop and its terminals.
    private final class TurnLatencyState {
        var record: CloudTurnLatencyRecord
        var emitted: Bool
        /// The player's first-audible instant, snapshotted the FIRST time this turn is seen to have
        /// played audio.
        ///
        /// Read at the terminal it would sometimes be gone: `cancel()` and `finish()` are
        /// turn-ending reasons, and the player clears its mark on both, so an error or early-close
        /// terminal that cancels before emitting reported `first_audible=absent` for a turn the
        /// user had already heard part of. Snapshotting while the audio is still playing keeps the
        /// measurement independent of what the teardown does.
        var firstAudible: MonotonicTime?
        /// The player's counters as of the last moment THIS turn touched the player (a frame it
        /// enqueued, or a cancel it issued), never read later. A terminal waits (bounded) for the
        /// player to stop, and a successor can already be enqueuing on the same player during that
        /// wait; reading the counters at emission would count the successor's audio as this turn's.
        var audioCountersAtLastTouch: (framesEnqueued: Int, bufferClears: Int)
        init(record: CloudTurnLatencyRecord, emitted: Bool, audioCounters: (framesEnqueued: Int, bufferClears: Int)) {
            self.audioCountersAtLastTouch = audioCounters
            self.record = record
            self.emitted = emitted
        }
    }

    /// Emits one turn's client-side latency line.
    ///
    /// A turn has ONE terminal, so this is called once per request; the caller guards it anyway
    /// because two paths can classify the same turn and reporting it twice would describe two
    /// requests. The line is written whether or not audio was ever heard: a turn that produced no
    /// audio is the case worth measuring, and a missing line would be indistinguishable from a turn
    /// that never ran.
    private func emitTurnLatencyRecord(
        _ record: CloudTurnLatencyRecord,
        requestSent: Double?,
        outcome: String,
        firstAudible: Double?,
        audioCountersAtStart: (framesEnqueued: Int, bufferClears: Int),
        audioCountersAtEnd counters: (framesEnqueued: Int, bufferClears: Int)
    ) {
        let line = record.logLine(
            requestSent: requestSent,
            firstAudible: firstAudible,
            outcome: outcome,
            audioFrames: counters.framesEnqueued - audioCountersAtStart.framesEnqueued,
            bufferClears: counters.bufferClears - audioCountersAtStart.bufferClears
        )
        FileLog.shared.addMessage("[VoicePipeline] cloudTurnLatency \(line)")
    }

    /// End the grace hold THIS turn took, at an exit that ends the turn locally.
    ///
    /// The release waits for the ACTUAL stop the caller's cancel requested: ending it while output
    /// is still playing would re-arm the window's allowance mid-flight. If the stop is already
    /// confirmed, end it now; otherwise the responsibility rides the stop confirmation
    /// (`audioPlayerDidStop`) — never a timer, never an allowance renewal. Same rule as the
    /// rolled-back admission path.
    private func releaseOwnHoldAfterStop(
        _ acquired: GracePeriodSignal.PlaybackHoldToken?, stopEpoch: Int
    ) {
        guard let acquired, heldPlaybackToken === acquired else { return }
        if audioPlayer.confirmedStopEpoch() >= stopEpoch {
            restoreTransientAudioState(owning: acquired)
        } else {
            pendingHoldRelease = (hold: acquired, epoch: stopEpoch)
        }
    }

    /// Release the transient audio state a turn acquired.
    ///
    /// `owning` is the hold THE CALLING TURN took. Only that hold is ended: a predecessor that
    /// finishes after its successor admitted must not end the successor's hold, or the window's
    /// expiry re-arms while the successor's answer is still playing. Passing nil means the caller
    /// holds nothing of its own (a drain confirmation acting for a recorded deferral), and then
    /// nothing is ended here — the deferral path ends its own token explicitly.
    private func restoreTransientAudioState(owning ownedHold: GracePeriodSignal.PlaybackHoldToken?) {
        if let owned = ownedHold, heldPlaybackToken === owned {
            heldPlaybackToken = nil
            onGracePlaybackHoldEnd?(owned)
        }
        // The observation window ends with the hold: after this, host pause events are
        // ordinary playback state again.
        hostPauseObserver.stop()
        // Release only a hold we took, and only if it stopped playback the user
        // was already hearing. A hold that cannot be told apart from the user's
        // own pause must not be released — resuming here would start audio the
        // user asked to stop. The same applies to a pause the user made WHILE
        // the hold was active: the release must not undo it.
        if didAutoPause && wasPlayingBeforeHold {
            if !userPausedDuringAnswerHold {
                _ = playbackSink.resume()
            }
            stampSeekCorrectionCapAnchor()
        }
        didAutoPause = false
        wasPlayingBeforeHold = false
        userPausedDuringAnswerHold = false
        // Seek positions are intentionally not rolled back.
    }

    /// The answer hold's release re-anchors a pending correction's session cap: the cap
    /// counts 120 s from the LATER of the seek and the release (timeline-alignment.md step
    /// 3), because matching cannot converge while the sink pauses playback for the spoken
    /// answer. Every site that ends that pause goes through `restoreTransientAudioState`,
    /// which calls this once. A release before any session exists is simply ignored.
    private func stampSeekCorrectionCapAnchor() {
        guard pendingSeekCorrection != nil else { return }
        pendingSeekCorrection?.capAnchorSeconds = seekCorrectionNow()
    }

    static func aggregateActionFact(_ facts: [SinkActionFact]) -> SinkActionFact? {
        guard !facts.isEmpty else { return nil }
        if facts.contains(where: { $0.state == "failed" }) {
            return SinkActionFact(state: "failed", reason: "action_failed")
        }
        let states = Set(facts.map(\.state))
        if states == ["not_run"] {
            return SinkActionFact(state: "not_run", reason: "precondition_failed")
        }
        if states == ["completed"] {
            return SinkActionFact(state: "completed", reason: nil)
        }
        return SinkActionFact(state: "unknown", reason: "observation_unavailable")
    }

    // MARK: - App-owned confirmation and voice feedback (voice-intents.md > feedback,
    // cloud-assistant.md > Confirmation and clarification ownership)

    /// The template keys the app itself speaks for the feedback flow. All 11 VoiceTemplates
    /// locales carry them; a locale without one stays silent (the earcon says "that didn't work")
    /// rather than falling back to English.
    static let feedbackReadbackKey = "feedback.readback"
    static let feedbackSentKey = "feedback.sent"
    static let feedbackFailedKey = "feedback.failed"

    /// `feedback.send {message}` is an app-confirmed operation: the app never executes it on
    /// arrival. It begins a pending confirmation for the EXACT operation and its arguments and
    /// speaks its own read-back question, in the app language (`ui_language`, else the
    /// utterance's own language). Returns the begun record (its `pending_id`, the question the
    /// read-back speaks, its language) or nil when nothing was begun (wrong action, missing
    /// message, or no template in that language — the app never sends without reading the
    /// message back).
    ///
    /// The message is the user's own words: NOTHING written here names it — the log line
    /// carries its length only, and the questions/arguments travel to the pending store.
    @MainActor
    private func beginFeedbackConfirmation(
        action: String,
        params: [String: CloudRouteJSONValue],
        sourceLanguage: String?,
        operationId: String?,
        capabilityVersion: String?
    ) async -> PendingConfirmation? {
        // THE APP TOOL ROUND TRIP (cloud-assistant.md > App Tool Round Trip): the outcome of
        // this app operation is reported to the server before the turn can end. "Awaiting
        // confirmation": the operation has NOT run — the server must not say it happened, and
        // the app speaks its own confirmation question.
        func report(_ result: OperationResult) async {
            await reportResult(result, operationId: operationId, capabilityVersion: capabilityVersion)
        }
        // A refused proposal is a DECISION, reported as a typed refusal (nothing ran, nothing
        // pending) — never a silent drop that leaves the server waiting on its result deadline.
        guard action == "send" else {
            FileLog.shared.addMessage("[VoicePipeline] feedback action unsupported; nothing begun")
            await report(.nonSuccess(.refused, reason: OperationReason.unsupportedOperation))
            return nil
        }
        guard let message = params["message"]?.stringValue,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            FileLog.shared.addMessage("[VoicePipeline] feedback action without a message; nothing begun")
            await report(.nonSuccess(.refused, reason: OperationReason.missingFeedbackMessage))
            return nil
        }
        // The READ-BACK is spoken in the APP language (voice-intents.md > feedback: "it speaks
        // ... in the app language"), the turn's ui_language; the utterance's own language is kept
        // on the pending record for the result line.
        let language = uiLanguageProvider() ?? sourceLanguage
        let readback = resolvedTemplate(Self.feedbackReadbackKey, language: language, args: [message])
        guard !readback.text.isEmpty else {
            FileLog.shared.addMessage(
                "[VoicePipeline] feedback read-back unavailable for language=\(language ?? "?") chars=\(message.count); nothing begun"
            )
            await report(.nonSuccess(.refused, reason: OperationReason.clientPolicy))
            return nil
        }
        // BEGIN the pending confirmation with the EXACT operation and arguments. A generic "yes"
        // resolves against THIS record; nothing is sent until a matching confirm arrives.
        let begun = pendingConfirmations.begin(
            tool: "feedback",
            action: "send",
            arguments: ["message": .string(message)],
            question: readback.text,
            languageTag: readback.language,
            sourceLanguage: sourceLanguage
        )
        FileLog.shared.addMessage(
            "[VoicePipeline] feedback confirm required (chars=\(message.count) language=\(readback.language))"
        )
        // AWAITING CONFIRMATION: the app began a pending confirmation instead of executing. This
        // is not a refusal — an `app_operation_result` can only carry `refused`/`failed`/
        // `cancelled`/`unknown`/`succeeded`, so the status is reported as one: the operation has
        // NOT run, nothing succeeded. The turn then ends `done`/`completed` and the server adds
        // no speech about the operation. The result frame is a status report only; the app's own
        // read-back below is what the listener hears.
        await report(.nonSuccess(.refused, reason: OperationReason.awaitingConfirmation))
        return begun
    }

    /// Executes the confirmed operation through the record's OWN arguments — never a re-derived
    /// value. Only `feedback.send` exists today; anything else executes nothing (and its pending
    /// record is already taken, so nothing can later execute it).
    ///
    /// The report is the form's: `FeedbackReporter` attaches the redacted log and tags it
    /// `source: voice_feedback` instead of `help_feedback`. A refused report is not retried and
    /// the message is not kept: the record is gone, and nothing logs the message.
    @MainActor
    private func executeConfirmedOperation(_ confirmed: PendingConfirmation) async -> VoiceResponse {
        guard confirmed.tool == "feedback", confirmed.action == "send" else {
            FileLog.shared.addMessage(
                "[VoicePipeline] confirmed operation unsupported; nothing executed tool=\(confirmed.tool) action=\(confirmed.action)"
            )
            return .silent
        }
        guard let message = confirmed.arguments["message"]?.stringValue,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            FileLog.shared.addMessage("[VoicePipeline] confirmed feedback has no message; nothing sent")
            return spokenFeedbackResult(Self.feedbackFailedKey, language: confirmed.languageTag)
        }
        guard let sender = feedbackSender else {
            FileLog.shared.addMessage("[VoicePipeline] voice feedback sender unavailable; nothing sent")
            return spokenFeedbackResult(Self.feedbackFailedKey, language: confirmed.languageTag)
        }
        let outcome = await sender(message, FeedbackReporter.voiceSourceValue)
        switch outcome {
        case .accepted:
            FileLog.shared.addMessage("[VoicePipeline] voice feedback accepted (chars=\(message.count))")
            return spokenFeedbackResult(Self.feedbackSentKey, language: confirmed.languageTag)
        case .refused:
            FileLog.shared.addMessage("[VoicePipeline] voice feedback refused; not retried (chars=\(message.count))")
            return spokenFeedbackResult(Self.feedbackFailedKey, language: confirmed.languageTag)
        }
    }

    /// The feedback result line in the language the read-back was spoken in. A locale without
    /// the template stays silent — never English prose in its place.
    @MainActor
    private func spokenFeedbackResult(_ key: String, language: String) -> VoiceResponse {
        let line = resolvedTemplate(key, language: language, args: [])
        return line.text.isEmpty ? .silent : .spoken(line)
    }

    /// Resolves one template in an explicit language (a language tag such as `en`, `zh-Hans`,
    /// `de`), using the app's own table: the bundle for that tag when the app carries one, and
    /// never a fallback to English. An unknown or missing tag resolves against the user's own
    /// locale, exactly as every other spoken template does.
    @MainActor
    private func resolvedTemplate(_ key: String, language: String?, args: [CVarArg]) -> SpokenLine {
        guard let language, !language.isEmpty else {
            return formatted(spokenTemplates.resolveForUserLocale(key), args: args)
        }
        let languageLocale = Locale(identifier: language)
        for name in SpokenTemplateResolver.localizationCandidates(for: languageLocale) {
            if let line = spokenTemplates.resolve(key, inLocalization: name) {
                return formatted(line, args: args)
            }
        }
        return formatted(spokenTemplates.resolveForUserLocale(key), args: args)
    }

    private func formatted(_ line: SpokenLine, args: [CVarArg]) -> SpokenLine {
        guard !line.text.isEmpty, !args.isEmpty else { return line }
        return SpokenLine(text: String(format: line.text, arguments: args), language: line.language)
    }

    /// The `ui_language` value for a turn: the primary language subtag of the app's current UI
    /// locale (cloud-assistant.md > API, the language rule), bounded like `source_language`.
    /// Nil when unknown, so the field is omitted rather than invented.
    nonisolated static func uiLanguage(from identifier: String) -> String? {
        let primary = identifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .first
            .map(String.init)?
            .lowercased()
        guard let primary, (2...8).contains(primary.count),
              primary.allSatisfy({ $0.isASCII && $0.isLetter })
        else { return nil }
        return primary
    }

    /// The app's current UI language as `ui_language` would carry it.
    nonisolated static func uiLanguageFromLocale(_ locale: Locale = .current) -> String? {
        uiLanguage(from: locale.identifier)
    }

    private func executeAction(
        tool: String,
        action: String,
        params: [String: CloudRouteJSONValue],
        operationId: String?,
        capabilityVersion: String?
    ) async -> SinkActionFact {
        let unknown = SinkActionFact(state: "unknown", reason: "observation_unavailable")
        guard tool == "playback" else { return unknown }
        var fact: SinkActionFact?
        await executeCloudMutation(
            action: action, params: params,
            operationId: operationId, capabilityVersion: capabilityVersion,
            onFact: { fact = $0 }
        )
        return fact ?? unknown
    }

    /// The wire contract's runtime gate: every cloud app operation carries
    /// `operation_id` and `capability_version`; an identity-less app operation does not execute
    /// as a legacy fallback — it is refused (no mutation) and the refusal is reported.
    private func executeCloudMutation(
        action: String,
        params: [String: CloudRouteJSONValue],
        operationId: String?,
        capabilityVersion: String?,
        onFact: (SinkActionFact) -> Void = { _ in }
    ) async {
        guard let operationId, !operationId.isEmpty, capabilityVersion != nil else {
            let refused = OperationResult.nonSuccess(.refused, reason: OperationReason.unsupportedOperation)
            recordSeekRejection(refused)
            await reportResult(refused, operationId: operationId, capabilityVersion: capabilityVersion)
            return
        }
        // Exactly-once: the durable claim happens before the effect, so an interruption leaves a
        // reconstructible record (`.interrupted` → `unknown`) rather than a silent re-run.
        switch operationJournal?.claim(operationId) ?? .claimed {
        case .alreadyRun(let recorded):
            // REPLAY contract: answer from the DURABLE record — the outcome AND the state settled
            // with it. The live playback state is not read: an unrelated operation may have moved
            // it since, and a settled answer must not be rewritten by later events.
            await reportRecorded(recorded, operationId: operationId, capabilityVersion: capabilityVersion)
            return
        case .inProgress:
            return
        case .interrupted(let result):
            // The effect is not knowable: answer `unknown`, never re-execute.
            await reportResult(result, operationId: operationId, capabilityVersion: capabilityVersion)
            return
        case .persistenceUnavailable:
            // Fail closed: the exactly-once record could not be durably persisted (or durable
            // history is unreadable). Refuse before any effect — never execute unrecorded.
            let refused = OperationResult.nonSuccess(.refused, reason: OperationReason.persistenceUnavailable)
            recordSeekRejection(refused)
            await reportResult(refused, operationId: operationId, capabilityVersion: capabilityVersion)
            return
        case .claimed:
            // Runtime gate: an identified operation whose action this build does not implement
            // is REFUSED (unsupported_operation) and the refusal SETTLED durably — never a
            // fabricated success, and a redelivery replays the recorded refusal. Identity-less
            // playback frames never reach here: the gate above refuses them before any claim
            // (there is no legacy fallback that authorizes a mutation without
            // operation_id + capability_version).
            let knownActions: Set<String> = ["seek_to", "play_quote", "stop_quote", "seek_relative", "pause", "resume"]
            if !knownActions.contains(action) {
                let refused = OperationResult.nonSuccess(.refused, reason: OperationReason.unsupportedOperation)
                let settled = operationJournal?.complete(operationId, result: refused) ?? true
                if settled {
                    await reportResult(refused, operationId: operationId, capabilityVersion: capabilityVersion)
                } else {
                    let unsettled = OperationResult.nonSuccess(.unknown, reason: OperationReason.persistenceUnavailable)
                    await reportResult(unsettled, operationId: operationId, capabilityVersion: capabilityVersion)
                }
                return
            }
        }
        // Test-only deterministic hold between the durable claim and the effect (nil in
        // production assembly). Production cancellation policy around it: after any suspension,
        // check the owning Task's cancellation before starting the effect. A cancelled owner
        // must never execute merely because the final result is journalable. On pre-effect
        // cancellation the ORIGINAL registration is retired immediately (prompt retirement while
        // still held in action handling) and the claimed-but-unexecuted operation stays durably
        // IN PROGRESS — no settlement here: this process reports `unknown`, and a restart
        // reconstructs the same honest unknown. Never a replay, never a fabricated outcome.
        // DETERMINISTIC claim boundary (control-only): the durable claim above has COMMITTED.
        // The OWNER awaits the hold here, so the suspension is the owner's own and "held" is a
        // fact about the owner rather than about a detached task. Cancellation is observed by the
        // ordinary post-suspension check below, once this returns.
        if let effectGate {
            await effectGate(operationId)
        }
        if Task.isCancelled || ownerCancelledNowForCurrentTurn {
            // Immediate, synchronous retirement of the ORIGINAL registration (idempotent; the
            // turn-wide defer re-runs it harmlessly): the held work cannot proceed to the effect
            // on a live socket and late results report undelivered against the retired identity.
            activeResultSocket?.finishTurn()
            let unexecuted = OperationResult.nonSuccess(.unknown, reason: OperationReason.interruptedInFlight)
            await reportResult(unexecuted, operationId: operationId, capabilityVersion: capabilityVersion)
            return
        }
        let refusal = performMutation(action: action, params: params, onFact: onFact)
        if let refusal {
            // Observe refusal settlement too: a failed refusal-persist leaves the durable
            // record in progress, so the honest report is unknown, never a replayable refusal.
            let settled = operationJournal?.complete(operationId, result: refusal) ?? true
            recordSeekRejection(refusal)
            if settled {
                await reportResult(refusal, operationId: operationId, capabilityVersion: capabilityVersion)
            } else {
                let unsettled = OperationResult.nonSuccess(.unknown, reason: OperationReason.persistenceUnavailable)
                await reportResult(unsettled, operationId: operationId, capabilityVersion: capabilityVersion)
            }
        } else {
            // Persist the settlement FIRST and observe it: a failed settlement write must not
            // be reported as success — the durable record is still in progress, so the honest
            // answer is unknown, never a replayable success.
            // Settle with the state CAPTURED at settlement: replay must answer with what was
            // true when THIS operation finished, never a later reading.
            let settledResult = OperationResult.succeeded(state: currentPlaybackState())
            let settled = operationJournal?.complete(operationId, result: settledResult) ?? true
            if settled {
                // The FIRST send is the SAME CAPTURED envelope that was settled — not a second
                // live snapshot (review 5295572f): between settlement and send the state could
                // move, and then the wire answer and the durable record would disagree.
                await reportFrame(
                    AppOperationResultFrame(
                        operationId: operationId, outcome: .succeeded, state: settledResult.state
                    ),
                    capabilityVersion: capabilityVersion
                )
            } else {
                let unsettled = OperationResult.nonSuccess(.unknown, reason: OperationReason.persistenceUnavailable)
                await reportResult(unsettled, operationId: operationId, capabilityVersion: capabilityVersion)
            }
        }
    }

    /// Runs the mutation. Returns the refusal to record (nil = executed).
    private func performMutation(action: String, params: [String: CloudRouteJSONValue], onFact: (SinkActionFact) -> Void) -> OperationResult? {
        switch action {
        case "seek_to":
            // Two forms, per the wire contract's schema (app_operation_schema_map 11993ca):
            // "ordinary" carries position_seconds in SINK time and seeks directly;
            // "reference_target" carries reference_position_ms and requires the validated
            // mapping. Both or neither is a malformed request, not a default to guess.
            let sinkSeconds = params["position_seconds"]?.int64Value
            let referenceMs = params["reference_position_ms"]?.int64Value
            switch (sinkSeconds, referenceMs) {
            case (let seconds?, nil):
                // REAL precondition: no current episode (zero duration) makes the system seek
                // wrapper a silent no-op — that is not a success. Refuse durably instead.
                if let precondition = currentEpisodePrecondition { return precondition }
                seekToSinkSeconds(seconds)
                return nil
            case (nil, let reference?):
                // The reference form was BYPASSED by the episode check (review fa03b7f9) —
                // the mapping wrapper would early-return on no episode and report unavailable
                // for the WRONG reason; the honest precondition runs first.
                if let precondition = currentEpisodePrecondition { return precondition }
                capturePreActionPosition(referenceMs: reference)
                return seekToReference(reference, allowsCorrection: true)
            default:
                return .nonSuccess(.refused, reason: OperationReason.malformedSeekTarget)
            }
        // Serve the quote. This does not take or release the hold: the quote
        // plays over playback the server has already ducked, and the turn's end
        // is the release (Task 12). Resuming here would end the duck early.
        case "play_quote":
            // A quote without its reference target is a malformed request, not a success: the
            // honest outcome is refused, durably settled, and replayed on redelivery.
            guard let referenceMs = params["reference_position_ms"]?.int64Value else {
                return .nonSuccess(.refused, reason: OperationReason.malformedSeekTarget)
            }
            if let precondition = currentEpisodePrecondition { return precondition }
            capturePreActionPosition(referenceMs: referenceMs)
            return seekToReference(referenceMs, allowsCorrection: false)
        case "stop_quote":
            // Restoring requires a position this client actually saved (a prior play_quote). No
            // saved position: a precondition of current state failed — refused, never a success.
            guard let restoreMs = preQuotePositionMs else {
                return .nonSuccess(.refused, reason: OperationReason.stalePrecondition)
            }
            if let precondition = currentEpisodePrecondition { return precondition }
            let seconds = Int((Double(restoreMs) / 1000.0).rounded())
            cancelPendingSeekCorrection(reason: "superseded by another moving action")
            _ = playbackSink.seekTo(positionSeconds: seconds)
            return nil
        case "seek_relative":
            // Per the recovery contract (PR 59, cloud-seek-relative):
            // Capture previous position so "go back to where I was" works
            // after a relative seek.
            if let precondition = currentEpisodePrecondition { return precondition }
            capturePreActionPositionForRelativeSeek()
            // Zero delta is treated as "no stated amount" — the sink
            // applies its interval in the request's direction.
            let delta = params["delta_seconds"]?.int64Value
                .flatMap { Int($0) == 0 ? nil : Int($0) }
            // The parameter is a `CloudRouteJSONValue`; take its string. Typing
            // this as `String?` rather than `Any?` makes the compiler reject the
            // next call site that passes the wrapper where a string is wanted.
            let direction = seekDirectionOf(delta: delta, declared: params["direction"]?.stringValue)
            cancelPendingSeekCorrection(reason: "superseded by another moving action")
            _ = playbackSink.seekRelative(deltaSeconds: delta, direction: direction)
            return nil
        case "pause":
            let (response, fact) = playbackSink.pauseWithFact()
            _ = response
            if let fact { onFact(fact) }
            // The turn that PAUSED owns the restore: without this, the end-of-
            // turn restore would resume over the cloud's own pause (the
            // hold/release protocol — regression).
            didAutoPause = false
            return nil
        case "resume":
            // PlaybackManager.play EARLY-RETURNS on no current episode — the silent wrapper is
            // a no-op, not a success. The availability precondition applies here too.
            if let precondition = currentEpisodePrecondition { return precondition }
            _ = playbackSink.resume()
            didAutoPause = false
            return nil
        default:
            // Unreachable for identified mutations (the runtime gate refuses unknown actions
            // before the claim); kept as an honest refusal, never a fabricated success.
            return .nonSuccess(.refused, reason: OperationReason.unsupportedOperation)
        }
    }

    /// Reports an outcome through the turn's bound transport, keyed to the server-issued identity.
    // MARK: - Interruption state transitions
    //
    // These are the two orderings of `cloud-assistant.md` → Interruption, and each is a single
    // call so the sink cannot half-apply one. `CloudInterruptionState` owns the compare-and-set
    // that makes each transition happen exactly once even if two terminals race.

    /// The prior turn reached its terminal: release the held follow-up for submission on its own
    /// socket, and retain the pending interruption report for the next turn.
    ///
    /// `done` counts as acknowledgement even with `outcome: completed` — the contract forbids
    /// waiting for a second terminal — so this is called from the `done` branch only.
    private func recordInterruptionAcknowledgement(requestId: String, conversationId: String) {
        let released = interruptionState.recordTerminalAcknowledgement(forRequestId: requestId)
        if let released {
            // The report names the INTERRUPTED turn, which is the turn whose held follow-up this
            // acknowledgement resolves — not the turn that happened to complete. Recording the
            // completing turn's id here was a real bug the ordering controls caught: the report
            // then travelled to the following turn describing a turn nobody interrupted.
            interruptionState.recordPendingReport(
                CloudInterruptionState.PendingReport(
                    requestId: released.interruptedRequestId,
                    playbackPositionMs: nil,
                    // The conversation this turn runs in IS the interrupted turn's conversation:
                    // a barge-in continues the same conversation.
                    conversationId: conversationId
                )
            )
            pendingFollowUpSubmission = released
            FileLog.shared.addMessage(
                "[VoicePipeline] interruption acknowledged for turn \(requestId) — follow-up "
                + "\(released.utteranceId) released for submission"
            )
        }
    }

    /// The prior turn was REFUSED before any terminal: discard the held follow-up, keep the report.
    private func recordInterruptionRefusal(
        requestId: String,
        interruptedRequestId: String?,
        code: String,
        retainingReport: Bool = true
    ) {
        // The refusal discards the held follow-up and retains a report naming the INTERRUPTED turn.
        // The server applies the report to already-settled history, so it must name a turn the
        // server knows we interrupted — which is the interrupted turn, not the refused one.
        // The stamp names the conversation the report describes — one the server ASKED for, i.e.
        // one that already received `connected` — so it is left alone here. Writing THIS turn's
        // conversation over it would point a report at a conversation the server never admitted,
        // which is exactly the case this change exists to remove.
        let reportConversationId = interruptionState.pendingReportConversationId
            ?? lastAdmittedConversationId
        let discarded = interruptionState.recordRefusal(
            forRequestId: interruptedRequestId ?? requestId,
            retainingReport: retainingReport
                ? CloudInterruptionState.PendingReport(
                    requestId: interruptedRequestId ?? requestId,
                    playbackPositionMs: nil,
                    // Refusals are recorded from the failing turn's own scope, which does not
                    // know the interrupted turn's conversation; the report is
                    // conversation-scoped, so the caller stamps it (a nil stamp simply cannot
                    // be discard-checked, which is the conservative outcome: the report is
                    // carried, never silently dropped).
                    conversationId: reportConversationId
                )
                : nil
        )
        if discarded {
            FileLog.shared.addMessage(
                "[VoicePipeline] interruption refused for turn \(requestId) (code=\(code)) — "
                + "held follow-up discarded, pending report retained"
            )
        }
    }

    // MARK: - Eager barge-in (spec e38a790a, reviewer bea7a291)

    /// Whether this utterance's interruption was refused, so its turn must not be submitted.
    /// Production: the service checks suppression at admission and again immediately before
    /// dispatch (a refusal may land while a turn is queued or classifying).
    @MainActor
    func isSuppressed(_ utteranceId: String?) -> Bool {
        guard let utteranceId else { return false }
        return interruptionState.isSuppressed(utteranceId)
    }

    /// Which interrupted turn, if any, this utterance is the retained follow-up for.
    ///
    /// Synchronous so the eager path can decide without awaiting. Nil when this utterance is not
    /// holding a follow-up (the ordinary case).
    nonisolated func interruptedRequestIdForUtterance(_ utteranceId: String?) -> String? {
        guard let utteranceId else { return nil }
        return interruptionState.interruptedRequestId(forHeldUtterance: utteranceId)
    }

    /// Nil in production; orders a request’s failed-send cleanup against its receive terminal.
    var beforeUnsentHoldReleaseForTesting: ((String) async -> Void)?
    var afterUnsentHoldReleaseForTesting: ((String) -> Void)?

    /// Decide what may be done with the predecessor, then do it.
    ///
    /// EXTRACTED so the eager path and the dispatch path share ONE implementation; both call this,
    /// and it is the only place a predecessor's fate is decided.
    ///
    /// THE DECISION COMES FIRST, and it is one atomic transition on the predecessor's socket handle
    /// (see `AppOperationResultSocket.abandonBeforeAuthentication`). Asking whether the predecessor
    /// had authenticated and then acting on the answer would be two steps, and its producer can
    /// invoke the authentication send between them — leaving the server holding a turn this client
    /// believes it abandoned, or abandoning a turn the server is already answering.
    ///
    /// A predecessor that never authenticated has submitted NOTHING, so it is abandoned: its
    /// registration is retired and its socket cancelled, and the caller submits its utterance as a
    /// fresh turn. A predecessor whose send was already invoked may have been admitted, so it is
    /// interrupted on its own still-open socket — and the abandonment deliberately does not close
    /// that socket on the losing arm, because the interrupt has to travel on it.
    @discardableResult
    private func interruptPriorTurn(
        forRequestId priorRequestId: String
    ) async -> PriorTurnDisposition {
        // EFFECTS CLOSE ON EVERY INTERRUPT ATTEMPT, delivered or not, and here is the ONE place
        // every interrupt goes through. Closing at a caller left every path that caller did not
        // know about uncovered — how this fix first shipped: it closed effects only in
        // `routeToCloud`'s interrupt branch, so a real barge-in (service ->
        // `emitEagerBargeInIfNeeded` -> `emitBargeIn` -> this function) sent its interrupt with
        // effects still open.
        //
        // Above every branch below, because a predecessor that is ABANDONED took the turn away just
        // as surely as one that is interrupted: nothing of it may still take effect either way.
        //
        // The moment is the attempt, not the successor's cancellation: a successor interrupts and
        // then WAITS for this turn's terminal, so between the two the interrupted turn is still
        // live and still receiving. Anything it executed BEFORE this point stands; the interrupt
        // only forbids what comes after it.
        // Close the turn that OWNS the socket being interrupted, never `activeTurn` by assumption:
        // `activeTurn` moves at admission, but the socket moves only when the successor publishes
        // its own after its quiescence wait. In between, `activeTurn` names a waiting successor
        // that owns nothing being interrupted, and closing it would refuse that successor's own
        // effects.
        activeResultSocketOwner?.closeEffects()

        guard let priorSocket = activeResultSocket, let client = resultSendClient else {
            // No transport to interrupt: no acknowledgement can come, so nothing may stay held.
            interruptionState.releaseUnsentHold(forRequestId: priorRequestId)
            return .interruptSent(.undelivered)
        }
        // THE ABANDONMENT DECISION, before any send. True means this call closed the predecessor
        // before its authentication send was invoked: nothing of it will ever reach the server.
        guard !priorSocket.abandonBeforeAuthentication() else {
            // NOT A TRANSPORT FAILURE, and not a refused interruption either: the utterance was not
            // discarded, it simply has no interruption to carry. Drop the hold WITHOUT suppressing,
            // so the retained input does not outlive the decision and can still be submitted as the
            // fresh turn this disposition calls for.
            interruptionState.dropHoldForAbandonedPredecessor(forRequestId: priorRequestId)
            FileLog.shared.addMessage(
                "[VoicePipeline] predecessor turn \(priorRequestId) abandoned before authentication "
                + "— nothing of it was submitted; this utterance proceeds as a fresh turn"
            )
            return .abandoned
        }
        // An ONSET barge-in already sent this frame: nothing to re-send. The contract obligations
        // that remain here are the ones that do not need the transport — effects closed above, the
        // hold released by the turn's own terminal — so report the frame as submitted and let the
        // caller park on the acknowledgement as usual. Keyed on the ONSET marker, NOT on the
        // emission claim: this very path's own `claimInterruptEmission` also sets the claim, and
        // reading the claim here would skip every ordinary interrupt's send.
        if onsetInterruptedRequestId == priorRequestId {
            onsetInterruptedRequestId = nil
            // AWAIT the onset's send: while it is still pending the successor must not assume
            // submission. An undelivered onset send is handled exactly like an undelivered send
            // below — the frame never reached the server, so nothing stays claimed as sent.
            let report = await onsetSendTask?.value ?? .undelivered
            onsetSendTask = nil
            return .interruptSent(report)
        }
        // AWAITED, because delivery IS the interruption: a fire-and-forget send could be scheduled
        // after this turn retires the registration, which is how an interrupt becomes a silent
        // no-op. Position is omitted until one is actually measured.
        let report = await client.sendInterrupt(
            requestId: priorRequestId,
            playbackPositionMs: nil,
            via: priorSocket
        )
        if report == .undelivered {
            await beforeUnsentHoldReleaseForTesting?(priorRequestId)
            // The frame never reached the server, so no terminal is coming to resolve the hold.
            interruptionState.releaseUnsentHold(forRequestId: priorRequestId)
            afterUnsentHoldReleaseForTesting?(priorRequestId)
        }
        return .interruptSent(report)
    }

    /// THE BARGE-IN AT ONSET. Called by the service when the segmenter reports genuine speech
    /// onset (post-echo-filter) — before recognition, before routing (the contract's rule:
    /// "genuine user speech interrupts output", `cloud-assistant.md` → Interruption).
    /// The stop does not depend on how the utterance will be handled: the user talks, the answer
    /// goes quiet NOW, and the reporting obligation is met for the playing turn:
    ///
    ///  - **Socket still open** → send `interrupt` on it (the Worker already handles the frame).
    ///    The emission claim is taken here, so a later cloud-routed successor emits no SECOND
    ///    frame; it still runs the hold/acknowledgement contract (see `emitBargeIn`).
    ///  - **Socket already closed** (the usual short answer: `done` arrived while buffered audio
    ///    was still playing) → keep the pending report via the buffered-playback record, so the
    ///    next cloud turn's auth frame carries it. The report survives locally handled requests
    ///    and is dropped on conversation abandonment by the existing report machinery.
    ///
    /// No-op when no cloud turn owns audible output: local answers are not this contract's
    /// subject, and a silent sink must make the engine's onset callback free.
    @MainActor
    /// - Parameter captureEpoch: the epoch of the speech in progress, recorded against the
    ///   turn this onset interrupts, so an utterance that later completes from the same capture
    ///   can be identified if the interrupted turn reports its own failure (first report wins).
    func stopOutputForSpeechOnset(captureEpoch: UInt64? = nil) {
        guard let owner = playbackOwner, audioPlayer.hasOutstandingOutput else { return }
        if let socket = activeResultSocket,
           let ownerToken = activeResultSocketOwner, ownerToken === owner,
           !socket.isTurnFinished {
            // PATH 1 — the turn socket is still open. Close effects and send the frame now,
            // mirroring `interruptPriorTurn`'s ordering: effects close at the ATTEMPT.
            activeResultSocketOwner?.closeEffects()
            if interruptionState.claimInterruptEmission(forRequestId: socket.requestId) {
                onsetInterruptedRequestId = socket.requestId
                if let client = resultSendClient {
                    onsetSendTask = Task { @MainActor in
                        let report = await client.sendInterrupt(
                            requestId: socket.requestId,
                            playbackPositionMs: nil,
                            via: socket
                        )
                        if report == .undelivered {
                            interruptionState.releaseUnsentHold(forRequestId: socket.requestId)
                        }
                        return report
                    }
                } else {
                    onsetSendTask = Task<CloudRouteClient.AppOperationResultSendReport, Never> {
                        .undelivered
                    }
                    interruptionState.releaseUnsentHold(forRequestId: socket.requestId)
                }
            }
        } else if let buffered = interruptionState.takeBufferedPlayback(ifOwnedBy: owner) {
            // PATH 2 — the turn settled (`done` with audio still playing) and its playback record
            // is bound to the owner this sink still plays. Same creation the successor path uses.
            interruptionState.recordPendingReport(
                CloudInterruptionState.PendingReport(
                    requestId: buffered.requestId,
                    playbackPositionMs: buffered.playbackPositionMs,
                    conversationId: buffered.conversationId
                )
            )
            FileLog.shared.addMessage(
                "[VoicePipeline] speech onset over buffered playback of turn \(buffered.requestId) "
                + "— output stopped at onset, report queued for the next authentication frame"
            )
        }
        // THE STOP ITSELF, on every audible path: the answer goes quiet at onset even when neither
        // reporting branch applied (no live socket, no buffered record — e.g. audio draining from
        // a turn whose report machinery has already been consumed). Retirement identity on the
        // OWNER's token, the same transfer the successor path performs.
        let retireEpoch = audioPlayer.cancel()
        if owner.capturedRetireEpoch == nil { owner.capturedRetireEpoch = retireEpoch }
    }

    /// THE eager barge-IN STEP. Called by the service at INPUT admission, ahead of its serial
    /// routing chain.
    ///
    /// WHY IT MUST BE EAGER (spec e38a790a, reviewer bea7a291): the contract requires the interrupt
    /// while the prior socket remains open (`9e309cc1` → Interruption). Routing inputs run through
    /// a serial chain, so this turn's dispatch cannot run until the predecessor has finished — by
    /// which time its socket is closed and the interrupt is useless or refused. The interruption
    /// must therefore be triggered at admission, while the predecessor is still live. Only the
    /// INTERRUPTION steps move here: classification and execution stay serial, and the retained
    /// follow-up is still submitted only by the acknowledgement, through normal admission checks.
    ///
    /// Returns the turn this utterance interrupted, so the caller can pass it through; nil means
    /// "not a barge-in" (no live predecessor, or already claimed). Idempotent and safe to call from
    /// concurrent inputs: `claimInterruptEmission` admits exactly one claimant per predecessor, and
    /// `hold` refuses a second hold for a different turn.
    @discardableResult
    @MainActor
    func emitBargeIn(
        request: String,
        utteranceId: String?,
        origin: Int?,
        selection: CloudConversationSelection? = nil,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        translationKind: TranslationKind? = nil,
        latency: LatencyHandle = LatencyHandle(),
        validatingEpoch: UInt64? = nil,
        isEpochStillCurrent: (@Sendable (UInt64) -> Bool)? = nil
    ) async -> String? {
        guard let utteranceId else { return nil }
        // A PRE-EXISTING binding is not retention (regression caught by the
        // ServiceSelectionProvenance queued-input controls). `interruptedRequestIdForUtterance` is
        // keyed by utterance id, and two DISTINCT turns may legitimately reuse one. Returning the
        // old binding made the second turn believe it had been retained by an interruption that had
        // already resolved, so it handed its execution to a bridge that would never submit it and
        // the turn was silently lost. Retention for this call therefore means exactly one thing:
        // the claim below, made against a LIVE predecessor.
        //
        // A genuine second eager call for the SAME capture cannot reach here — the eager step runs
        // once per admission — so nothing is lost by not short-circuiting on the stored binding.
        // A TURN cannot interrupt itself. If the live predecessor carries the SAME identity as the
        // incoming capture, this is not a barge-in: it is the same admitted utterance (a repeated
        // dispatch, or a follow-up reconstructed from the same capture) meeting its own turn. The
        // ServiceSelectionProvenance queued-input controls drive exactly this shape, and treating it
        // as a barge-in made the successor hand its execution to a bridge that would never submit
        // it, silently losing the turn.
        guard activeResultSocket?.requestId != utteranceId else { return nil }
        // THE EAGER FENCE, ON THE SINK'S MAIN ACTOR: the service
        // checked staleness before hopping here, but a wake between that check and this one
        // leaves the capture epoch current while the fence is live. Recheck BEFORE the claim,
        // the hold, or any audio stop: a fenced utterance retains nothing.
        if let origin,
           admittedWorkAuthority?()?.isStaleBySupersession(utteranceId, origin) == true {
            FileLog.shared.addMessage(
                "[VoicePipeline] eager barge-in dropped for a wake-superseded utterance — \(utteranceId ?? "-")"
            )
            return nil
        }
        guard let priorRequestId = activeResultSocket?.requestId,
              (activeResultSocketOwner.map { !$0.isCancelled }) ?? false else {
            return nil
        }
        // FIRST REPORT WINS: the interrupted turn already rendered its own error, so no second
        // interrupt frame goes out for an answer the user has already heard fail.
        if interruptionState.errorAlreadyReported(forRequestId: priorRequestId) {
            FileLog.shared.addMessage(
                "[VoicePipeline] barge-in dropped - the interrupted turn \(priorRequestId) "
                + "already reported its own error"
            )
            return nil
        }
        // An ONSET barge-in may already have claimed the emission for this predecessor (its stop
        // ran while the user was still speaking, before recognition). The frame exists; what is
        // missing is THIS utterance's hold and acknowledgement contract, which must still run —
        // refusing here would submit the interrupting utterance as an ordinary turn while the
        // server still holds the interrupted one. Same guards as the claim: once the turn is
        // resolved (terminal or refusal) the whole interruption is over and this is not one.
        let onsetAlreadyEmitted = interruptionState.interruptAlreadyEmitted(forRequestId: priorRequestId)
        if !onsetAlreadyEmitted {
            guard interruptionState.claimInterruptEmission(forRequestId: priorRequestId) else {
                return nil
            }
        }
        guard interruptionState.hold(
            request: request,
            utteranceId: utteranceId,
            origin: origin,
            selection: selection,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            translationKind: translationKind,
            latency: latency,
            forRequestId: priorRequestId
        ) else {
            // A different turn is already holding a follow-up: the contract allows exactly one
            // retained follow-up, so this utterance must not displace it.
            return nil
        }
        // THE INPUT'S OWN WINDOW IS REVALIDATED AT THE EFFECT BOUNDARY (reviewer c38ff4ba item 3).
        //
        // The caller checked `epoch` before the main-actor hop into this function, and awaits sit
        // between that check and the send. Testing the PRIOR socket/token here would answer a
        // different question — "is the turn being interrupted still live?" — and would let a stale
        // capture interrupt a perfectly valid turn: a service stop/restart in that window ends
        // THIS input's capture while the predecessor remains live. The only correct question at
        // the effect boundary is whether the window that admitted this input is still current,
        // asked of the service, immediately before the frame leaves.
        if let validatingEpoch, let isEpochStillCurrent, !isEpochStillCurrent(validatingEpoch) {
            interruptionState.releaseUnsentHold(forRequestId: priorRequestId)
            FileLog.shared.addMessage(
                "[VoicePipeline] capture window ended before the interrupt send for turn "
                + "\(priorRequestId) — utterance \(utteranceId) suppressed, nothing interrupted"
            )
            return nil
        }
        guard activeResultSocket?.requestId == priorRequestId else {
            interruptionState.releaseUnsentHold(forRequestId: priorRequestId)
            FileLog.shared.addMessage(
                "[VoicePipeline] interruption ownership lost before the send for turn "
                + "\(priorRequestId) — utterance \(utteranceId) suppressed, nothing interrupted"
            )
            return nil
        }
        // STOP local output immediately — before the send, and long before any wait. The contract
        // says the client stops output and clears buffered answer audio immediately on barge-in.
        _ = audioPlayer.cancel()
        switch await interruptPriorTurn(forRequestId: priorRequestId) {
        case .abandoned:
            // Nothing of the predecessor was submitted, so there is nothing to interrupt and no
            // history to correct. Returning nil says so: this utterance is not a follow-up held
            // for an interruption, and the caller routes it as an ordinary new turn.
            return nil
        case .interruptSent(.undelivered):
            // The interruption already claimed this input. A matching done may have handed it
            // to the bridge while the send was suspended; otherwise failed-send cleanup discards
            // it. Neither disposition returns execution ownership to the queued input link.
            FileLog.shared.addMessage(
                "[VoicePipeline] interrupt undelivered for turn \(priorRequestId) — "
                + "queued link \(utteranceId) retired; interruption settlement owns its disposition"
            )
            return priorRequestId
        case .interruptSent(.submitted):
            FileLog.shared.addMessage(
                "[VoicePipeline] barge-in emitted eagerly for turn \(priorRequestId) from "
                + "utterance \(utteranceId)"
            )
            return priorRequestId
        }
    }

    /// Take the follow-up released by an interruption acknowledgement. Read-and-clear, so the
    /// submitter submits it exactly once.
    @MainActor
    func takeReleasedInterruptionFollowUp() -> CloudInterruptionState.ReleasedFollowUp? {
        let released = pendingFollowUpSubmission
        pendingFollowUpSubmission = nil
        return released
    }

    /// The consumer surface also fires (generic, transport-less contexts).
    private func reportResult(
        _ result: OperationResult,
        operationId: String?,
        capabilityVersion: String?
    ) async {
        guard let operationId, let socket = activeResultSocket else { return }
        guard let frame = AppOperationResultFrame(
            operationId: operationId,
            outcome: result.outcome,
            reason: result.reason
        ) else { return }
        _ = capabilityVersion // validated at the gate; rides the action frame, not the result
        // AWAITED inside the turn loop: a fire-and-forget Task can be scheduled after the turn's
        // socket closed, turning a deliverable result into a spurious undelivered (measured).
        guard let client = resultSendClient else {
            return
        }
        let report = await client.sendOperationResult(frame, via: socket)
    }

    /// The live typed playback state, captured at settlement (fresh executions only — replay
    /// answers from the journal's stored state).
    private func currentPlaybackState() -> [String: CloudRouteJSONValue] {
        [
            "position_seconds": .int(playbackPositionMs() / 1000),
            "playing": .bool(playbackSink.isPlaying),
        ]
    }

    /// Sends a RECORDED result: the journal's settled outcome and state, byte-for-byte the fact
    /// this client settled — not a reconstruction.
    private func reportRecorded(
        _ recorded: OperationResult,
        operationId: String,
        capabilityVersion: String?
    ) async {
        guard let socket = activeResultSocket,
              let frame = AppOperationResultFrame(
                operationId: operationId,
                outcome: recorded.outcome,
                reason: recorded.reason,
                state: recorded.state
              ) else { return }
        await reportFrame(frame, capabilityVersion: capabilityVersion)
    }

    private func reportFrame(_ frame: AppOperationResultFrame?, capabilityVersion: String?) async {
        _ = capabilityVersion // validated at the gate; rides the action frame, not the result
        guard let frame else { return }
        guard let client = resultSendClient else { return }
        guard let socket = activeResultSocket else { return }
        _ = await client.sendOperationResult(frame, via: socket)
    }

    private func capturePreActionPosition(referenceMs: Int64) {
        let previous = playbackPositionMs()
        preQuotePositionMs = previous
        cloudPlaybackContextState.record(
            referencePositionMs: referenceMs,
            previousReferencePositionMs: previous
        )
    }

    /// Records that a reference-time seek could not be mapped to playback time.
    ///
    /// The unavailable mapping is the operation's outcome: no position was changed, and the
    /// reason the server is told is that this client cannot convert the target — not that it
    /// sought somewhere arbitrary.
    private func recordReferenceSeekUnavailable(referenceMs: Int64) {
        unavailableReferenceSeek = OperationResult.nonSuccess(
            .refused,
            reason: OperationReason.referenceMappingUnavailable
        )
    }

    /// The most recent unavailable-reference-seek outcome, consumed by the executor.
    private(set) var unavailableReferenceSeek: OperationResult?

    /// Production surface for every recorded non-success outcome (see
    /// `CloudOperationResultConsuming`). Optional: a sink without a transport still records.
    private var operationResultConsumer: CloudOperationResultConsuming?

    /// This turn's bound result socket (nil between turns). Sends via it are bound to the
    /// original registration — late results from a superseded turn never ride a successor.
    /// Retired on owner cancellation by the owning task's own cancellation handler, so no
    /// suspension point needs to be reached.
    /// Read-only test seam: the socket whose lifetime the current turn owns (nil between turns).
    var currentTurnResultSocketForTesting: AppOperationResultSocket? { activeResultSocket }

    /// ONE fact, stored once: which turn owns which socket and client. A barge-in reads this to
    /// learn what it is interrupting, so the three may never drift apart — they are set together
    /// where the turn publishes its socket and cleared together, identity-guarded, when it ends.
    private struct ResultSocketBinding {
        let socket: AppOperationResultSocket
        let owner: CloudTurnToken
        let client: CloudRouteClient
    }
    private var activeResultBinding: ResultSocketBinding?
    private var activeResultSocket: AppOperationResultSocket? { activeResultBinding?.socket }
    private var activeResultSocketOwner: CloudTurnToken? { activeResultBinding?.owner }
    /// The follow-up released by an interruption acknowledgement, waiting to be submitted on its
    /// own socket. Read-and-clear by the submitter so it is submitted exactly once.
    @MainActor private(set) var pendingFollowUpSubmission: CloudInterruptionState.ReleasedFollowUp?

    /// Exactly-once records for server-identified operations.
    /// Nil = this sink has no journal (assembly wires the durable store).
    private var operationJournal: OperationJournal?

    /// The client this turn routed on result sends ride the SAME client/socket.
    private var resultSendClient: CloudRouteClient? { activeResultBinding?.client }

    /// Capture the current playback position before a relative seek so that a
    /// subsequent "go back to where I was" restores the correct place. The
    /// recovery contract (PR 59, cloud-seek-relative) requires this for all
    /// relative seeks — not just `seek_to` / `play_quote`.
    private func capturePreActionPositionForRelativeSeek() {
        let previous = playbackPositionMs()
        preQuotePositionMs = previous
    }

    /// Resolve seek direction when a relative seek arrives.
    ///
    /// Per the recovery contract: the delta's sign is authoritative when a
    /// delta is present; `direction` decides only when it is absent. A request
    /// that stated neither takes the app's default forward interval.
    private func seekDirectionOf(delta: Int?, declared: String?) -> SeekDirection {
        if let delta {
            return delta < 0 ? .backward : .forward
        }
        if declared == "backward" { return .backward }
        if declared == "forward" { return .forward }
        return .forward // default: app's configurable interval
    }

    /// Seeks to an absolute position in SINK time — the ordinary form, no mapping involved.
    ///
    /// Signed values are allowed: the duration-aware sink overload resolves a negative
    /// position as an offset back from the episode end, matching how the local path behaves.
    private func seekToSinkSeconds(_ seconds: Int64) {
        cancelPendingSeekCorrection(reason: "superseded by another moving action")
        let durationSeconds = Int(playbackManager?.duration.rounded() ?? 0)
        _ = playbackSink.seekTo(positionSeconds: Int(seconds), episodeDurationSeconds: durationSeconds)
    }

    private func recordSeekRejection(_ result: OperationResult) {
        lastSeekRejection = result
        operationResultConsumer?.consume(result, context: "seek/parameters")
    }

    /// The most recent malformed-seek rejection, consumed by the executor.
    @MainActor private(set) var lastSeekRejection: OperationResult?

    /// REAL PRECONDITION (review 5295572f): the system seek wrapper early-returns when no
    /// episode is current, and its silent response would dress "nothing happened" as success.
    /// A position-changing operation REQUIRES a current episode with a duration; without one the
    /// honest durable outcome is refused (stale precondition of current state), not a success.
    private var currentEpisodePrecondition: OperationResult? {
        // EXPLICIT AVAILABILITY (review fa03b7f9), not duration: PlaybackManager.play/seek
        // early-return on no current episode, and their silent wrappers would dress "nothing
        // happened" as success. The injected closure is the test seam; production consults the
        // manager's own current-episode state. Applies to every position-changing form INCLUDING
        // the reference-target seek and RESUME (play early-returns the same way).
        // PRODUCTION source (review 0846e993): the manager's REAL current-episode state — an
        // EXISTING episode with unknown/zero duration is present, not absent. Duration is not
        // availability.
        let availabilitySource = episodeAvailable.map { $0() }
            ?? playbackManager.map { $0.currentEpisode != nil }
        // No source at all (injection-only configuration): no evidence the precondition FAILED.
        if let available = availabilitySource, !available {
            return OperationResult.nonSuccess(.refused, reason: OperationReason.stalePrecondition)
        }
        return nil
    }

    private func seekToReference(_ referenceMs: Int64, allowsCorrection: Bool) -> OperationResult? {
        let referenceSeconds = Double(referenceMs) / 1000.0
        // COVERAGE is asked of the bracketing anchors, not of the reverse map: the map
        // extrapolates past its last anchor, so an ad-shifted target already seen would otherwise
        // read as mapped and be sought at an assumed position — exactly the case the correction
        // exists for. A mapping that cannot answer the bracketing question is
        // treated as uncovered, so the seek estimates and corrects rather than silently trusting
        // an unverifiable position.
        let playbackSeconds = fingerprintMapper.isBracketedReference(referenceSeconds)
            ? fingerprintMapper.playbackTime(forReferenceTime: referenceSeconds)
            : nil
        guard let playbackSeconds else {
            // UNCOVERED TARGET: only a `seek_to` corrects (timeline-alignment.md § Action
            // position conversion) — it seeks the ESTIMATE, the target plus the mapping's
            // observed offset at the nearest covered point before it (the ads already seen),
            // or the target as-is with no mapping, and corrects after matching converges
            // there. The action is executed, not refused: the spoken answer does not wait for
            // the corrections. A `play_quote` shares only the conversion path — an uncovered
            // quote stays a refusal, with no position moved.
            if allowsCorrection {
                startSeekCorrection(targetReferenceMs: referenceMs, referenceSeconds: referenceSeconds)
                return nil
            }
            recordReferenceSeekUnavailable(referenceMs: referenceMs)
            return unavailableReferenceSeek
        }
        let seconds = Int(playbackSeconds.rounded())
        // A MOVING action supersedes any correction a previous action had pending — but only
        // here, where playback actually moves: a refused `play_quote` moved nothing and must
        // not scrap an earlier action's session.
        cancelPendingSeekCorrection(reason: "superseded by another moving action")
        // Negative positionSeconds is an offset back from the episode end.
        // Use the duration-aware overload so the sink resolves and bounds it.
        let durationSeconds = Int(playbackManager?.duration.rounded() ?? 0)
        _ = playbackSink.seekTo(positionSeconds: seconds, episodeDurationSeconds: durationSeconds)
        return nil
    }

    // MARK: Seek correction (timeline-alignment.md § Action position conversion)

    /// Seeks to the estimate for an uncovered reference target and opens a correction session:
    /// keep matching at the new spot; once the mapping converges, compare the matched reference
    /// position with the target and seek by the difference if it is over 3 seconds — at most
    /// twice. Any later playback change the sink did not command cancels the session.
    private func startSeekCorrection(targetReferenceMs: Int64, referenceSeconds: Double) {
        // The estimate seek MOVES playback, so it supersedes any correction a previous action
        // in this turn had pending.
        cancelPendingSeekCorrection(reason: "superseded by another moving action")
        let offset = fingerprintMapper.observedOffsetSeconds(beforeReferenceTime: referenceSeconds) ?? 0
        let rawEstimateSeconds = Int((referenceSeconds + offset).rounded())
        let durationSeconds = Int(playbackManager?.duration.rounded() ?? 0)
        // A negative reference target (an offset back from the end) or a negative estimate can
        // land before the episode start; the duration-aware seekTo reinterprets a negative
        // value as an offset back from the END, which would jump the listener near the end.
        // Clamp to the start instead. A negative TARGET is unreachable, so
        // there is no correction to open: the plain seek is the whole answer. A merely negative
        // ESTIMATE (the target itself is positive) keeps its session — matching may still pull
        // the correction toward it.
        let estimateSeconds = max(rawEstimateSeconds, 0)
        let sessionStart = seekCorrectionNow()
        // The session is opened BEFORE the estimate seek issues: the real path posts the seek
        // event synchronously from inside that call, while `ownSeekInFlight` is set.
        if referenceSeconds >= 0 {
            pendingSeekCorrection = PendingSeekCorrection(
                targetReferenceMs: targetReferenceMs,
                correctionsRemaining: 2,
                expectedPlaybackSeconds: Double(estimateSeconds),
                lastSeekLanding: Double(estimateSeconds),
                capAnchorSeconds: sessionStart,
                playingSeconds: 0,
                lastTickAt: sessionStart,
                episodeId: currentSeekCorrectionEpisodeId()
            )
        }
        dispatchPrecondition(condition: .onQueue(.main))
        ownSeekInFlight = true
        _ = playbackSink.seekTo(positionSeconds: estimateSeconds, episodeDurationSeconds: durationSeconds)
        ownSeekInFlight = false
        if referenceSeconds < 0 { return }
        scheduleNextCorrectionTick()
        FileLog.shared.addMessage(
            "[VoicePipeline] reference seek \(Int(referenceSeconds * 1000))ms uncovered — "
            + "estimate \(estimateSeconds)s, corrections pending"
        )
    }

    /// One correction poll. Runs on the production timer; tests drive it directly.
    func pollSeekCorrection() {
        guard var pending = pendingSeekCorrection else { return }
        let now = seekCorrectionNow()
        let nowSeconds = Double(playbackPositionMs()) / 1000.0
        // The window measures PLAYING time, not wall-clock time: the sink holds episode
        // playback paused for the rest of the turn's answer, and matching cannot converge
        // while paused — so a paused interval must not spend the budget.
        // An interval during which the head advanced counts in full; a paused one does not.
        if nowSeconds > pending.expectedPlaybackSeconds {
            pending.playingSeconds += now - pending.lastTickAt
        }
        pending.lastTickAt = now
        // The window is measured on the session clock, never by counting ticks: a delayed
        // timer must not stretch it.
        if pending.playingSeconds >= seekCorrectionWindowSeconds {
            cancelPendingSeekCorrection(reason: "correction window expired")
            return
        }
        // While the answer hold is still ACTIVE the cap cannot run out: the cap counts from
        // the hold's release, so the anchor keeps moving with the clock until then. Without
        // this, one long answer (> 120 s) exhausts the session before playback resumes.
        if didAutoPause && wasPlayingBeforeHold {
            pending.capAnchorSeconds = now
        }
        // The playing-time window alone could leave a seek issued while the episode is paused
        // polling forever: a paused head never spends the budget. A wall-clock cap on the
        // session's total age ends it regardless.
        if now - pending.capAnchorSeconds >= seekCorrectionSessionMaxSeconds {
            cancelPendingSeekCorrection(reason: "correction session expired")
            return
        }
        // An episode change cancels: a correction must never seek a different episode.
        if pending.episodeId != currentSeekCorrectionEpisodeId() {
            cancelPendingSeekCorrection(reason: "episode changed")
            return
        }
        // A playback change the sink did not command is detected by EVENT, not by guessing
        // from the head position: every user position change funnels through
        // `PlaybackManager.seekTo`, which posts `playbackSeekPerformed` (see
        // `handlePlaybackSeekEvent`). Ordinary playback — at any rate, however late a tick
        // fires — never looks like a discontinuity here, so only `expectedPlaybackSeconds`
        // tracking for the playing-time window remains.
        pending.expectedPlaybackSeconds = nowSeconds
        pendingSeekCorrection = pending
        if let matched = fingerprintMapper.matchedReferenceTime(forPlaybackTime: nowSeconds) {

            // POSITION RULE (plan step 2): the mapped target is `T = p + (target − r)`. Seek
            // only when T lands MORE than 3 s before where this action's last seek landed
            // (overshoot — we sought past it) or MORE than 3 s after the current head (still
            // ahead — we stopped short). A T in between means playback reached the target on
            // its own between the seek and convergence. No elapsed-time term: how long the
            // convergence took says nothing about where the target is.
            let mappedTarget = nowSeconds + Double(pending.targetReferenceMs) / 1000.0 - matched
            let overshot = mappedTarget < pending.lastSeekLanding - 3
            let stillAhead = mappedTarget > nowSeconds + 3
            guard overshot || stillAhead else {
                // Playback reached the target on its own between the seek and convergence.
                cancelPendingSeekCorrection(reason: "target reached without correction")
                return
            }
            guard pending.correctionsRemaining > 0 else {
                // Two corrections used: stay where playback is.
                cancelPendingSeekCorrection(reason: "corrections exhausted")
                return
            }
            let rawDestination = Int(mappedTarget.rounded())
            // Lower-bound clamp only: PlaybackManagerSink.seekTo bounds the result against
            // the real episode duration, but a negative value there means an offset back
            // from the END, so never hand it one.
            let destination = max(rawDestination, 0)
            let durationSeconds = Int(playbackManager?.duration.rounded() ?? 0)
            // `ownSeekInFlight` covers exactly the call: the real path posts the seek event
            // synchronously from inside it.
            dispatchPrecondition(condition: .onQueue(.main))
            ownSeekInFlight = true
            _ = playbackSink.seekTo(positionSeconds: destination, episodeDurationSeconds: durationSeconds)
            ownSeekInFlight = false
            // The seek call may have led to a cancellation elsewhere (a user seek in the
            // same instant): re-read the session, never write back through the stale copy,
            // and never leave a timer running without a session.
            guard var session = pendingSeekCorrection else { return }
            session.correctionsRemaining -= 1
            session.expectedPlaybackSeconds = Double(destination)
            session.lastSeekLanding = Double(destination)
            pendingSeekCorrection = session
            return
        }
        // Not on matched content yet: keep matching at the new spot. The session's single
        // repeating timer keeps firing; no new timer is created per poll.
    }

    private func currentSeekCorrectionEpisodeId() -> String? {
        if let source = seekCorrectionEpisodeId { return source() }
        return playbackManager?.currentEpisode?.uuid
    }

    /// Opens the session's ONE repeating tick timer. Called only when a correction session
    /// starts; polls never reschedule.
    private func scheduleNextCorrectionTick() {
        guard let scheduler = seekCorrectionScheduler else { return }
        stopCorrectionTickTimer()
        correctionTickToken = scheduler(seekCorrectionTickInterval) { [weak self] in
            guard let self else { return }
            Task { @MainActor in self.pollSeekCorrection() }
        }
    }

    private func stopCorrectionTickTimer() {
        if let canceller = seekCorrectionTickCanceller {
            canceller(correctionTickToken)
        } else if let timer = correctionTickToken as? Timer {
            timer.invalidate()
        }
        correctionTickToken = nil
    }

    /// THE user-seek surface: every position change funnels through `PlaybackManager.seekTo`,
    /// which posts `playbackSeekPerformed` synchronously on main — scrubber, skip buttons,
    /// chapter jumps, remote commands (lock screen, CarPlay, Bluetooth), Watch, bookmarks,
    /// shortcuts, and sync. Events arriving while the sink's own seek is in flight are its
    /// own; every other event is a real user seek and cancels the pending correction.
    private func handlePlaybackSeekEvent(targetSeconds: TimeInterval) {
        guard pendingSeekCorrection != nil else { return }
        if ownSeekInFlight { return }
        cancelPendingSeekCorrection(reason: "superseded by a user seek")
    }

    deinit {
        if let seekEventObserver {
            NotificationCenter.default.removeObserver(seekEventObserver)
        }
    }

    private func cancelPendingSeekCorrection(reason: String) {
        guard pendingSeekCorrection != nil else { return }
        pendingSeekCorrection = nil
        stopCorrectionTickTimer()
        FileLog.shared.addMessage("[VoicePipeline] seek correction ended: \(reason)")
    }
}

// MARK: - CloudAudioPlayer.Delegate

extension CloudRouteSink {
    func audioPlayerDidStartPlaying() {
        // Audio started — the sink doesn't need to react; the player
        // already managed the AVAudioEngine and playbackSink ducking
        // is handled by the sink's own pause/resume on action events.
    }

    func audioPlayerDidPause() {
        // Audio paused due to buffer underrun — the sink doesn't need
        // to react; the player will resume automatically when new
        // frames arrive.
    }

    func audioPlayerDidTakeFirstAudible(at instant: Double) {
        writeHeldLatencyRecord(firstAudible: instant)
    }

    func audioPlayerDidFailPlayback(droppedFrameCount: Int) {
        // The turn's buffered answer was dropped because the audio engine never started.
        // The held latency record is stamped and written as it stands (no first audible —
        // there was none), so a failed answer is countable from the records and the turn's
        // playback state is never left waiting for audio that will not come. The hold
        // release itself still rides `audioPlayerDidStop`, which fires when the drain
        // quiesces after this drop.
        FileLog.shared.addMessage(
            "[VoicePipeline] cloud playback FAILED — audio engine never started, "
            + "\(droppedFrameCount) frame(s) of the turn's answer discarded")
        // STAMP the record for this turn whether or not one is held yet: the usual failure
        // lands mid-stream, before `done` holds anything, and the terminal's emission must
        // carry it. A held record is written EARLY here (the answer ends as a failure; it
        // will never become audible), with the same once-only emit guard the terminal uses.
        latencyPlaybackFailureStamp?(droppedFrameCount)
        if let held = heldLatencyRecord {
            heldLatencyRecord = nil
            heldLatencyDrainEpoch = nil
            held(nil)
        }
    }

    func audioPlayerDidStop(drainEpoch: Int) {
        // Playback settled with nothing marked for a record still held: it is written as it
        // stands (absent), exactly once - but only by the stop for ITS drain or a later one.
        if let heldEpoch = heldLatencyDrainEpoch, drainEpoch >= heldEpoch {
            writeHeldLatencyRecord(firstAudible: nil)
        }
        // A rolled-back admission's hold releases exactly here: the stop it was waiting on
        // has confirmed (epoch identity, monotonic), so the output it covered is quiescent
        // and the window's allowance may be re-armed by THIS end — never earlier.
        if let pending = pendingHoldRelease, drainEpoch >= pending.epoch {
            pendingHoldRelease = nil
            if heldPlaybackToken === pending.hold {
                heldPlaybackToken = nil
                // End THIS hold explicitly (restoreTransientAudioState only ends what is still
                // in heldPlaybackToken), then run the FULL transient restore (review 9a093876):
                // the rolled-back turn inherited the host's auto-pause responsibility at the
                // transfer, so the confirmation must resume the inherited pause — exactly once,
                // guarded by the same flags as every other restore.
                onGracePlaybackHoldEnd?(pending.hold)
                restoreTransientAudioState(owning: nil)
            }
        }

        // The player has drained its buffer and stopped output. This is when a
        // hold taken for the turn may be released, so the answer is not played
        // over the resumed episode, and the turn's held state stays consistent
        // even though the sink has already returned to its caller.
        //
        // OWNERSHIP: act only for the turn that DEFERRED. A successor that inherited the hold has
        // already taken it over (it keeps `didAutoPause`), so once ownership moves on, a
        // notification belonging to the earlier turn must not release the newer turn's hold. The
        // inherited transfer itself is unchanged — a turn restores the hold it is RESPONSIBLE for,
        // which is the one it took, or the predecessor's when its own begin was refused.
        guard let deferred = restoreHeldForPlayerDrain else { return }
        // The notification must belong to the drain this turn is waiting on. A foreign drain's
        // notification is rejected on its own identity, and the record is LEFT intact so the turn
        // that does own it is not robbed of its restoration.
        // MONOTONIC QUIESCENCE PROOF for the DEFERRAL RELEASE (review 9a093876): the claimed
        // drain epoch (the turn's finish()) and the epoch the runner actually stopped (a later
        // retire-cancel can shed the drain) differ, but any CONFIRMED stop at or after the
        // claimed epoch proves the output quiesced — the exact-identity rule governs
        // CONFIRMATION records, not this restore.
        guard drainEpoch >= deferred.drainEpoch else {
            return
        }
        // ...and the deferring turn must still own the release.
        guard activeTurn == nil || activeTurn === deferred.owner else {
            return
        }
        restoreHeldForPlayerDrain = nil
        // THE PRODUCTION DRAIN PATH (reviewer c38ff4ba item 4). Until now nothing in production
        // ever cleared the buffered-playback binding: a test called it directly, so the "audio
        // drained on its own owes nothing" claim had no production witness. The confirmed drain
        // IS that moment — the turn has finished and its output quiesced — so a later successor
        // must not find a stale binding and report an interruption of audio nobody stopped.
        interruptionState.clearBufferedPlaybackOwner(ifOwnedBy: deferred.owner)
        restoreTransientAudioState(owning: deferred.owner.acquiredHold)
    }
}


/// Call-scoped flag the authentication-send gate sets when it refuses a turn: the producer
/// returned without committing anything, so the sink must not run the turn's consumer side
/// (bindings, cancel flags, audio cleanup) that a successor turn may already own.
private final class BoundaryRefusalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false

    func mark() {
        lock.lock(); refused = true; lock.unlock()
    }

    var marked: Bool {
        lock.lock(); defer { lock.unlock() }
        return refused
    }
}
