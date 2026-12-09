import Foundation

/// Client-side interruption state (`docs/specs/cloud-assistant.md` → Interruption, pinned
/// `9e309cc1`).
///
/// The contract requires the client to hold, across a turn boundary, two things:
///
///   * **the retained follow-up** — the complete interrupting utterance, held until the PRIOR turn
///     reaches a terminal acknowledgement, then submitted ONCE on its own socket; and
///   * **the pending interruption report** — `{"request_id", "playback_position_ms"}`, attached to
///     the next turn's authentication frame so the server can correct already-settled history
///     before assembling model input.
///
/// Both orderings are reachable and they resolve differently:
///
///   * **acknowledgement first** (`done` for the interrupted turn, even with `completed`) — the
///     follow-up is released for submission exactly once, and the report is retained;
///   * **refusal first** (a pre-terminal `invalid_request` on that turn) — the follow-up is
///     DISCARDED, the report is retained, and nothing is submitted.
///
/// REQUEST BINDING IS THE CENTRAL INVARIANT. Every transition here names the interrupted turn, and
/// a terminal for any OTHER turn is ignored. An earlier version released the hold for whatever
/// terminal arrived while something was held, which let an unrelated turn's `done` authorise a
/// follow-up the user had addressed to the interrupted one (reviewer ff00457c item 2). The bound
/// id is `interruptedRequestId`, set by `hold` and never inferred from "something is pending".
///
/// SEQUENTIAL INTERRUPTIONS. Resolving one interruption must not lock out the next: the resolved
/// ids live in `resolved` and are consulted per turn, rather than a single "released" slot that
/// stayed set forever and made `claimInterruptEmission` refuse every later turn (reviewer item 3).
///
/// REPORT DURABILITY. `takePendingReport` does NOT clear. The report survives until it is either
/// ACKNOWLEDGED as attached to a turn that reached the server (`confirmReportAttached`) or the
/// conversation is abandoned. An earlier version cleared on take, so a connection or token failure
/// before the frame left destroyed the correction with no way to recover it (reviewer item 4).
///
/// Thread-safety: one lock for every transition. The type is a plain class rather than an actor
/// because the sink's turn loop is not async-isolated from it at every call site, and a suspended
/// await between "read the follow-up" and "submit it" is exactly where a second submit must lose.
final class CloudInterruptionState: @unchecked Sendable {
    /// The pending report attached to the next turn's auth frame.
    ///
    /// Carries no playback position until one is measured: the contract makes
    /// `playback_position_ms` optional and calls it untrusted reported progress, so an absent
    /// measurement is omitted rather than guessed.
    struct PendingReport: Equatable {
        let requestId: String
        let playbackPositionMs: Int64?
        /// The conversation whose settled history this report corrects. A report is valid only
        /// inside ITS conversation; abandoning that conversation discards it.
        var conversationId: String?
    }

    /// A follow-up released for submission.
    /// A settled turn whose audio was still playing when its socket closed.
    ///
    /// The interruption contract owes the server the fact that the user heard only part of the
    /// answer. That becomes true only if a LATER turn actually stops the playback, so the turn
    /// that owns the buffered audio is recorded here and the report is created at the stop.
    struct BufferedPlayback {
        let requestId: String
        let playbackPositionMs: Int64?
        let conversationId: String?
        /// Identity of the token whose audio is outstanding, so a report is only produced for the
        /// playback that was actually interrupted.
        let owner: AnyObject
    }

    struct ReleasedFollowUp: Equatable {
        let request: String
        let utteranceId: String
        let origin: Int?
        /// The selection this capture was ADMITTED under, carried so the follow-up submitter
        /// dispatches the same complete input rather than reconstructing one with a live default
        /// (reviewer ca629c34 / b36c8ab1: preserve provenance across the hand-off).
        let selection: CloudConversationSelection?
        /// The ORIGINAL capture's source transcript and language. Selection alone does not
        /// establish complete-input preservation (reviewer b8af462e): the follow-up must dispatch
        /// the input that was admitted, including what was recognized and in which language.
        let sourceTranscript: String?
        let sourceLanguage: String?
        /// How the recognized text was produced (native / platform / backend translation), so the
        /// follow-up dispatches under the same translation regime it was admitted with.
        let translationKind: TranslationKind?
        /// The latency context the utterance was ADMITTED with (end of speech, endpoint decision).
        /// Without it the resubmitted turn writes a record with no start: its measurement would be
        /// absent for exactly the turns that were spoken over a playing answer.
        let latency: LatencyHandle
        /// The INTERRUPTED turn this follow-up was addressed to — the subject of the pending
        /// report and, with the release, the whole authority to submit.
        let interruptedRequestId: String
    }

