import Foundation
import QuartzCore
import PocketCastsUtils

/// WebSocket client for `GET /api/v1/assistant/turn`.
///
/// Sends an authentication frame, then streams binary audio frames and JSON
/// text events (`connected`, `action`, `token`, `result`, `done`, `error`) until
/// a terminal event or connection close.
///
/// All six are parsed because the wire defines all six. Two are easy to omit
/// from a summary and both matter: `connected` names the codec the binary frames
/// are decoded at, and `token` is an event the parser used to drop — a
/// wire-fidelity fix rather than a user-visible one, since the sink plays answers
/// instead of speaking them (`CloudRouteSink`). The list is kept current with the
/// dispatch rather than paraphrased.
///
/// WebSocket is the only transport: a failed upgrade is a terminal turn
/// failure with a visible error, never a silent fallback. (The legacy SSE path
/// was retired — no back compatibility is maintained.)
final class CloudRouteClient {
    static let routePath = "/api/v1/assistant/turn"
    /// Must sit above the server's 5s first-event budget (cloud-assistant.md).
    static let defaultTimeoutSeconds: TimeInterval = 15

    private let baseURL: String
    private let tokenProvider: CloudTokenProviding
    private let session: URLSession
    let requestTimeoutSeconds: TimeInterval

    /// Optional seam for the WebSocket task (see `WebSocketTasking`); `nil`
    /// uses the session's real web socket.
    private let playbackTimingFactory: (String) -> CloudPlaybackTiming?
    private let webSocketTaskFactory: ((URLRequest) -> WebSocketTasking)?

    /// Reports the age of a connection this turn inherited from an early open, or nil when the
    /// connection is opened here. The freshness rule is decided from it before any socket is
    /// created, so a stale connection is replaced rather than sent on.
    private let inheritedConnectionAge: (() -> TimeInterval)?

    /// Seam for the clock that times the early-connection age. The limit is nine seconds, so a real
    /// clock makes the guard untestable except by a nine-second sleep — which is why the age rule
    /// needs an injectable clock rather than a test that simply takes a long time.
    private let now: () -> Date

    /// A connection opened before its turn existed, waiting to be used or replaced.
    private var earlyConnection: (task: WebSocketTasking, requestedAt: Date)?

    /// The state of the most recent PRODUCTION-created task, readable by a test. Exists because the
    /// injected-factory tests bypass the default path entirely.
    private(set) var lastProductionTaskStateForTesting: URLSessionTask.State?

    /// Codecs advertised to the server in the authenticate frame.
    ///
    /// PCM only. `CloudAudioPlayer` copies frames as raw Int16 PCM and has no
    /// Opus decoder, so advertising `opus@48k` would claim a capability the
    /// client cannot back — the server could pick it and send frames we cannot
    /// play, which surfaces as "speech is broken" rather than "the client lied".
    /// Add `opus@48k` here only together with a real Opus decoder and the
    /// matching entry in `CloudAudioPlayer.decodableCodecs` (see
    /// `testAdvertisedCodecsAreDecodableByThePlayer`).
    static let supportedCodecs = ["pcm_s16le@24k"]

    /// The rate of the codec this client advertises, used until the server's
    /// `connected` frame names the negotiated one.
    static let advertisedPCMasterRateHz: Double = 24_000

    /// Seam for the WebSocket task so tests can drive the transport the app
    /// actually uses. `URLProtocol` stubs only the URL loading system, which
    /// `URLSessionWebSocketTask` does not go through, so without this the
    /// production path has no test behind it.
    protocol WebSocketTasking: AnyObject {
        func send(_ message: URLSessionWebSocketTask.Message) async throws
        func receive() async throws -> URLSessionWebSocketTask.Message
        func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
        /// Whether the socket can still carry a frame. Read when a turn TAKES an early connection:
        /// age says how long it has been idle, not whether it is still open, and a socket that died
        /// inside the age limit would otherwise be handed a turn whose first send cannot succeed.
        var isAlive: Bool { get }
    }