    private struct HeldFollowUp {
        let request: String
        let selection: CloudConversationSelection?
        let sourceTranscript: String?
        let sourceLanguage: String?
        let translationKind: TranslationKind?
        let utteranceId: String
        let origin: Int?
        let latency: LatencyHandle
        /// The turn this utterance interrupts. Bound at hold time; a terminal for any other turn
        /// must not resolve it.
        let interruptedRequestId: String
    }

    private let lock = NSLock()

    /// The interrupting utterance, held while ITS interrupted turn is live.
    private var held: HeldFollowUp?
    /// The report awaiting the next turn.
    private var pendingReport: PendingReport?
    /// The turn whose interrupt has already been emitted. ONE shot per turn, and cleared as soon
    /// as that turn resolves, so a LATER turn may interrupt again.
    private var interruptSentForRequestId: String?
    /// Turns whose interruption is already resolved (released or discarded). Consulted per turn so
    /// one resolution cannot block the next interruption (reviewer item 3).
    private var resolved: Set<String> = []

    // MARK: - Emitting the interrupt (one shot per turn)

    /// Whether an `interrupt` frame should be sent for `requestId`.
    ///
    /// Returns true at most once per request id, and never for a turn already resolved. The caller
    /// sends on that turn's OPEN socket immediately: if its terminal has arrived the frame is
    /// useless (the server ignores post-terminal interrupts), which is why a resolved turn refuses.
    func claimInterruptEmission(forRequestId requestId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !resolved.contains(requestId) else { return false }
        guard interruptSentForRequestId == nil else { return false }
        guard held == nil else { return false }
        interruptSentForRequestId = requestId
        return true
    }

    /// Whether the interrupt frame for `requestId` was ALREADY emitted (an onset barge-in claimed
    /// it before recognition). The caller must skip the send but may still run the
    /// hold/acknowledgement contract — a hold taken AFTER this check does not make the frame
    /// un-emitted, so `held` is deliberately not consulted here. A resolved turn no longer counts:
    /// its interruption is over and a later "already emitted" must not authorize anything.
    func interruptAlreadyEmitted(forRequestId requestId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return interruptSentForRequestId == requestId
            && !resolved.contains(requestId)
    }

    // MARK: - Holding the follow-up

    /// Request ids of turns for which a successor EVER held a follow-up. Sticky: the hold's
    /// release (suppression or submission) does not unmark it, so the interrupted turn's own
    /// late error terminal can still see that a successor owned its failure report.
    private var everHeldForRequestIds: Set<String> = []

    /// Whether a successor held (or is holding) a follow-up waiting on THIS turn's terminal.
    /// That successor owns the failure report for the supersession - the interrupted turn's
    /// own error terminal renders nothing. A false speech onset that never became an utterance
    /// holds nothing, so the interrupted turn's error still renders.
    func wasEverHeldByASuccessor(forRequestId requestId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return everHeldForRequestIds.contains(requestId)
    }

    /// Request ids of interrupted turns whose OWN error terminal already rendered (no successor
    /// held the report, so the turn spoke for itself). FIRST REPORT WINS: a later utterance for
    /// that supersession is discarded silently and never submitted, and no second interrupt
    /// frame is sent for an answer the user has already heard fail.
    private var errorReportedRequestIds: Set<String> = []

    func markErrorReported(forRequestId requestId: String) {
        lock.lock(); defer { lock.unlock() }
        errorReportedRequestIds.insert(requestId)
    }

    func errorAlreadyReported(forRequestId requestId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return errorReportedRequestIds.contains(requestId)
    }