    init(
        baseURL: String,
        session: URLSession? = nil,
        requestTimeoutSeconds: TimeInterval = CloudRouteClient.defaultTimeoutSeconds,
        tokenProvider: CloudTokenProviding? = nil,
        webSocketTaskFactory: ((URLRequest) -> WebSocketTasking)? = nil,
        playbackTimingFactory: @escaping (String) -> CloudPlaybackTiming? = CloudPlaybackTiming.make,
        now: @escaping () -> Date = Date.init,
        inheritedConnectionAge: (() -> TimeInterval)? = nil
    ) {
        self.now = now
        self.inheritedConnectionAge = inheritedConnectionAge
        self.baseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Seam (slice 5, design-only): the credential comes from one place so the
        // trusted-issuer swap (task #26) is a provider change. Default preserves
        // today's trust-on-first-use bearer exactly.
        self.tokenProvider = tokenProvider ?? CloudStaticIdentityTokenProvider()
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.webSocketTaskFactory = webSocketTaskFactory
        self.playbackTimingFactory = playbackTimingFactory
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = requestTimeoutSeconds
            config.timeoutIntervalForResource = max(60, requestTimeoutSeconds * 4)
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    // MARK: - Public API

    /// Streams route events for one logical turn.
    ///
    /// `turn.requestId` is client-assigned and must be reused across transport
    /// attempts of the same turn: the server uses it with the verified user id
    /// for admission/deduplication, so a retry that minted a new id would be
    /// admitted as a second turn.
    func route(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        uiLanguage: String? = nil
    ) -> AsyncStream<CloudRouteEvent> {
        route(
            request: request,
            context: context,
            turn: turn,
            resultSocket: nil,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            uiLanguage: uiLanguage
        )
    }

    /// Routes a turn AND hands back the handle its `app_operation_result` sends must travel by:
    /// the handle binds to the ORIGINAL socket registration, so late results from a retired turn
    /// are undelivered rather than routed onto a successor that reused the request id.
    /// Opens a connection now, before a turn exists, so the handshake overlaps the tail of the
    /// utterance instead of following it.
    ///
    /// Called when trailing silence begins on addressed speech: the user has finished talking, the
    /// endpoint has not yet fired, and the connection will be needed either way. The socket is held
    /// with the instant it was requested, and the turn that follows either uses it or replaces it.
    ///
    /// Returns nil when an early connection is already held. Opening a second would leak the first,
    /// since only one can be handed to a turn.
    @discardableResult
    func openEarlyConnection() -> Bool {
        guard earlyConnection == nil else {
            FileLog.shared.addMessage("[CloudRoute] early open skipped — one is already held")
            return false
        }
        guard let url = Self.webSocketURL(baseURL: baseURL, path: Self.routePath) else {
            FileLog.shared.addMessage("[CloudRoute] early open skipped — websocket URL could not be built")
            return false
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = requestTimeoutSeconds

        let requestedAt = now()
        let task: WebSocketTasking
        if let injected = webSocketTaskFactory?(req) {
            task = injected
        } else {
            let production = session.webSocketTask(with: req)
            production.resume()
            task = production
        }
        earlyConnection = (task: task, requestedAt: requestedAt)
        FileLog.shared.addMessage(
            "[VoicePipeline] early connection opened (age limit \(Int(EarlyConnectionPolicy.maximumAgeSeconds))s)"
        )
        return true
    }

    /// Discards a held early connection.
    ///
    /// Called when the utterance that motivated it turns out not to need a turn — empty audio, or
    /// gated out before routing. Holding it would leave a socket open for the life of the process.
    func discardEarlyConnection(reason: String) {
        guard let held = earlyConnection else { return }
        earlyConnection = nil
        held.task.cancel(with: .goingAway, reason: nil)
        FileLog.shared.addMessage("[CloudRoute] early connection discarded — \(reason)")
    }

    /// The age of the held early connection, or nil when none is held.
    private func heldConnectionAge() -> TimeInterval? {
        guard let held = earlyConnection else { return nil }
        return now().timeIntervalSince(held.requestedAt)
    }

    func routeWithResultSocket(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        // The app's UI language (cloud-assistant.md, the language rule): the primary
        // subtag of the app's current UI locale, omitted when unknown.
        uiLanguage: String? = nil,
        // The app-owned confirmation this turn carries, when one is pending; feeds the
        // envelope's `pending_confirmation` (read once at prepare).
        pendingConfirmation: CloudPendingConfirmation? = nil,
        // The pending interruption report for this turn's AUTHENTICATION frame
        // (cloud-assistant.md → Interruption): the server applies it to already-settled history
        // BEFORE assembling model input, so it must ride the auth frame rather than the turn body.
        pendingInterruptReport: CloudInterruptionState.PendingReport? = nil,
        onRequestSent: (@Sendable (MonotonicTime) -> Void)? = nil,
        onReportAttached: (@Sendable (String) async -> Void)? = nil,
        onAuthenticationSend: (@Sendable (TurnSocketLifetime?) async -> Bool)? = nil
    ) -> (stream: AsyncStream<CloudRouteEvent>, resultSocket: AppOperationResultSocket) {
        let socket = AppOperationResultSocket(requestId: turn.requestId)
        let lifetime = TurnSocketLifetime()
        // The socket lives as long as the consumer's turn: the sink closes it via
        // `finishTurn()` when its event loop ends — never on producer completion, which
        // AsyncStream surfaces as `onTermination` on `finish()` while the consumer may still
        // be awaiting a result send. Awaiting local submission before normal retirement is the
        // design; server receipt stays unclaimed.
        // Strong: the socket OWNS its lifetime. The lifetime must outlive the producer task so
        // the consumer's claim and close still reach the registration after producer completion.
        socket.closeHook = { lifetime.close() }
        socket.claimHook = { lifetime.claimOwnership() }
        socket.abandonBeforeAuthenticationHook = { lifetime.closeBeforeAuthentication() }
        // Bounded cleanup armed at creation: if no consumer ever claims the turn, the
        // registration is retired on a bound. claimOwnership() cancels this timer; a
        // claimed consumer is NEVER closed by it, however long its work takes.
        lifetime.closeAfterGrace()
        let stream = route(
            request: request,
            context: context,
            turn: turn,
            resultSocket: socket,
            lifetime: lifetime,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            uiLanguage: uiLanguage,
            pendingConfirmation: pendingConfirmation,
            pendingInterruptReport: pendingInterruptReport,
            onRequestSent: onRequestSent,
            onReportAttached: onReportAttached,
            onAuthenticationSend: onAuthenticationSend
        )
        return (stream, socket)
    }

    /// Carries the socket registration out of `performWebSocket` so a caller can hold the socket
    /// open until the CONSUMER finishes the turn. Retirement at producer completion was measured
    /// losing a race: AsyncStream buffers, so the producer can yield `done` and return (retiring
    /// the socket) while the consumer is still awaiting the awaited result send for an earlier
    /// event — turning a deliverable result into `undelivered`.
    final class TurnSocketLifetime {
        fileprivate var requestId: String?
        fileprivate var identity: UUID?
        fileprivate var client: CloudRouteClient?
        fileprivate var wsTask: WebSocketTasking?
        private let closeLock = NSLock()
        private var closed = false
        private var consumerClaimed = false
        private var graceTask: Task<Void, Never>?
        /// Set under `closeLock` at the instant the authentication send is ABOUT to be invoked.
        /// From that point the server may admit this turn, so it can no longer be abandoned as
        /// unheard — the same conservative reading the transport's own submission rule uses.
        private var authSendInvoked = false
        /// Set under `closeLock` when THIS lifetime was closed by a winning abandonment. A later
        /// barge-in against the same predecessor must read the same answer the first one got: the
        /// turn is still unheard, so it is still abandonable, not a transport loss.
        private var abandonedBeforeAuthentication = false

        /// Whether this lifetime was closed BY a winning abandonment, as opposed to any other close.
        /// Read at the bind-rejection site: an abandonment closes before the producer binds, so that
        /// is the path a won abandonment takes, and it must not report a connection failure for a turn
        /// that was deliberately taken away before it sent anything.
        fileprivate var wasAbandonedBeforeAuthentication: Bool {
            closeLock.lock()
            defer { closeLock.unlock() }
            return abandonedBeforeAuthentication
        }

        /// True once the lifetime has closed. Read by the binding site so a socket that closed
        /// before its transport registered retires immediately at bind time instead of leaking.
        fileprivate var isClosed: Bool {
            closeLock.lock()
            defer { closeLock.unlock() }
            return closed
        }

        /// THE ABANDON-BEFORE-AUTHENTICATION DECISION, as ONE transition.
        ///
        /// A barge-in that finds its predecessor still unauthenticated must abandon it before it
        /// submits anything, and then send the interrupting utterance as a fresh turn. Reading
        /// "has it authenticated?" and then closing are two steps, and the producer can invoke the
        /// authentication send between them — leaving the server holding a turn the client believes
        /// it cancelled. So the decision is made here, under the same lock the producer takes to
        /// mark its send:
        ///
        /// - returns `true` when the lifetime is closed and its authentication send was never
        ///   invoked — whether this call closed it or an earlier one did. Nothing of this turn will
        ///   reach the server; the caller may abandon it.
        /// - returns `false` when the send had already been invoked, or the lifetime closed by some
        ///   other path. The turn may have been admitted, so it must be interrupted, not abandoned.
        ///
        /// IDEMPOTENT ON A WIN. A second barge-in arriving before the predecessor's binding clears
        /// asks about the same unheard turn and must get the same answer; reporting `false` there
        /// would classify an already-abandoned turn as undeliverable and silently drop the user's
        /// utterance over a turn that never existed.
        ///
        /// CLOSES ONLY WHEN IT WINS. On the losing arm the lifetime is left OPEN, because the
        /// interrupt still has to travel on that socket: closing it there would turn a deliverable
        /// interruption into transport loss and drop the user's utterance.
        func closeBeforeAuthentication() -> Bool {
            closeLock.lock()
            if abandonedBeforeAuthentication {
                closeLock.unlock()
                return true
            }
            guard !authSendInvoked, !closed else {
                closeLock.unlock()
                return false
            }
            closed = true
            abandonedBeforeAuthentication = true
            graceTask?.cancel()
            closeLock.unlock()
            if let client, let requestId, let identity {
                client.retireSocket(requestId: requestId, identity: identity)
            }
            wsTask?.cancel(with: .goingAway, reason: nil)
            return true
        }

        /// Marks the authentication send as invoked, or refuses it because the lifetime already
        /// closed. Called by the producer immediately before the send, under the same lock the
        /// abandonment decision takes, so exactly one of the two wins.
        /// The transport's commitment to send: sets `authSendInvoked` under the same lock that
        /// governs closure, so a barge-in either wins before it (the turn is abandoned, the
        /// socket stays interrupt-eligible for whoever owns it next) or loses (the turn is on
        /// the wire). The sink's authentication-send gate calls this as the LAST step of its
        /// one ordered transition.
        func beginAuthenticationSend() -> Bool {
            closeLock.lock()
            defer { closeLock.unlock() }
            if closed { return false }
            authSendInvoked = true
            return true
        }

        /// Single synchronized bind/close transition: publishes the binding fields and returns
        /// whether the bind was ACCEPTED. A lifetime that already closed rejects the bind under
        /// the same lock that closed it — no publish-then-check window.
        fileprivate func bind(requestId: String, identity: UUID, client: CloudRouteClient, wsTask: WebSocketTasking) -> Bool {
            closeLock.lock()
            defer { closeLock.unlock() }
            if closed { return false }
            self.requestId = requestId
            self.identity = identity
            self.client = client
            self.wsTask = wsTask
            return true
        }

        /// Idempotent: whichever of consumer close (`finishTurn`) or bounded cleanup wins, the
        /// cancel+retire runs exactly once.
        func close() {
            closeLock.lock()
            if closed { closeLock.unlock(); return }
            closed = true
            graceTask?.cancel()
            closeLock.unlock()
            if let client, let requestId, let identity {
                client.retireSocket(requestId: requestId, identity: identity)
            }
            wsTask?.cancel(with: .goingAway, reason: nil)
        }

        /// The consumer takes ownership when it starts iterating the turn: from then on the
        /// registration lives only as long as the consumer's own close (or stream cancellation).
        /// A claimed consumer held past the grace deadline must NOT lose its registration.
        fileprivate func claimOwnership() {
            closeLock.lock()
            consumerClaimed = true
            graceTask?.cancel()
            graceTask = nil
            closeLock.unlock()
        }

        /// Deadline close that re-checks claimed/closed UNDER the lock, so a consumer claiming
        /// concurrently with the deadline is never severed by the timer (blocker: the old timer
        /// checked outside the lock and closed after a concurrent claim).
        func closeIfUnclaimed() {
            closeLock.lock()
            if closed || consumerClaimed { closeLock.unlock(); return }
            closed = true
            graceTask?.cancel()
            closeLock.unlock()
            if let client, let requestId, let identity {
                client.retireSocket(requestId: requestId, identity: identity)
            }
            wsTask?.cancel(with: .goingAway, reason: nil)
        }

        /// Bounded cleanup for a turn whose consumer never claimed the socket. A claimed
        /// consumer is never closed by this timer, however long its work takes.
        fileprivate func closeAfterGrace(seconds: UInt64 = 2) {
            closeLock.lock()
            if closed || consumerClaimed { closeLock.unlock(); return }
            closeLock.unlock()
            graceTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
                catch { return } // cancelled by claim/close: never close on a cancelled timer
                guard let self, !Task.isCancelled else { return }
                self.closeIfUnclaimed()
            }
        }
    }

    private func route(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        resultSocket: AppOperationResultSocket?,
        lifetime: TurnSocketLifetime? = nil,
        sourceTranscript: String? = nil,
        sourceLanguage: String? = nil,
        uiLanguage: String? = nil,
        pendingConfirmation: CloudPendingConfirmation? = nil,
        pendingInterruptReport: CloudInterruptionState.PendingReport? = nil,
        onRequestSent: (@Sendable (MonotonicTime) -> Void)? = nil,
        onReportAttached: (@Sendable (String) async -> Void)? = nil,
        onAuthenticationSend: (@Sendable (TurnSocketLifetime?) async -> Bool)? = nil
    ) -> AsyncStream<CloudRouteEvent> {
        AsyncStream { continuation in
            let task = Task {
                await self.performWebSocket(request: request, context: context, turn: turn, continuation: continuation, resultSocket: resultSocket, lifetime: lifetime, sourceTranscript: sourceTranscript, sourceLanguage: sourceLanguage, uiLanguage: uiLanguage, pendingConfirmation: pendingConfirmation, pendingInterruptReport: pendingInterruptReport, onRequestSent: onRequestSent, onReportAttached: onReportAttached, onAuthenticationSend: onAuthenticationSend)
            }
            continuation.onTermination = { [lifetime] reason in
                task.cancel()
                // Consumer-side close ownership: `.cancelled` means the consumer abandoned (or
                // the surrounding task was cancelled) — close immediately. `.finished` is
                // PRODUCER completion: the stream may still hold buffered events the consumer
                // is lawfully draining (an awaited result send lives there), so closing now was
                // measured severing a deliverable send. Bound the cleanup instead: if the
                // consumer never claims the socket via `finishTurn`, close after a grace period.
                if case .cancelled = reason {
                    lifetime?.close()
                }
                // `.finished` needs no action: the grace was armed at creation and is
                // cancelled by claimOwnership(); a claimed consumer closes via finishTurn.
            }
        }
    }

    /// The configured base URL, for a run to record as configuration (not a credential). It is what the
    /// client will dial, and an empty value is the one condition that produces `invalid_request` before
    /// any authentication is attempted.
    var resolvedBaseURLForDiagnostics: String { baseURL }

    /// Whether a credential is available, as a BOOLEAN: the value itself is never read out here. This
    /// distinguishes `unauthorized` (no credential) from `invalid_request` (a malformed request).
    var hasCredentialForDiagnostics: Bool {
        get async { await tokenProvider.token() != nil }
    }

    /// OPT-IN ACCEPTANCE COLLECTION. It consumes the route stream for ONE controlled acceptance turn and
    /// emits a single `CloudAcceptanceRecord` carrying only the allowlisted fields — the turn's request
    /// id, its conversation id, the server's response text and the terminal outcome — with the request
    /// id taken from the TURN THAT WAS SUBMITTED, so the record can be matched to its own incoming
    /// events. It is deliberately not a general traffic capture: a caller opts in per turn, for the
    /// benign acceptance turns only, and nothing outside the allowlist is exported.
    func collectAcceptance(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope
    ) -> (stream: AsyncStream<CloudRouteEvent>, record: @Sendable () -> CloudAcceptanceRecord) {
        collectAcceptance(turn: turn, upstream: route(request: request, context: context, turn: turn))
    }

    /// The same collector over an INJECTED event stream, so the wrapper and the consumer can be driven
    /// by a control without subclassing this final client. The production entry point above passes the
    /// real stream; both share one implementation, so the control exercises the same code path.
    func collectAcceptance(
        turn: CloudTurnEnvelope,
        upstream: AsyncStream<CloudRouteEvent>
    ) -> (stream: AsyncStream<CloudRouteEvent>, record: @Sendable () -> CloudAcceptanceRecord) {
        let recorder = CloudAcceptanceRecord.Recorder(
            requestId: turn.requestId,
            conversationId: turn.conversation?.conversationId
        )
        let stream = AsyncStream<CloudRouteEvent> { continuation in
            let task = Task {
                var sawTerminal = false
                for await event in upstream {
                    recorder.observe(event)
                    if case .done = event { sawTerminal = true }
                    if case .error = event { sawTerminal = true }
                    continuation.yield(event)
                }
                // AN END WITHOUT A TERMINAL IS AN INCOMPLETE TURN, not a cancellation: an upstream EOF
                // happens on completion and on failure too. It is classified as a transport failure so
                // a missing done/error cannot pass as success, and cancellation is NOT inferred here.
                if !sawTerminal { recorder.markStreamEndedWithoutTerminal() }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                // Downstream termination cancels the work but does NOT by itself mean the TURN was
                // cancelled: the consumer may simply have stopped reading. The recorder is left to
                // whichever terminal it observed, and the caller marks .cancelled explicitly if it
                // actually cancelled the turn.
                task.cancel()
            }
        }
        return (stream, { recorder.record() })
    }

    // MARK: - WebSocket implementation

    // MARK: App-operation result transport (wire contract rev da327e624)

    /// Live turn sockets by `request_id`, so an `app_operation_result` can ride the SAME socket
    /// its operation arrived on.
    ///
    /// Ownership is PER REGISTRATION: each registration carries a unique identity, and a turn's
    /// close retires ONLY its own registration. A `request_id` reused while a predecessor socket
    /// is still open therefore cannot have its registration removed by the predecessor's finishing
    /// defer — the successor keeps its own entry.
    private struct SocketRegistration {
        let task: WebSocketTasking
        let identity = UUID()
    }
    private let liveSocketsLock = NSLock()
    private var liveSockets: [String: SocketRegistration] = [:]

    /// Registers a turn's socket and binds its identity into the turn's result socket handle.
    private func registerSocket(_ task: WebSocketTasking, requestId: String, resultSocket: AppOperationResultSocket?) -> UUID {
        liveSocketsLock.lock()
        defer { liveSocketsLock.unlock() }
        let registration = SocketRegistration(task: task)
        liveSockets[requestId] = registration
        resultSocket?.boundIdentity = registration.identity
        return registration.identity
    }

    /// Retires ONLY the registration made by this turn (identity-checked), so a duplicate live
    /// `request_id` is never un-registered by a predecessor's close.
    private func retireSocket(requestId: String, identity: UUID) {
        liveSocketsLock.lock()
        defer { liveSocketsLock.unlock() }
        if liveSockets[requestId]?.identity == identity {
            liveSockets.removeValue(forKey: requestId)
        }
    }

    /// TEST SEAM: retire a turn's socket registration EXACTLY as a consumer close would, so a
    /// control can produce the `.undelivered` branch through the production send path instead of
    /// calling state transitions directly. Identity-checked in `retireSocket`, so it cannot retire
    /// a different turn's registration.
    func retireSocketRegistrationForTesting(requestId: String, identity: UUID) {
        retireSocket(requestId: requestId, identity: identity)
    }

    /// What a result send established — LOCAL SUBMISSION KNOWLEDGE ONLY. `submitted` means the
    /// frame was handed to the socket without error; it is NOT a server receipt, and a send may
    /// transmit and still lose the connection after. `undelivered` means no live socket existed
    /// (or the send failed): the server's only honest reading is `unknown` — never a retry
    /// signal, never a fabricated success.
    enum AppOperationResultSendReport: Equatable {
        case submitted
        case undelivered
    }




    /// Sends an `app_operation_result` on the turn socket that carried the operation — bound to
    /// the ORIGINAL registration via the handle, so a late result from a retired turn can never
    /// route onto a successor's socket that reused the request id.
    @discardableResult
    func sendOperationResult(_ frame: AppOperationResultFrame, via socket: AppOperationResultSocket) async -> AppOperationResultSendReport {
        liveSocketsLock.lock()
        let entry = liveSockets[socket.requestId]
        let boundTask: WebSocketTasking? = entry?.identity == socket.boundIdentity ? entry?.task : nil
        liveSocketsLock.unlock()
        guard let boundTask else {
            FileLog.shared.addMessage(
                "[CloudRoute] app_operation_result undelivered: registration retired for turn \(socket.requestId)"
            )
            return .undelivered
        }
        return await Self.dispatch(frame, on: boundTask, requestId: socket.requestId)
    }

    /// Sends the `interrupt` control frame on the PRIOR turn's still-open socket
    /// (`docs/specs/cloud-assistant.md` → Interruption, spec ruling c5fe3416).
    ///
    /// The ordering is not negotiable and is not retried: the server acts on an interrupt only
    /// while the named turn is live, and IGNORES one that arrives after that turn's terminal. So a
    /// send that loses the race is gone — there is no queue and no second attempt, which is why the
    /// caller claims the one shot (`CloudInterruptionState.claimInterruptEmission`) before reaching
    /// here.
    ///
    /// `playbackPositionMs` is deliberately optional: the contract calls it untrusted reported
    /// progress, so an unmeasured position is OMITTED rather than sent as zero.
    func sendInterrupt(
        requestId: String,
        playbackPositionMs: Int64?,
        via socket: AppOperationResultSocket
    ) async -> AppOperationResultSendReport {
        liveSocketsLock.lock()
        let entry = liveSockets[socket.requestId]
        let boundTask: WebSocketTasking? = entry?.identity == socket.boundIdentity ? entry?.task : nil
        liveSocketsLock.unlock()
        guard let boundTask else {
            // THE CAUSES ARE NOT THE SAME FACT and this line used to name only one of them. A
            // registration is absent when the turn closed (consumer abandonment, bounded cleanup,
            // a rejected bind) AND when the turn was abandoned before it ever authenticated, which
            // is not a failure at all — it means the server holds no turn to interrupt. Naming the
            // retired-registration case for both is how a healthy abandonment was read as transport
            // loss in a full-plan run. So the logs distinguish them and name no cause here.
            let abandoned = socket.boundIdentity == nil
            FileLog.shared.addMessage(
                "[CloudRoute] interrupt undelivered: no live registration for turn \(socket.requestId)"
                + (abandoned ? " (the turn never registered — it was abandoned before authentication)" : " (the registration was retired while the turn was still open)")
            )
            return .undelivered
        }
        var json: [String: Any] = ["type": "interrupt", "request_id": requestId]
        if let playbackPositionMs { json["playback_position_ms"] = playbackPositionMs }
        do {
            let data = try JSONSerialization.data(withJSONObject: json)
            guard let text = String(data: data, encoding: .utf8) else { return .undelivered }
            try await boundTask.send(.string(text))
            FileLog.shared.addMessage(
                "[CloudRoute] interrupt sent for turn \(requestId) positionMs=\(playbackPositionMs.map(String.init) ?? "omitted")"
            )
            return .submitted
        } catch {
            FileLog.shared.addMessage("[CloudRoute] interrupt send failed for turn \(requestId): \(error)")
            return .undelivered
        }
    }

    private static func dispatch(_ frame: AppOperationResultFrame, on socketTask: WebSocketTasking, requestId: String) async -> AppOperationResultSendReport {
        let json = frame.jsonFrame()
        do {
            let data = try JSONSerialization.data(withJSONObject: json)
            guard let text = String(data: data, encoding: .utf8) else { return .undelivered }
            try await socketTask.send(.string(text))
            return .submitted
        } catch {
            // A send may TRANSMIT and then throw (the transport's own submission rule): the
            // report stays local-knowledge — the server's knowledge is in question either way.
            FileLog.shared.addMessage(
                "[CloudRoute] app_operation_result send failed for turn \(requestId): \(error)"
            )
            return .undelivered
        }
    }

    /// Drives the turn over the WebSocket and always terminates the stream —
    /// either with the turn's events or with a delivered error. The return value
    /// is always `true`; it is kept for the caller's shape.
    /// Producer-side observation seam, set only by controls: called after EACH frame is received,
    /// on the producer's own task — just before the next `receive()`. Lets a control park the
    /// producer exactly where the turn needs to be held (after the frame carrying the action,
    /// before the frame carrying its result). Production never sets it.
    var onFrameReceived: (@Sendable () -> Void)?

    /// Test-only seam: invoked with the turn's request id at the exact instant between creating
    /// the socket task and binding its registration. A deterministic bind-interleaving control
    /// uses it to settle (or inspect) the lifetime before the transport publishes its bind.
    var onBeforeBind: (@Sendable (String) -> Void)?
    /// Control-only: parked transport latches to notify when THIS transport is retired. The
    /// production `cancel(with:reason:)` path invokes it, so the parked receive wakes from the
    /// same retirement that retires the registration — no polling, no race window.


    private func performWebSocket(
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        continuation: AsyncStream<CloudRouteEvent>.Continuation,
        resultSocket: AppOperationResultSocket?,
        lifetime: TurnSocketLifetime? = nil,
        sourceTranscript: String?,
        sourceLanguage: String?,
        uiLanguage: String? = nil,
        pendingConfirmation: CloudPendingConfirmation? = nil,
        pendingInterruptReport: CloudInterruptionState.PendingReport? = nil,
        onRequestSent: (@Sendable (MonotonicTime) -> Void)? = nil,
        onReportAttached: (@Sendable (String) async -> Void)? = nil,
        onAuthenticationSend: (@Sendable (TurnSocketLifetime?) async -> Bool)? = nil
    ) async -> Bool {
        let playbackTiming = playbackTimingFactory(turn.requestId)
        defer { playbackTiming?.receiverEnded() }
        guard let url = Self.webSocketURL(baseURL: baseURL, path: Self.routePath) else {
            // A distinguishable message, so a run's export says WHICH construction step failed rather
            // than reporting both under `invalid_request`.
            FileLog.shared.addMessage("[CloudRoute] invalid_request: websocket URL could not be built from baseURL='\(baseURL)'")
            // The turn ends before the early connection is adopted (:745): close the held
            // connection here, so no pre-adoption return leaks it.
            discardEarlyConnection(reason: "route producer failed before adoption: invalid_request")
            continuation.yield(.error(source: .requestConstruction, code: "invalid_request", message: "request could not be built"))
            continuation.finish()
            return true
        }

        // Build the authentication frame (cloud-assistant.md).
        guard let authFrame = await Self.buildAuthFrame(
            tokenProvider: self.tokenProvider,
            request: request,
            context: context,
            turn: turn,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            uiLanguage: uiLanguage,
            pendingConfirmation: pendingConfirmation
        ) else {
            // No credential: fail closed with a terminal event, so the sink can
            // speak/earcon the failure. Finishing silently would leave the user
            // with no error and no outcome.
            // Same ownership: the lookup failed before adoption — close the held connection.
            discardEarlyConnection(reason: "route producer failed before adoption: token lookup failed")
            continuation.yield(.error(source: .requestConstruction, code: "unauthorized", message: ""))
            continuation.finish()
            return true
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = requestTimeoutSeconds

        // Take the early connection if one was opened while the utterance was still being spoken.
        //
        // The freshness rule is applied here, BEFORE the socket is used, and a stale connection is
        // REPLACED rather than failed: the request is already built and the user has already
        // spoken, so ending the turn for an idle socket would charge them for a timeout they did
        // not cause. Deciding it here also avoids spending a send to discover what was already
        // knowable: a socket found unusable AFTER its send failed is re-dialled further down, but
        // that path costs a round trip and can meet `duplicate_request` if the frame did leave.
        let inheritedAge = heldConnectionAge() ?? inheritedConnectionAge?()
        var inheritedTask: WebSocketTasking?
        if let age = inheritedAge {
            // BOTH conditions, because they answer different questions: age bounds how long the
            // socket has been idle, liveness says whether it is still open. A socket the server
            // closed inside the age limit passes the age rule and fails this one.
            if EarlyConnectionPolicy.canSend(connectionAge: age), earlyConnection?.task.isAlive == true {
                inheritedTask = earlyConnection?.task
                FileLog.shared.addMessage(
                    "[CloudRoute] using the early connection (\(EarlyConnectionPolicy.describe(connectionAge: age)))"
                )
            } else {
                // Which rule refused is recorded: "too old" and "already dead" call for different
                // readings of a run, and one line for both would leave them indistinguishable.
                let reason = earlyConnection?.task.isAlive == true
                    ? EarlyConnectionPolicy.describe(connectionAge: age)
                    : "the early connection is no longer open"
                FileLog.shared.addMessage("[CloudRoute] \(reason) — not reusing it; opening a fresh connection")
                earlyConnection?.task.cancel(with: .goingAway, reason: nil)
            }
        }
        // Cleared whether or not it was usable: a connection belongs to exactly one turn, and
        // leaving it set would offer a consumed socket to the next turn.
        earlyConnection = nil

        var wsTask: WebSocketTasking
        // Only an INHERITED socket may be re-dialled. A connection this turn opened itself has no
        // idle window in which it could have died unseen, so a failure on it is the server's or the
        // network's answer about this turn — retrying that would repeat a request, not recover one.
        let usedInheritedConnection = inheritedTask != nil
        // Set only when this turn actually re-dialled. A `duplicate_request` on a turn that never
        // re-dialled is a different fact — some other socket carried this id — and is passed through
        // unchanged rather than relabelled as a loss this turn did not suffer.
        var redialledInheritedConnection = false
        if let inheritedTask {
            // Already connecting since the early open: no new handshake, which is the whole point.
            wsTask = inheritedTask
        } else if let injected = webSocketTaskFactory?(req) {
            // A test double. It owns its own readiness, so nothing is resumed here.
            wsTask = injected
        } else {
            // PRODUCTION PATH. A `URLSessionWebSocketTask` starts SUSPENDED and must be resumed to
            // begin its connection: without this the task never reached startup, so a turn could
            // not begin. (The observable is startup, not a claim about every send's behaviour —
            // that stronger statement was not measured and is not made.) The controlled tests
            // inject a factory and so never exercised this line, which is how the omission
            // survived: a double bypasses the code it stands in for.
            let task = session.webSocketTask(with: req)
            task.resume()
            // Exposed so a test can verify the PRODUCTION task is not left suspended. A test that
            // injects a factory cannot reach this line at all, which is how the missing resume
            // survived the whole suite.
            lastProductionTaskStateForTesting = task.state
            wsTask = task
        }

        // Register the live socket under this turn's request id so mid-turn
        // `app_operation_result` sends ride the SAME socket the operation arrived on. The
        // registration identity is retired conditionally at close (a duplicate live id keeps
        // its own registration).
        var socketRegistration = registerSocket(wsTask, requestId: turn.requestId, resultSocket: resultSocket)
        // DETERMINISTIC BIND SEAM (test-only). This point is the last instant before the bind makes
        // its ACCEPTANCE DECISION, and the registration has already been published into the live
        // table — so a lifetime settled here is exactly the window that a publish-then-check bind
        // would honour (keeping a registration whose lifetime is already closed) while the single
        // synchronized transition still rejects it. The seam is a synchronous call on the
        // transport's own task, so a control can hold this task until the consumer's close has
        // landed, making the "settled before the decision" order deterministic.
        if let lifetime, let willBind = onBeforeBind { willBind(turn.requestId) }
        if let lifetime {
            // Deferred-close mode: the CALLER closes on consumer completion. Bind acceptance is
            // ONE synchronized transition: a lifetime that closed before registration REJECTS the
            // bind — retire the registration AND cancel the task so no auth/turn frame is ever
            // submitted on a socket whose lifetime is already settled.
            if !lifetime.bind(requestId: turn.requestId, identity: socketRegistration, client: self, wsTask: wsTask) {
                retireSocket(requestId: turn.requestId, identity: socketRegistration)
                wsTask.cancel(with: .goingAway, reason: nil)
                // WHY THE BIND WAS REJECTED DECIDES WHETHER THIS IS A FAILURE.
                //
                // An ABANDONMENT closes the lifetime before the producer reaches this bind, so this
                // is the path a won abandonment actually takes — not the later auth-send refusal,
                // which it never reaches. Reporting `connection_lost` here would speak a connection
                // failure for a turn that was deliberately taken away before it sent anything.
                //
                // Any OTHER rejection is a real late bind against a settled lifetime and must still
                // surface as a terminal transport fact, never as a silent no-op.
                if lifetime.wasAbandonedBeforeAuthentication {
                    FileLog.shared.addMessage(
                        "[CloudRoute] turn abandoned before authentication — nothing submitted (request_id=\(turn.requestId))"
                    )
                } else {
                    FileLog.shared.addMessage("[CloudRoute] connection_lost: the socket closed before the turn was submitted")
                    continuation.yield(.error(source: .requestConstruction, code: "connection_lost", message: "turn closed before submission"))
                }
                continuation.finish()
                return true
            }
        }

        // Close the socket whenever this call returns, on every path. The
        // stream's `onTermination` cancels only the surrounding Swift task, so
        // without this a superseded turn leaves the socket open and the server
        // generating and streaming an answer the user abandoned (billed, and
        // the connection held until the server's own idle timeout).
        defer {
            if lifetime == nil {
                wsTask.cancel(with: .goingAway, reason: nil)
                retireSocket(requestId: turn.requestId, identity: socketRegistration)
            }
        }

        // WHAT MAY BE RE-DIALLED, AND WHY IT IS ONLY THIS.
        //
        // A send can TRANSMIT and then throw, so a failed send does not by itself prove the frame
        // never left. Re-driving it is safe anyway on an INHERITED socket, because the retry carries
        // the SAME `request_id`: if the first frame was admitted, the server answers the retry with
        // `duplicate_request` and runs nothing a second time. That refusal is reported below as
        // `connection_lost`, which is the truth — the answer went to a socket that died.
        //
        // Frame construction and encoding failures still return above as `invalid_request`; they are
        // not transport failures and are never re-dialled.

        // PENDING INTERRUPTION REPORT ON THE AUTH FRAME (cloud-assistant.md → Interruption, spec
        // c5fe3416): the contract says to report the interruption in the NEXT turn's
        // authentication frame, and the server applies it to already-settled history BEFORE
        // assembling model input. It rides here, not the turn body, because `CloudRouteRequestBuilder`
        // is shared with the envelope path and history correction is an authentication-time
        // concern. `playback_position_ms` is omitted when unmeasured — the contract makes it
        // optional and untrusted reported progress, so it is never invented.
        let finalAuthFrame: [String: Any] = {
            guard let pendingInterruptReport else { return authFrame }
            var frame = authFrame
            var report: [String: Any] = ["request_id": pendingInterruptReport.requestId]
            if let position = pendingInterruptReport.playbackPositionMs {
                report["playback_position_ms"] = position
            }
            frame["interrupts"] = report
            return frame
        }()

        do {
            // Send authentication frame. The task's text message is a String,
            // so the frame is serialized to JSON text here.
            let authJSON = try JSONSerialization.data(withJSONObject: finalAuthFrame)
            guard let authText = String(data: authJSON, encoding: .utf8) else {
                FileLog.shared.addMessage("[CloudRoute] invalid_request: auth frame JSON was not valid UTF-8")
                continuation.yield(.error(source: .requestConstruction, code: "invalid_request", message: "request could not be built"))
                continuation.finish()
                return true
            }
            // SUBMISSION PROVENANCE. The flag is set only AFTER the send returns, so a failure
            // before this line is a frame that provably never left — the sole case where automatic
            // recovery cannot duplicate a turn. Anything past this line may have been admitted.
            // SUBMISSION IS ATTEMPTED BEFORE THE CALL, not proven after it. A send can TRANSMIT
            // and then throw or lose its completion, so a flag set only on return would classify
            // that frame as never-submitted — and it would be replayed although it may have been
            // admitted. The conservative reading is the correct one here: once the send is
            // INVOKED, admission is possible, so only a failure BEFORE entry proves the frame
            // never left.
            // THE ABANDONMENT BOUNDARY. Marking the send as invoked and checking for a close are
            // ONE transition under the lifetime's lock, so a barge-in either wins here and this
            // turn never authenticates, or loses and takes the interrupt path. A refused mark means
            // the turn was abandoned before submission: end it without sending anything.
            // THE COMMITMENT. With a gate, the ordered transition — stale recheck, dispatch
            // mark, and `beginAuthenticationSend` — runs as ONE step inside the gate, so a wake
            // cannot land between the check and the mark, and `authSendInvoked` is set only
            // when the send is allowed. Until commitment wins, the socket stays eligible for
            // abandonment: a barge-in never targets a socket whose authentication the gate will
            // refuse. Without a gate the commitment is the direct transition.
            let committed: Bool
            if let lifetime, let onAuthenticationSend {
                committed = await onAuthenticationSend(lifetime)
            } else if let lifetime {
                committed = lifetime.beginAuthenticationSend()
            } else if let onAuthenticationSend {
                committed = await onAuthenticationSend(nil)
            } else {
                committed = true
            }
            if !committed {
                retireSocket(requestId: turn.requestId, identity: socketRegistration)
                wsTask.cancel(with: .goingAway, reason: nil)
                FileLog.shared.addMessage(
                    "[CloudRoute] turn abandoned before authentication — nothing submitted (request_id=\(turn.requestId))"
                )
                // NO ERROR EVENT. An abandoned turn did not fail: nothing of it was ever sent, so
                // there is no failure to report and nothing for the user to be told about. Yielding
                // `connection_lost` here would make this turn's own consumer speak "Connection lost.
                // Please try again." and record an error outcome for a turn the server never heard
                // of — the exact false-failure symptom this disposition exists to remove.
                //
                // Ending the stream alone classifies the turn as an incomplete one (`.earlyClose`,
                // silent), which is what abandonment is. The successor cancels this turn's token at
                // its admission, but that happens AFTER its interruption decision, so relying on the
                // cancelled-owner guard in the error path would leave the symptom to scheduling luck.
                continuation.finish()
                return true
            }
            do {
                try await wsTask.send(.string(authText))
            } catch {
                // Cancellation is the consumer abandoning the turn, not a transport failure.
                if Task.isCancelled { throw error }
                guard usedInheritedConnection else { throw error }
                // ONE attempt, on a fresh socket, with the SAME frame — so the same request id.
                // A loop here would turn a dead network into repeated submissions.
                FileLog.shared.addMessage(
                    "[CloudRoute] the inherited connection failed before the turn was sent — dialling a fresh one (request_id=\(turn.requestId))"
                )
                wsTask.cancel(with: .goingAway, reason: nil)
                retireSocket(requestId: turn.requestId, identity: socketRegistration)
                let replacement: WebSocketTasking
                if let injected = webSocketTaskFactory?(req) {
                    replacement = injected
                } else {
                    let production = session.webSocketTask(with: req)
                    production.resume()
                    replacement = production
                }
                redialledInheritedConnection = true
                wsTask = replacement
                socketRegistration = registerSocket(replacement, requestId: turn.requestId, resultSocket: resultSocket)
                if let lifetime, !lifetime.bind(requestId: turn.requestId, identity: socketRegistration, client: self, wsTask: replacement) {
                    retireSocket(requestId: turn.requestId, identity: socketRegistration)
                    replacement.cancel(with: .goingAway, reason: nil)
                    continuation.yield(.error(source: .requestConstruction, code: "connection_lost", message: "turn closed before submission"))
                    continuation.finish()
                    return true
                }
                try await replacement.send(.string(authText))
            }
            // CLOUD REQUEST SENT — the instant a send of this turn RETURNED, which is the first
            // instant the client can report one without guessing. Logged after the send returns, so
            // a send that failed is never reported as sent, and before any response is awaited, so
            // it marks our send rather than the reply. On the re-dial path this is the SECOND send:
            // the first may have transmitted before it threw, so this is not necessarily when the
            // frame first reached the wire — only when a send was confirmed to have returned.
            FileLog.shared.addMessage("[VoicePipeline] cloudRequestSent request_id=\(turn.requestId)")
            // The same instant, recorded for the turn's latency measurement: a latency record must
            // subtract THIS send, not the arrival of the server's first reply frame, which also
            // carries admission (and possibly inference). `CACurrentMediaTime` is the clock every
            // other instant in that record is read from.
            onRequestSent?(CACurrentMediaTime())
            // THE REPORT IS NOW SPENT — confirmed only HERE, after the frame actually reached the
            // transport (reviewer ff00457c item 4). A URL/auth/encoding failure above throws before
            // this point, so the correction survives for the next attempt instead of being
            // destroyed by the attempt that failed. `confirmReportAttached` is identity-checked, so
            // a newer report recorded meanwhile is not lost by this late confirmation.
            if let pendingInterruptReport {
                await onReportAttached?(pendingInterruptReport.requestId)
            }

            // Written by the receive loop and read by the timeout task, so the
            // flag is lock-protected rather than a plain `Bool` shared across
            // tasks.
            let terminalFlag = TerminalFlag()

            // First-frame timeout: server must respond within 5 seconds.
            //
            // The task must not finish the stream once it has been cancelled:
            // cancellation is how a received frame says "the deadline was met",
            // and `Task.sleep` throwing on cancel would otherwise fall through
            // to `finish()` and truncate the turn's remaining events.
            let firstFrameTimeout = Task {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return // cancelled: a frame arrived, the main loop owns the stream
                }
                if !terminalFlag.isSet {
                    FileLog.shared.addMessage("[CloudRoute] connection_lost: no first frame within \(Int(self.requestTimeoutSeconds))s — the turn never started")
                    continuation.yield(.error(source: .transport, code: "connection_lost", message: ""))
                    continuation.finish()
                }
            }

            receiveLoop: while true {
                let message = try await wsTask.receive()
                // Cancel the timeout on first frame.
                firstFrameTimeout.cancel()
                onFrameReceived?()

                switch message {
                case .data(let data):
                    // Binary frame: audio payload.
                    continuation.yield(.audioFrame(CloudAudioFrame(data: data, timingReceipt: playbackTiming?.received(byteCount: data.count))))

                case .string(let string):
                    // Text frame: JSON event. One event per text frame.
                    for event in Self.parseTextFrame(string) {
                        if case .error(_, let code, _) = event {
                            // BOUNDED: the CODE only. The server's free-form message is NOT written —
                            // an arbitrary server string is not known to be free of sensitive content,
                            // and the allowlist here is the acceptance protocol, not general traffic.
                            FileLog.shared.addMessage("[CloudRoute] server error code=\(code)")
                        }
                        // A DUPLICATE after this turn re-dialled an inherited socket means the
                        // first frame WAS admitted and its answer went to the dead socket. The
                        // user's turn was lost to the transport, not refused, so it is reported as
                        // the same connection loss any other dead socket produces — never as a
                        // refusal, which would read as "you may not do that".
                        if redialledInheritedConnection, case .error(_, "duplicate_request", _) = event {
                            // Admission is reported BEFORE the loss, and separately: the server holds
                            // this conversation even though the answer went to a dead socket, so the
                            // next follow-up may resume it. Yielding only the loss left the handle a
                            // draft and restarted the user's thread on every such turn.
                            continuation.yield(.admittedOnRetry)
                            continuation.yield(.error(source: .transport, code: "connection_lost", message: ""))
                            terminalFlag.set()
                            break receiveLoop
                        }
                        continuation.yield(event)
                        // A terminal event ends the turn: the server closes the
                        // connection after `done`/`error`, so continuing to
                        // receive would turn that normal close into a spurious
                        // `connection_lost` after a successful answer.
                        if case .done = event { playbackTiming?.observe("server_done"); terminalFlag.set(); break receiveLoop }
                        if case .error = event { terminalFlag.set(); break receiveLoop }
                    }

                default:
                    break
                }
            }

            // WebSocket closed.
            if !terminalFlag.isSet {
                FileLog.shared.addMessage("[CloudRoute] connection_lost: socket closed before a terminal event")
                continuation.yield(.error(source: .transport, code: "connection_lost", message: ""))
            }
            continuation.finish()
            return true
        } catch is CancellationError {
            continuation.finish()
            return true
        } catch {
            if Task.isCancelled {
                continuation.finish()
                return true
            }
            // A transport failure is the same user-facing fact as a socket
            // that closed without a terminal event (above), so it carries the
            // same code and *no* message. The `localizedDescription` that used
            // to ride here is an English URLSession diagnostic — and the sink
            // speaks a non-empty message verbatim, so it reached the user as
            // English prose in whatever locale they had set, instead of the
            // localized template or the error earcon.
            //
            // The diagnostic is not discarded though: it goes to the log, where it is
            // diagnostics rather than user-facing text. Without it a failed cloud turn was
            // indistinguishable from a timeout or an early socket close, so no run could
            // say which of the three happened.
            FileLog.shared.addMessage("[CloudRoute] connection_lost: transport error — \(error)")
            continuation.yield(.error(source: .transport, code: "connection_lost", message: ""))
            continuation.finish()
            return true
        }
    }

    // MARK: - Auth frame

    /// Builds the WebSocket authenticate frame.
    ///
    /// The envelope comes from `CloudRouteRequestBuilder` — the same builder the
    /// contract tests pin — so the frame the app sends and the frame the tests
    /// assert on are one construction rather than two that can drift.
    private static func buildAuthFrame(
        tokenProvider: CloudTokenProviding,
        request: String,
        context: CloudRouteContext,
        turn: CloudTurnEnvelope,
        sourceTranscript: String?,
        sourceLanguage: String?,
        uiLanguage: String?,
        pendingConfirmation: CloudPendingConfirmation?
    ) async -> [String: Any]? {
        guard let credential = await tokenProvider.token() else {
            // Name the failure. A missing credential surfaced only as a generic `unauthorized`
            // terminal, so a turn that never dialled was indistinguishable from a server
            // rejecting the token — and nothing recorded which provider was consulted.
            // The token value is never logged; only which provider answered and whether it had one.
            FileLog.shared.addMessage("[CloudRoute] unauthorized: token provider \(type(of: tokenProvider)) returned no credential — the turn was not submitted")
            return nil
        }
        // The pending confirmation rides the ENVELOPE (typed current state, read once at
        // prepare): taken from the turn when it carries one, else from the per-call value.
        var framedTurn = turn
        if framedTurn.pendingConfirmation == nil, let pendingConfirmation {
            framedTurn = CloudTurnEnvelope(
                requestId: turn.requestId,
                capabilities: turn.capabilities,
                routeHint: turn.routeHint,
                conversation: turn.conversation,
                pendingConfirmation: pendingConfirmation
            )
        }
        // A caller-supplied ui_language outside the bounded tag shape is omitted, not sent for
        // the server to ignore — the envelope carries only what the contract admits. (The
        // builder's own check guards the envelope path; this one guards the per-call value.)
        let boundedUiLanguage = uiLanguage.flatMap {
            CloudRouteRequestBuilder.isBoundedLanguageTag($0) ? $0 : nil
        }
        var frame = CloudRouteRequestBuilder.envelope(
            request: request,
            context: context,
            turn: framedTurn,
            sourceTranscript: sourceTranscript,
            sourceLanguage: sourceLanguage,
            uiLanguage: boundedUiLanguage
        )
        // Transport-specific fields: the credential rides the first frame, and
        // the codecs are advertised here so the server negotiates the binary
        // frame format up front.
        frame["type"] = "authenticate"
        frame["access_token"] = credential
        frame["codecs"] = Self.supportedCodecs
        // Record the OUTGOING frame's shape (keys and the codec list only; never the token) and the
        // request/conversation ids, so a server `invalid_request` can be attributed to the frame we
        // actually sent rather than deduced from the code.
        let keys = frame.keys.sorted().joined(separator: ",")
        FileLog.shared.addMessage(
            "[CloudRoute] auth frame keys=[\(keys)] codecs=\(Self.supportedCodecs) "
            + "requestId=\(turn.requestId) conversationId=\(turn.conversation?.conversationId ?? "nil") "
            + "mode=\(turn.conversation?.mode ?? "nil") credentialPresent=true"
        )
        return frame
    }

    // MARK: - URL construction

    private static func webSocketURL(baseURL: String, path: String) -> URL? {
        let wsBase = baseURL.hasPrefix("https://")
            ? "wss://" + baseURL.dropFirst("https://".count)
            : baseURL.hasPrefix("http://")
                ? "ws://" + baseURL.dropFirst("http://".count)
                : "wss://" + baseURL
        return URL(string: wsBase + path)
    }

    // MARK: - Text frame parsing

    /// True when a `result` frame's payload cannot be a supported discovery
    /// payload: unparseable JSON, no `kind`, or a supported `kind` with a
    /// missing or malformed `scope`/`items` shape. Unknown kinds are *not*
    /// malformed — they are forward-compatible and ignored.
    private static func isMalformedResultPayload(_ data: String) -> Bool {
        guard let raw = data.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else {
            return true
        }
        if object["kind"] == nil { return true }
        if let kind = object["kind"] as? String, kind != DiscoveryResult.supportedKind {
            return false
        }
        return object["scope"] is String == false || object["items"] is [[String: Any]] == false
    }

    /// Parses one text frame into the events it carries.
    ///
    /// The server sends one JSON event per text frame — no multi-line
    /// accumulation is needed. Internal so the parser tests can exercise it
    /// directly.
    static func parseTextFrame(_ text: String) -> [CloudRouteEvent] {
        guard let raw = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
        else {
            return []
        }

        guard let type = json["type"] as? String else { return [] }

        switch type {
        case "connected":
            // The negotiated codec decides how the binary frames are decoded:
            // `pcm_s16le@24k` means raw 16-bit PCM at 24 kHz. Dropping it left
            // the player guessing a rate from the output hardware.
            guard let name = json["codec"] as? String,
                  let codec = CloudAudioCodec(name: name)
            else { return [] }
            return [.connected(codec: codec)]

        case "action":
            guard let tool = json["tool"] as? String,
                  let action = json["action"] as? String
            else { return [] }
            let params = (json["params"] as? [String: Any])
                .map { CloudRouteJSONValue.object(from: $0) } ?? [:]
            return [.action(tool: tool, action: action, params: params,
                            operationId: json["operation_id"] as? String,
                            capabilityVersion: json["capability_version"] as? String)]

        case "token":
            // `token` rides the **socket**: the Worker's `lifecycle.ts` calls
            // `sendVisible("token", { text })` on the live WebSocket. Without this
            // case the frame fell to `default: return []`, so the parser dropped
            // an event the wire defines.
            guard let text = json["text"] as? String else { return [] }
            return [.token(text)]

        case "result":
            // Parity with the reviewed Android behaviour (PR #19): a malformed
            // payload on a *known* event is a surfaced `invalid_response`, not a
            // silently dropped frame. An unknown `kind` stays forward-compatible
            // and is ignored. This guard lived in the retired SSE parser; the
            // contract it enforced rides the socket too.
            if isMalformedResultPayload(text) {
                return [.error(source: .server, code: "invalid_response", message: "")]
            }
            guard let result = DiscoveryResult.parse(json: text) else { return [] }
            return [.result(result)]

        case "pending_resolution":
            // The server's answer to the `pending_confirmation` this turn carried
            // (`{pending_id, outcome}`, cloud-assistant.md > Frames). It authorizes nothing by
            // itself. A blank id or an unknown outcome decodes to NOTHING rather than a guess: a
            // defaulted `confirm` would authorize an execution the listener may have refused.
            guard let pendingId = json["pending_id"] as? String, !pendingId.isEmpty,
                  let outcome = CloudRoutePendingResolutionOutcome(wireValue: json["outcome"] as? String)
            else { return [] }
            return [.pendingResolution(pendingId: pendingId, outcome: outcome)]

        case "done":
            let usage = parseDone(json: json)
            // The wire's REQUIRED `outcome`. Anything other than the one interruption value is
            // read as a completion, so an omitted field keeps the behaviour it always had rather
            // than discarding a finished answer.
            let outcome = CloudTurnDoneOutcome(rawValue: json["outcome"] as? String ?? "") ?? .completed
            return [.done(usage: usage, outcome: outcome)]

        case "error":
            guard let code = json["code"] as? String,
                  let message = json["message"] as? String
            else { return [] }
            return [.error(source: .server, code: code, message: message)]

        default:
            return []
        }
    }

    static func parseDone(json: [String: Any]) -> CloudTurnUsage {
        // Usage arrives nested under `usage` (`worker/src/protocol/frames.ts`).
        // The counts have one shape on the wire, so there is no top-level
        // fallback. Rejecting a second shape is not itself a detection: a frame
        // without `usage` parses to unknown counts, which the analytics path
        // then omits — the detection is the regression test, not this parse.
        let usage = json["usage"] as? [String: Any] ?? [:]
        let inputTokens = intValue(usage["input_tokens"])
        let outputTokens = intValue(usage["output_tokens"])

        var speech: CloudSpeechUsage? = nil
        if let speechData = usage["speech"] as? [String: Any] {
            // `CloudSpeechUsage` owns the validity rule (a unit-less amount is
            // not a usable record), so the parse does not restate it — a second
            // check here is how the two drift apart.
            let amount = intValue(speechData["amount"])
            let unit = speechData["unit"] as? String ?? ""
            speech = CloudSpeechUsage(amount: amount, unit: unit)
        }
        return CloudTurnUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            speech: speech
        )
    }