    /// Hold `request` as the follow-up for the interrupted turn `interruptedRequestId`.
    ///
    /// A second hold for the SAME interrupted turn replaces the first (the user may speak again
    /// while the interruption is un-acknowledged; only the latest utterance is submitted). A hold
    /// for a DIFFERENT turn is refused while one is outstanding — the contract has exactly one
    /// retained follow-up at a time, and silently swapping it would strand the earlier one.
    @discardableResult
    func hold(
        request: String,
        utteranceId: String,
        origin: Int?,
        selection: CloudConversationSelection? = nil,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        translationKind: TranslationKind? = nil,
        latency: LatencyHandle = LatencyHandle(),
        forRequestId interruptedRequestId: String
    ) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !resolved.contains(interruptedRequestId) else { return false }
        if let held, held.interruptedRequestId != interruptedRequestId { return false }
        held = HeldFollowUp(
            request: request,
            selection: selection,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            translationKind: translationKind,
            utteranceId: utteranceId,
            origin: origin,
            latency: latency,
            interruptedRequestId: interruptedRequestId
        )
        everHeldForRequestIds.insert(interruptedRequestId)
        return true
    }

    /// The INTERRUPTED turn reached its terminal: release the follow-up exactly once.
    ///
    /// Returns the follow-up on the first call for that turn and nil on every call after, so two
    /// callers racing to submit cannot both win. A terminal for any OTHER turn returns nil and
    /// changes nothing — that is the binding reviewer ff00457c item 2 required.
    @discardableResult
    func recordTerminalAcknowledgement(forRequestId requestId: String) -> ReleasedFollowUp? {
        lock.lock(); defer { lock.unlock() }
        guard let held else {
            // An interruption whose emission was CLAIMED but that never held a follow-up — an
            // ONSET barge-in claims the emission at speech onset, before recognition has routed
            // anything — must still settle when the interrupted turn's own terminal arrives.
            // Leaving the claim set after the turn is finished would refuse every later turn's
            // `claimInterruptEmission` (the claim slot is single), locking out all subsequent
            // interruptions. Only the turn's own terminal settles it, exactly like the held path.
            if interruptSentForRequestId == requestId, !resolved.contains(requestId) {
                resolved.insert(requestId)
                interruptSentForRequestId = nil
            }
            return nil
        }
        // THE BINDING: only the interrupted turn's own terminal may release its follow-up.
        guard held.interruptedRequestId == requestId else { return nil }
        guard !resolved.contains(requestId) else { return nil }
        resolved.insert(requestId)
        self.held = nil
        if interruptSentForRequestId == requestId { interruptSentForRequestId = nil }
        // The released follow-up always carries a context, so the tag survives a held utterance that
        // was admitted without one (a fresh context knows no end of speech, which is the truth).
        let latencyContext = held.latency.context ?? TurnLatencyContext()
        latencyContext.followUpHeld = true
        return ReleasedFollowUp(
            request: held.request,
            utteranceId: held.utteranceId,
            origin: held.origin,
            selection: held.selection,
            sourceTranscript: held.sourceTranscript,
            sourceLanguage: held.sourceLanguage,
            translationKind: held.translationKind,
            latency: LatencyHandle(latencyContext),
            interruptedRequestId: requestId
        )
    }

    /// The INTERRUPTED turn was refused before any terminal: discard the follow-up, retain a report
    /// naming that turn.
    ///
    /// Returns true when this call is the one that resolved it. After this nothing may submit the
    /// follow-up for that turn and a later acknowledgement cannot resurrect it.
    @discardableResult
    func recordRefusal(forRequestId requestId: String, retainingReport: PendingReport?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !resolved.contains(requestId) else { return false }
        // A refusal for a turn that neither holds a follow-up nor has an emitted interrupt is not
        // an interruption refusal at all — retain nothing, resolve nothing. (An earlier version
        // wrote the report before this test, so a refusal of an unrelated turn replaced a genuinely
        // pending report describing the turn that WAS interrupted.)
        let isInterruption = held?.interruptedRequestId == requestId
            || interruptSentForRequestId == requestId
        guard isInterruption else { return false }
        resolved.insert(requestId)
        // REFUSAL DISCARDS THE UTTERANCE: mark it suppressed so its already-enqueued turn cannot
        // reach the wire. The contract forbids submitting it after a refusal.
        if let held, held.interruptedRequestId == requestId {
            suppressedUtterances.insert(held.utteranceId)
            // The refusal DISCARDS the held utterance: its reservation is released here, exactly
            // once — the same terminal the suppression path uses.
            onFollowUpDiscarded?(held.utteranceId)
        }
        held = nil
        if interruptSentForRequestId == requestId { interruptSentForRequestId = nil }
        if let report = retainingReport {
            pendingReport = PendingReport(
                requestId: report.requestId,
                playbackPositionMs: report.playbackPositionMs,
                conversationId: report.conversationId
            )
        }
        return true
    }

    // MARK: - The pending report

    /// ABANDONING THE CONVERSATION DISCARDS THE REPORT (`cloud-assistant.md` → Interruption:
    /// "Abandoning that conversation discards the report; retained history still cannot claim the
    /// generated answer was heard"). The report annotates one conversation's prior history, so
    /// carrying it into a DIFFERENT conversation would tell the server to correct turns it never
    /// settled. A conversation change is exactly that abandonment.
    func discardPendingReport() {
        lock.lock(); defer { lock.unlock() }
        pendingReport = nil
    }

    /// The conversation the pending report belongs to, if any. Read WITHOUT consuming, so a turn
    /// can decide whether this is still the same conversation before it attaches the report.
    var pendingReportConversationId: String? {
        lock.lock(); defer { lock.unlock() }
        return pendingReport?.conversationId
    }

    /// The report to attach to a turn's authentication frame. Does NOT consume it.
    ///
    /// The caller must call `confirmReportAttached(requestId:)` once that turn's frame has actually
    /// reached the transport. Retaining until then is what makes a failed connection, a token
    /// failure or an unbuildable frame harmless: the correction survives for the next attempt
    /// instead of being destroyed by the attempt that failed (reviewer ff00457c item 4).
    func takePendingReport() -> PendingReport? {
        lock.lock(); defer { lock.unlock() }
        return pendingReport
    }

    /// The turn carrying this report reached the transport: the correction is spent.
    ///
    /// Only the report that was actually carried is cleared, so a newer report recorded in the
    /// meantime is not lost by a late confirmation for an older turn.
    func confirmReportAttached(requestId: String) {
        lock.lock(); defer { lock.unlock() }
        guard pendingReport?.requestId == requestId else { return }
        pendingReport = nil
    }

    var hasPendingReport: Bool {
        lock.lock(); defer { lock.unlock() }
        return pendingReport != nil
    }

    /// Record a report for a later turn without an interrupt having been refused — the case where
    /// buffered answer audio kept playing after the interrupted turn's `done`.
    func recordPendingReport(_ report: PendingReport?) {
        lock.lock(); defer { lock.unlock() }
        guard let report else { return }
        pendingReport = report
    }

    /// Release a hold whose interrupt never left the client.
    ///
    /// Called when there was no transport to send on, or the send reported `.undelivered`: no
    /// acknowledgement can ever arrive for an interruption the server never saw, so keeping the
    /// follow-up held would strand the user's own utterance forever. The turn is NOT marked
    /// resolved — nothing happened to it — so it may be interrupted by a later turn. Not a retry
    /// path: the hold is dropped, not re-armed.
    func releaseUnsentHold(forRequestId requestId: String) {
        lock.lock(); defer { lock.unlock() }
        guard let current = held, current.interruptedRequestId == requestId else {
            // Same onset case as `recordTerminalAcknowledgement`: a claimed emission with no held
            // follow-up must still give up the claim when its send fails, or every later claim is
            // refused. NOT resolved — the turn never settled; it may be interrupted again.
            if interruptSentForRequestId == requestId {
                interruptSentForRequestId = nil
            }
            return
        }
        // AN UNSENT INTERRUPT MUST ALSO SUPPRESS (reviewer c38ff4ba item 1).
        //
        // Releasing only the HOLD left the utterance free: its turn is already queued behind the
        // predecessor, so it went on to authenticate as an ordinary question — asserting a
        // settlement for an interruption the server never heard about. Suppression is rechecked
        // immediately before dispatch, so recording it here is what actually stops that turn.
        //
        // This belongs in the state transition rather than at each caller: `releaseUnsentHold` is
        // reached from `sendInterruptOnPriorSocket` (both the no-transport and the undelivered
        // cases), so a caller-side suppression added afterwards would find the hold already gone
        // and do nothing — which is exactly the defect this replaces.
        suppressedUtterances.insert(current.utteranceId)
        // The send FAILED — the held utterance is discarded, never submitted: release its
        // reservation here, exactly once, like every other discard path.
        onFollowUpDiscarded?(current.utteranceId)
        held = nil
        if interruptSentForRequestId == requestId { interruptSentForRequestId = nil }
    }

    /// The interruption was REFUSED: the retained utterance must be DISCARDED, never submitted.
    ///
    /// Distinct from `releaseUnsentHold` (which means "the interrupt never reached the server"):
    /// here the server did answer, and its answer was refuse. The contract is explicit — "never
    /// treat refusal as settlement or automatically submit the held utterance" — so the utterance
    /// is marked as suppressed. Its already-enqueued turn must not reach the wire.
    func suppressHeldFollowUp(forRequestId requestId: String) {
        lock.lock(); defer { lock.unlock() }
        guard let held, held.interruptedRequestId == requestId else { return }
        // Remember the UTTERANCE, not just the turn: its queued dispatch asks this before sending.
        suppressedUtterances.insert(held.utteranceId)
        self.held = nil
        if interruptSentForRequestId == requestId { interruptSentForRequestId = nil }
        // The suppressed utterance is DISCARDED (design: the retained follow-up's eligibility
        // lasts until the bridge submits or discards it). Discarding here is the ownership end:
        // the reservation holder releases so the records cannot leak.
        let discardedUtteranceId = held.utteranceId
        onFollowUpDiscarded?(discardedUtteranceId)
    }

    /// Invoked when a held follow-up is DISCARDED (suppressed) rather than handed to the bridge.
    /// The owner releases the utterance's admission reservation through it.
    var onFollowUpDiscarded: ((String) -> Void)?

    /// Drop a hold because the predecessor it was taken for will never be submitted at all.
    ///
    /// NOT `releaseUnsentHold`: that one suppresses, and suppression is right for an interrupt the
    /// server never saw while the predecessor MAY have been admitted — the utterance it belongs to
    /// then asserts a settlement that never happened. Here the opposite is true. The predecessor
    /// had not authenticated, so nothing of it was ever submitted, there is no settlement to assert
    /// and no history to correct; the utterance it belongs to is an ordinary question that must go
    /// out as a fresh turn. Suppressing it would drop the user's speech over a turn the server never
    /// heard of.
    ///
    /// The turn is NOT marked resolved — nothing happened to it, so a later turn may still
    /// interrupt it — and the one-interrupt-per-turn claim is released so a later barge-in stands a
    /// chance. Not a retry path: the hold is dropped, not re-armed.
    func dropHoldForAbandonedPredecessor(forRequestId requestId: String) {
        lock.lock(); defer { lock.unlock() }
        guard let current = held, current.interruptedRequestId == requestId else { return }
        held = nil
        if interruptSentForRequestId == requestId { interruptSentForRequestId = nil }
    }

    /// Whether this utterance's interruption was refused, so it must not be submitted.
    func isSuppressed(_ utteranceId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return suppressedUtterances.contains(utteranceId)
    }

    private var suppressedUtterances: Set<String> = []

    private var bufferedPlaybackOwner: BufferedPlayback?

    /// Bind the report's producer to a turn that settled with audio still outstanding.
    func recordBufferedPlaybackOwner(_ playback: BufferedPlayback) {
        lock.lock(); defer { lock.unlock() }
        bufferedPlaybackOwner = playback
    }

    /// The playback a successor is about to stop. Read-and-clear, so one interruption cannot
    /// produce two reports.
    func takeBufferedPlayback(ifOwnedBy owner: AnyObject) -> BufferedPlayback? {
        lock.lock(); defer { lock.unlock() }
        guard let current = bufferedPlaybackOwner, current.owner === owner else { return nil }
        bufferedPlaybackOwner = nil
        return current
    }

    /// The request id of the bound buffered-playback owner, if any. Read-only, for controls that
    /// must show the binding is a CONSEQUENCE of a real settled turn.
    var bufferedPlaybackOwnerRequestIdForTesting: String? {
        lock.lock(); defer { lock.unlock() }
        return bufferedPlaybackOwner?.requestId
    }

    /// Drop the binding without producing a report: the audio drained on its own, so the user
    /// heard the answer and nothing is owed.
    ///
    /// OWNER-SCOPED (reviewer c38ff4ba item 4). An unscoped clear lets a *superseded* turn's drain
    /// notification erase the binding of the turn that replaced it, after which a genuine
    /// interruption of that successor's playback would have no record and owe no report. Passing
    /// the owner keeps the clear aligned with the same identity rule the drain release uses.
    func clearBufferedPlaybackOwner(ifOwnedBy owner: AnyObject? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard let current = bufferedPlaybackOwner else { return }
        if let owner, current.owner !== owner { return }
        bufferedPlaybackOwner = nil
    }


    // MARK: - Retained-follow-up binding (PRODUCTION: the eager barge-in path)

    /// The turn this utterance is the retained follow-up FOR, or nil.
    ///
    /// Used by the eager interruption path to recognise its own earlier emission without awaiting:
    /// an utterance that already holds a follow-up must adopt that binding rather than claim a
    /// second interruption.
    func interruptedRequestId(forHeldUtterance utteranceId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let held, held.utteranceId == utteranceId else { return nil }
        return held.interruptedRequestId
    }

    // MARK: - Test seams (no production caller)

    var heldFollowUpForTesting: (request: String, utteranceId: String)? {
        lock.lock(); defer { lock.unlock() }
        guard let held else { return nil }
        return (held.request, held.utteranceId)
    }

    var pendingReportForTesting: PendingReport? {
        lock.lock(); defer { lock.unlock() }
        return pendingReport
    }

    var resolvedForTesting: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return resolved
    }
}