    private static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let n as NSNumber: return n.intValue
        default: return nil
        }
    }
}

// MARK: - JSON value decoding

/// Turns parsed JSON back into `CloudRouteJSONValue`, for the events this file
/// parses. The *encoding* half lives in `CloudRouteRequestBuilder`, which is the
/// only caller that needs it, so this extension is decode-only and local to this
/// file.
extension CloudRouteJSONValue {
    static func from(_ any: Any?) -> CloudRouteJSONValue {
        switch any {
        case nil, is NSNull: return .null
        case let s as String: return .string(s)
        case let b as Bool: return .bool(b)
        case let n as NSNumber:
            let d = n.doubleValue
            if d.rounded() == d, d >= Double(Int64.min), d < Double(Int64.max) {
                return .int(n.int64Value)
            }
            return .double(d)
        case let dict as [String: Any]:
            return .object(object(from: dict))
        case let arr as [Any]:
            return .array(arr.map { from($0) })
        default:
            return .string(String(describing: any!))
        }
    }

    static func object(from dict: [String: Any]) -> [String: CloudRouteJSONValue] {
        var result: [String: CloudRouteJSONValue] = [:]
        for (key, value) in dict {
            result[key] = from(value)
        }
        return result
    }
}

// The real task satisfies the seam's calls unchanged; liveness reads its own state.
extension URLSessionWebSocketTask: CloudRouteClient.WebSocketTasking {
    /// `.running` is the only state that can carry a frame. `.suspended` has not started,
    /// `.canceling`/`.completed` are finished — all three mean this socket cannot serve the turn.
    var isAlive: Bool { state == .running }
}

/// A one-way flag shared between the receive loop and the first-frame timeout
/// task. Plain cross-task `Bool` access is a data race; this is the smallest
/// thing that is not.
private final class TerminalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock(); defer { lock.unlock() }
        value = true
    }
}
