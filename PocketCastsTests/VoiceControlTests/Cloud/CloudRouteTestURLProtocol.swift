import Foundation
import XCTest
import ObjectiveC
@testable import podcasts

/// Shared URLProtocol stub for cloud route SSE client/sink tests.
enum CloudRouteTestStub {
    case complete(status: Int, headers: [String: String], body: Data)
    case dropAfter(body: Data, error: Error)
    case slowChunks(body: Data, chunkDelayNanoseconds: UInt64)
}

final class CloudRouteTestURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> CloudRouteTestStub)?
    static var onRequest: ((URLRequest, Data?) -> Void)?
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bodyData = Self.readBody(from: request)
        Self.lock.lock()
        Self._requestCount += 1
        Self.lock.unlock()
        Self.onRequest?(request, bodyData)

        let handler: ((URLRequest) throws -> CloudRouteTestStub)?
        Self.lock.lock()
        handler = Self.requestHandler
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        do {
            switch try handler(request) {
            case let .complete(status, headers, body):
                let response = Self.httpResponse(url: request.url!, status: status, headers: headers, body: body)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)

            case let .dropAfter(body, error):
                let response = Self.httpResponse(
                    url: request.url!,
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: body
                )
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                // Defer failure so AsyncBytes can observe the loaded prefix first.
                let protocolClient = client
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    protocolClient?.urlProtocol(self, didFailWithError: error)
                }

            case let .slowChunks(body, delay):
                let response = Self.httpResponse(
                    url: request.url!,
                    status: 200,
                    headers: ["Content-Type": "text/event-stream"],
                    body: body
                )
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                let chunks = Self.chunkSSE(body)
                let protocolClient = client
                Task {
                    for chunk in chunks {
                        try? await Task.sleep(nanoseconds: delay)
                        protocolClient?.urlProtocol(self, didLoad: chunk)
                    }
                    protocolClient?.urlProtocolDidFinishLoading(self)
                }
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}


    /// Responds with a non-SSE JSON body (e.g. the prefetch 202).
    static func stubJSON(status: Int, body: String) {
        let data = Data(body.utf8)
        lock.lock()
        _requestCount = 0
        requestHandler = { _ in
            .complete(
                status: status,
                headers: ["Content-Type": "application/json"],
                body: data
            )
        }
        lock.unlock()
    }

    /// Number of requests handled since the last `stubJSON`/`reset`.
    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _requestCount
    }

    private static var _requestCount = 0

    static func reset() {
        lock.lock()
        requestHandler = nil
        onRequest = nil
        _requestCount = 0
        lock.unlock()
    }

    private static func httpResponse(
        url: URL,
        status: Int,
        headers: [String: String],
        body: Data
    ) -> HTTPURLResponse {
        var fields = headers
        fields["Content-Length"] = "\(body.count)"
        return HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return data
    }

    private static func chunkSSE(_ data: Data) -> [Data] {
        let text = String(data: data, encoding: .utf8) ?? ""
        let parts = text.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        if parts.count <= 1 { return [data] }
        return parts.map { Data(($0 + "\n\n").utf8) }
    }
}

/// Fixed-credential provider: the route client needs *a* token, and these
/// cases are about the transport rather than the credential.
struct StubTokenProvider: CloudTokenProviding {
    let token: String?
    func token() async -> String? { token }
    func handleUnauthorized(rejectedToken: String?) async {}
}

/// A test case whose sut builds its client through `CloudRouteClient.stubbed`,
/// so the case can assert on the frames the client *sent*. Held per instance
/// rather than in a process-wide global, which would leak between tests.
class SocketCapturingTestCase: XCTestCase {
    /// Lock-guarded: client factories write it from the route's own context while tests and
    /// waitUntil polls read it from other executors (a bare property was a TSan-reported race).
    private let capturedTaskLock = NSLock()
    private var capturedTaskStorage: StubWebSocketTask?
    var capturedTask: StubWebSocketTask? {
        get { capturedTaskLock.lock(); defer { capturedTaskLock.unlock() }; return capturedTaskStorage }
        set { capturedTaskLock.lock(); capturedTaskStorage = newValue; capturedTaskLock.unlock() }
    }
}

/// A valid prepared conversation for envelope construction in tests. Each call
/// mints a FRESH admitted id unless a literal is supplied — mirroring the
/// production rule that every turn carries its own admitted UUID identity.

/// ONE IDENTITY (reviewer c580c42b): client tests that don't assert wire identity still must
/// pass an EXPLICIT prepared turn — the convenience mint is gone from production.
func testTurnEnvelope(
    requestId: String = "7f9c24e5-8b1a-4c02-9e6d-31b5a0f47c88",
    conversationId: String = "1c4b9a70-6d2e-4f38-a511-9b7c2d0e54a3",
    mode: String = "create"
) -> CloudTurnEnvelope {
    CloudTurnEnvelope.make(
        capabilities: [],
        routeHint: nil,
        conversation: CloudPreparedConversation(
            requestId: requestId,
            conversationId: conversationId,
            mode: mode
        )
    )
}

func testPreparedConversation(
    requestId: String = UUID().uuidString,
    conversationId: String = UUID().uuidString,
    mode: String = "create"
) -> CloudPreparedConversation {
    CloudPreparedConversation(requestId: requestId, conversationId: conversationId, mode: mode)
}

// MARK: - Per-case fixture handoff

/// Lets a case keep its `event:`/`data:` fixture literal while the transport it
/// is delivered over changes from HTTP to the socket.
///
/// A case sets `pendingFixture` before building its sink; the sink reads it once
/// per client it makes, so a case exercising several turns assigns again between
/// them (as the per-case stub it replaced did).
extension XCTestCase {
    var pendingFixture: String? {
        get { objc_getAssociatedObject(self, &pendingFixtureKey) as? String }
        set { objc_setAssociatedObject(self, &pendingFixtureKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }

    /// Returning the fixture (rather than `pendingFixture` directly) keeps a
    /// client built with no fixture from reusing the previous turn's frames.
    func nextFixture() -> String {
        let fixture = pendingFixture ?? ""
        pendingFixture = nil
        return fixture
    }
}

private nonisolated(unsafe) var pendingFixtureKey: UInt8 = 0

// MARK: - WebSocket test client

extension CloudRouteClient {
    /// A client whose transport is a stub socket carrying `fixture`.
    ///
    /// The fixture keeps the `event:`/`data:` shape the cases were written
    /// against; only the transport under it changed.
    static func stubbed(
        baseURL: String = "https://cloud.test",
        token: String? = "test_token",
        fixture: String,
        /// OPT-IN binary audio. The transport delivers audio as `.data` frames
        /// (`CloudRouteClient` maps `case .data` to `.audioFrame`), but this factory built only
        /// text frames, so no case could put real audio in front of the player and an assertion
        /// about audio output was vacuous. Each entry becomes one `.string`-after-`.data` pair:
        /// the binary payload the transport treats as audio, followed by the text event that
        /// follows it. Empty by default, so every existing text fixture behaves exactly as before.
        audioPayloads: [Data] = [],
        prepareTask: @Sendable (StubWebSocketTask) -> Void = { _ in },
        tokenProvider: CloudTokenProviding? = nil
    ) -> (client: CloudRouteClient, task: StubWebSocketTask) {
        var messages: [URLSessionWebSocketTask.Message] = []
        let textFrames = StubWebSocketTask.frames(fromFixture: fixture)
        // PRODUCTION ORDER: the server's first frame is always `connected` — it names the codec
        // the binary frames use, and the sink binds the turn's fresh budget on it. So the
        // fixture's leading `connected` goes first, then the audio payloads, then the remaining
        // text frames. Any test that relied on audio-before-`connected` was testing an order
        // production cannot produce. Fixtures with no `connected` frame keep the previous
        // audio-then-text order.
        var leading: [String] = []
        var trailing = textFrames
        if let idx = textFrames.firstIndex(where: { $0.contains(#""type":"connected""#) }) {
            leading = Array(textFrames[...idx])
            trailing = Array(textFrames[(textFrames.index(after: idx))...])
        }
        messages.append(contentsOf: leading.map { .string($0) })
        messages.append(contentsOf: audioPayloads.map { .data($0) })
        messages.append(contentsOf: trailing.map { .string($0) })
        let task = StubWebSocketTask(messages)
        // Install holds BEFORE the client exists: the producer parks at its FIRST receive, so a
        // cancellation-insensitive park cannot be raced by stream end.
        prepareTask(task)
        let client = CloudRouteClient(
            baseURL: baseURL,
            requestTimeoutSeconds: 15,
            tokenProvider: tokenProvider ?? StubTokenProvider(token: token),
            webSocketTaskFactory: { _ in task }
        )
        return (client, task)
    }
}

/// An open/closed latch shared between a test and the stub socket it stalls.
///
/// A latch rather than a semaphore: the socket asks before *every* frame, so a
/// single permit would let the first frame through and stall the second — which
/// is a hung turn, not a held one. `release()` opens it for the rest of the turn.
/// Control-only handle to the REAL owning task, bound after the task exists. The gate lands
/// cancellation here exactly as an external caller would; the sink's control seam invokes it, so
/// there is no synthesized flag and no path where cancellation is observed but never lands.
final class ControlCanceller: @unchecked Sendable {
    private let lock = NSLock()

    func bind<Success>(_ task: Task<Success, Never>) {
        lock.lock()
        cancelBox = { task.cancel() }
        lock.unlock()
    }

    private var cancelBox: (() -> Void)?

    func cancel() {
        lock.lock(); let box = cancelBox; lock.unlock()
        box?()
    }
}

/// EXPLICIT-RELEASE-ONLY effect hold. Deliberately has NO task-cancellation handling of any
/// kind (unlike `Gate`): owner cancellation can NEVER release it — only `release()` does.
/// Controls assert `released` to probe that the waiter is still held before explicit release.
/// A one-shot promise: resolves exactly once, from whichever task gets there first. Used so a
/// bounded wait can be raced against an unbounded suspension WITHOUT leaving a task-group child
/// blocked on that suspension (the group would then never drain).
final class Promise<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func resolve(_ value: Value) {
        lock.lock()
        guard self.value == nil, waiter != nil || true, !resolvedFlag else { lock.unlock(); return }
        resolvedFlag = true
        self.value = value
        let w = waiter
        waiter = nil
        lock.unlock()
        w?.resume(returning: value)
    }

    private var resolvedFlag = false

    /// Test-only: marks the promise as settled by a CLOSE rather than by its resolver, so a
    /// blocking seam can wait for the close itself to have run. Distinct from `resolve` so a
    /// control can both signal "close requested" and observe "close done" on one object.
    private var closedFlag = false
    var didClose: Bool {
        lock.lock(); defer { lock.unlock() }
        return closedFlag
    }
    func markClosed() {
        lock.lock(); closedFlag = true; lock.unlock()
    }

    func value() async -> Value {
        await withCheckedContinuation { (cont: CheckedContinuation<Value, Never>) in
            lock.lock()
            if let v = value {
                lock.unlock()
                cont.resume(returning: v)
            } else {
                waiter = cont
                lock.unlock()
            }
        }
    }
}

final class HoldLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    // Every parked waiter, not one. A single stored continuation would let a second `wait` on the
    // same latch displace the first's, leaking it and leaving its task suspended forever.
    private var resumes: [() -> Void] = []

    /// True once `release()` has run — the still-held probe for controls.
    var released: Bool {
        lock.lock(); defer { lock.unlock() }
        return open
    }

    /// Suspends until explicit release. Registers under the same lock as the open check so a
    /// release landing during registration cannot be lost. No onCancel path exists.
    func waitUntilReleased() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if open {
                lock.unlock()
                cont.resume()
            } else {
                resumes.append(cont.resume)
                lock.unlock()
            }
        }
    }

    /// Suspends until explicit release OR an external retirement predicate becomes true (the
    /// wake-on-cancel semantics a real transport cancellation gives a parked receive). The
    /// WAITING task's own cancellation never releases it — only `release()` or the predicate
    /// does. Wake is delivered by `notifyRetired()` under the SAME lock that guards the
    /// registered waiter, so there is no poll and no lost wake: a retirement that lands before
    /// the waiter registers is observed at registration.
    func wait(untilRetired isRetired: @escaping @Sendable () -> Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            // Predicate is installed and evaluated under the same lock as the open check, so a
            // retirement that already happened cannot be missed by a waiter that arrives late.
            retiredCheck = isRetired
            if open {
                lock.unlock()
                cont.resume()
            } else if let f = retiredCheck, f() {
                open = true
                openedByRetirement = true
                lock.unlock()
                cont.resume()
            } else {
                resumes.append(cont.resume)
                lock.unlock()
            }
        }
    }

    /// Wake every parked `wait(untilRetired:)` because the retirement predicate fired (the
    /// production onCancel path ran). Called by the control at the retirement seam.
    func notifyRetired() {
        lock.lock()
        guard !open else { lock.unlock(); return }
        open = true
        openedByRetirement = true
        let r = resumes
        resumes = []
        lock.unlock()
        r.forEach { $0() }
    }

    private var retiredCheck: (@Sendable () -> Bool)?

    /// True when the latch opened because the external retirement predicate fired (socket was
    /// cancelled) rather than an explicit test `release()`. Only latches armed with
    /// `wait(untilRetired:)` can report this.
    var releasedByRetirement: Bool {
        lock.lock(); defer { lock.unlock() }
        return openedByRetirement
    }
    private var openedByRetirement = false

    func release() {
        lock.lock()
        open = true
        let r = resumes
        resumes = []
        lock.unlock()
        r.forEach { $0() }
    }
}

final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false

    /// TICKET-STATE WAITERS. Every `wait` gets its own ticket; ALL of a ticket's mutable state is
    /// touched only under the gate lock, which makes three previously racy transitions exact:
    ///
    ///   - CANCELLATION BEFORE REGISTRATION: `withTaskCancellationHandler` may run `onCancel`
    ///     before the operation body has registered its continuation. A single stored `resume`
    ///     would be nil there, cancellation would be missed, and the later-registered continuation
    ///     would wait forever. A ticket flips its `cancelled` flag under the lock in that window,
    ///     and the body observes the flag at registration time and throws instead of parking.
    ///   - TIMED-OUT OBSERVER LEAKS: a bounded wait's loser is cancelled, and cancellation removes
    ///     that loser's OWN ticket from the waiters table. `release()` then resumes only tickets
    ///     still present, so no timed-out observer is retained (or double-resumed).
    ///   - RELEASE vs CANCELLATION: whichever transition removes the ticket from the table first
    ///     owns the single resume; the other observes the absence and does nothing.
    private final class Ticket {
        var cancelled = false
        var continuation: CheckedContinuation<Void, Error>?
    }
    private var waiters: [ObjectIdentifier: Ticket] = [:]

    /// True once at least one `wait` has REGISTERED its continuation. A case that must release a
    /// hold only after the holder is genuinely parked waits for this, not for a sleep: a release
    /// that lands before registration opens the latch unobserved, and the held turn then runs
    /// unimpeded — exactly the race the fixed 200 ms sleep used to lose.
    var hasWaiters: Bool {
        lock.lock(); defer { lock.unlock() }
        return !waiters.isEmpty
    }

    /// Waits for the latch to open. Throws `CancellationError` if the waiting
    /// task is cancelled — a transport that ignores cancellation cannot be
    /// superseded, and swallowing the error here would hide that (as well as
    /// spin a cancelled task forever).
    func wait() async throws {
        try await wait(untilCancelled: nil)
    }

    /// Bounded wait used by controls to fail fast instead of hanging a suite.
    func wait(timeout: TimeInterval) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.wait() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw URLError(.timedOut)
            }
            try await group.next()
            group.cancelAll()
        }
    }

    /// Waits for release WITHOUT polling. The ticket is registered UNDER the same lock
    /// that guards `isOpen`, so a release that lands between the state check and registration
    /// cannot be lost. Throws `CancellationError` on task cancellation (including cancellation
    /// that arrived BEFORE registration — the ticket flag closes that window); `untilCancelled`
    /// lets a parked transport wake on external retirement.
    func wait(untilCancelled isExternallyCancelled: (@Sendable () -> Bool)?) async throws {
        let ticket = Ticket()
        let ticketID = ObjectIdentifier(ticket)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock()
                if isOpen {
                    lock.unlock()
                    cont.resume()
                    return
                }
                if ticket.cancelled {
                    // Cancellation landed before this registration ran: honor it NOW instead of
                    // parking a waiter that would never be woken.
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                if let f = isExternallyCancelled, f() {
                    lock.unlock()
                    cont.resume(throwing: URLError(.cancelled))
                    return
                }
                ticket.continuation = cont
                waiters[ticketID] = ticket
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            ticket.cancelled = true
            // Remove OUR ticket only: an observer whose own cancellation fired must not release
            // anyone else, and a released gate has already emptied the table.
            if let t = waiters.removeValue(forKey: ticketID) {
                let c = t.continuation
                t.continuation = nil
                lock.unlock()
                c?.resume(throwing: CancellationError())
            } else {
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters = [:]
        var resumes: [CheckedContinuation<Void, Error>] = []
        for t in pending.values {
            if let c = t.continuation {
                resumes.append(c)
                t.continuation = nil
            }
        }
        lock.unlock()
        for c in resumes { c.resume(returning: ()) }
    }

    var released: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isOpen
    }
}

extension StubWebSocketTask {
    /// Waits briefly for the socket to be closed.
    ///
    /// The closure happens in the client's producer task, while the consumer that
    /// drained the stream returns on another — the consumer can win that race, so
    /// a bare assertion here reads `nil` intermittently. Poll rather than race.
    /// Continuation-based wait for socket cancellation (no polling): resumes when `cancel(with:)`
    /// runs or the bounded timeout elapses.
    /// Bounded, race-safe wait for socket cancellation. The waiter is registered UNDER the
    /// snapshot lock (so a cancel landing during setup cannot be missed), and the timeout wins
    /// via a racing sleep — no polling loop, no ignored timeout.
    func awaitCancellation(timeout: TimeInterval = 1) async -> Bool {
        let gate = Gate()
        snapshotLock.lock()
        if cancelled != nil {
            snapshotLock.unlock()
            return true
        }
        let token = ObjectIdentifier(gate)
        cancellationWaiters.append(CancellationWaiter(token: token, fire: { [gate] in gate.release() }))
        snapshotLock.unlock()
        // OWNERSHIP-BASED REMOVAL: however this wait ends — cancellation, timeout, or group
        // teardown — THIS observer's closure leaves the registry. The registry can therefore
        // never accumulate timed-out observers.
        defer { removeCancellationWaiter(token: token) }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = try? await gate.wait(untilCancelled: { self.isCancelledSocket })
                return self.isCancelledSocket
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return self.isCancelledSocket
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first || self.isCancelledSocket
        }
    }

    /// The auth frame the client sent, as a JSON object.
    var sentAuthFrame: [String: Any]? {
        guard let first = sentTextFrames.first,
              let data = first.data(using: .utf8)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

// MARK: - WebSocket transport double

/// Drives the route client's real transport in tests.
///
/// `URLProtocol` does not sit in front of `URLSessionWebSocketTask`, so a
/// URLProtocol stub cannot reach the transport the app ships. These tests drive
/// the client through `CloudRouteClient.WebSocketTasking` instead — the same
/// seam, and the same frames the server would send.
final class StubWebSocketTask: CloudRouteClient.WebSocketTasking {
    private var incoming: [URLSessionWebSocketTask.Message]
    private(set) var sent: [URLSessionWebSocketTask.Message] = []
    private(set) var cancelled: (code: URLSessionWebSocketTask.CloseCode, reason: Data?)?
    var receiveError: Error?
    /// Set by the control: invoked when THIS socket retires (`cancel(with:reason:)`), so a
    /// parked receive wakes from the same retirement instead of polling a predicate.
    var retiredParkNotifier: (() -> Void)?

    init(_ incoming: [URLSessionWebSocketTask.Message]) {
        self.incoming = incoming
    }

    /// TEST-ONLY: the frame the server would send to END an interrupted turn. Unset (the default,
    /// and every production path) leaves the stub purely scripted. Cleared after it is served once,
    /// so a second interrupt of the same socket does not resurrect a finished turn.
    var interruptTerminalFrame: String?
    /// Set once the interrupt's terminal is queued, so a control can wait for it to be SERVED
    /// rather than guess how long the turn needs.
    private(set) var interruptTerminalScheduled = false


    /// TEST-ONLY: replace the events still to be served on this socket, for cases that need the
    /// turn to reach its TERMINAL after the case has already captured what it asserts on (a
    /// predecessor that must finish before a successor starts, having been parked on purpose).
    /// Frames already served are unaffected. No production caller: nothing replaces a live
    /// server's script.
    func replaceRemainingScript(textFrames: [String]) {
        scriptLock.lock()
        incoming = textFrames.map { .string($0) }
        scriptLock.unlock()
    }

    private let scriptLock = NSLock()

    /// TEST-ONLY: a synchronized snapshot of everything sent so far. Reads of `sent` must go
    /// through this — the producer appends under `scriptLock`, so a bare read races the write.
    func sentSnapshot() -> [URLSessionWebSocketTask.Message] {
        scriptLock.lock(); defer { scriptLock.unlock() }
        return sent
    }

    /// Parks currently holding a receive callback open (see `releaseProductionParks`). A control
    /// parks a producer to keep a turn live; a terminal or interrupt must be able to reach it, so
    /// those parks are opened here rather than left to the control's own release.
    ///
    /// Holds the semaphores THEMSELVES, not their identities: an ObjectIdentifier outlives the
    /// object it names, and a deallocated semaphore's address is reused by the next allocation.
    /// Tracking identities across tests therefore made a later test's fresh semaphore look
    /// "already released" the moment it landed on a recycled address, so that park silently did
    /// not block — a state leak from one test into the next, and exactly the order-dependence it
    /// produced. Strong references cannot collide that way, and the list is emptied on release.
    private nonisolated(unsafe) static var productionParks: [DispatchSemaphore] = []
    private static let productionParksLock = NSLock()

    /// Register a park so a terminal or interrupt can release it. Returns false when this exact
    /// semaphore has already been opened, so a caller stops blocking instead of parking on it again.
    @discardableResult
    static func registerProductionPark(_ semaphore: DispatchSemaphore) -> Bool {
        productionParksLock.lock(); defer { productionParksLock.unlock() }
        if releasedParks.contains(where: { $0 === semaphore }) { return false }
        if !productionParks.contains(where: { $0 === semaphore }) {
            productionParks.append(semaphore)
        }
        return true
    }

    /// Parks that have been opened. Identity comparison against LIVE objects only.
    private nonisolated(unsafe) static var releasedParks: [DispatchSemaphore] = []

    /// Drop ALL park state. Called from the test classes' `tearDown` so a park can never outlive
    /// the test that made it, whatever order tests run in.
    static func resetProductionParks() {
        productionParksLock.lock()
        productionParks = []
        releasedParks = []
        productionParksLock.unlock()
    }

    /// Open every registered park, then forget both lists, so nothing carries into the next test.
    static func releaseProductionParks() {
        productionParksLock.lock()
        let parks = productionParks
        productionParks = []
        releasedParks = parks
        productionParksLock.unlock()
        parks.forEach { $0.signal() }
    }

    convenience init(textFrames: [String]) {
        self.init(textFrames.map { .string($0) })
    }

    /// When set, a send RECORDS the frame and then throws — the transmit-then-fail case. The frame
    /// demonstrably left, so a client that marked submission only on a successful return would
    /// misclassify this as never-submitted and replay a turn that may have been admitted.
    var transmitsThenThrows = false

    /// When set, a send THROWS WITHOUT RECORDING — the frame never reached the transport, which is
    /// the pre-entry failure that proves it was never submitted and is therefore the one case
    /// automatic recovery may re-drive.
    var throwsBeforeRecording = false

    /// What the control says about this socket's liveness, reported verbatim rather than inferred
    /// from the script: a stub that guessed would let a test pass on the guess instead of on the
    /// condition it set. Defaults to open, which is what a freshly issued socket is.
    var reportsAlive = true

    var isAlive: Bool {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        return reportsAlive && cancelled == nil
    }

    /// Park INSIDE the authentication send, after the producer has recorded that the send was
    /// invoked. This is the only place a control can force the LOST arm of the abandon-before-auth
    /// race: at the bind seam the mark has not been set yet, so an abandonment there always wins.
    private var authSendGate: Gate?
    private var authSendEntered: Promise<Void>?

    func holdAuthenticationSendUntilReleased(_ gate: Gate, entered: Promise<Void>) {
        scriptLock.lock(); authSendGate = gate; authSendEntered = entered; scriptLock.unlock()
    }

    /// TEST-ONLY: parks the interrupt send inside `send()` after the frame is recorded and its
    /// delivery is marked. See the send-in-flight note at the interrupt branch in `send()`.
    private var interruptSendGate: Gate?
    private var interruptSendEntered: Promise<Void>?
    func holdInterruptSendUntilReleased(_ gate: Gate, entered: Promise<Void>) {
        scriptLock.lock(); interruptSendGate = gate; interruptSendEntered = entered; scriptLock.unlock()
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        if throwsBeforeRecording { throw URLError(.notConnectedToInternet) }
        // The park sits AFTER the producer's "send invoked" mark and BEFORE the frame is recorded,
        // so a decision taken while parked here must observe the send as already under way.
        if case let .string(text) = message, text.contains("\"type\":\"authenticate\"") {
            let parked: (Gate, Promise<Void>)? = {
                scriptLock.lock(); defer { scriptLock.unlock() }
                guard let gate = authSendGate, let entered = authSendEntered else { return nil }
                authSendGate = nil
                authSendEntered = nil
                return (gate, entered)
            }()
            if let (gate, entered) = parked {
                entered.resolve(())
                _ = try? await gate.wait(untilCancelled: { self.isCancelledSocket })
            }
        }
        // Recorded under `scriptLock`: `sent` is written from the client's task and read by the
        // test task, so an unsynchronised append/read is a data race that can report a frame that
        // was already written as absent.
        scriptLock.lock(); sent.append(message); scriptLock.unlock()
        if case let .string(text) = message, text.contains("\"type\":\"interrupt\"") {
            // DELIVERED to this (still open) socket: the frame is on the wire before any delay or
            // throw below, so this is the event that fixes "interrupt reached A while A was open".
            markInterruptDelivered()
            // TEST-ONLY send-in-flight park: keeps the interrupt send SUSPENDED after delivery
            // has been marked, so a control can settle the predecessor's terminal — a refusal,
            // even — while the successor's send has not returned yet. That is the window where
            // the predecessor's route ends and the successor must still wait on the token it
            // captured. Consumed once; a second interrupt of the same socket never parks.
            let parked: (Gate, Promise<Void>)? = {
                scriptLock.lock(); defer { scriptLock.unlock() }
                guard let gate = interruptSendGate, let entered = interruptSendEntered else { return nil }
                interruptSendGate = nil
                interruptSendEntered = nil
                return (gate, entered)
            }()
            if let (gate, entered) = parked {
                entered.resolve(())
                _ = try? await gate.wait(untilCancelled: { self.isCancelledSocket })
            }
        }
        // LOAD INJECTION: a slow host is another kind of probe.
        // A control whose attribution moves when the transport is slower is timing-dependent, so
        // this delay lets a case be run under deliberate load. Test double only; never production.
        if let nanos = Self.sendDelayNanoseconds, nanos > 0 {
            try? await Task.sleep(nanoseconds: nanos)
        }
        // AN INTERRUPTED TURN TERMINATES ON THE REAL SERVER. A control that keeps a predecessor
        // alive while a successor barges in needs that terminal to arrive, or the successor parks
        // on an acknowledgement the stub can never produce (and an emptied script surfaces as a
        // transport error instead). When configured, answering the interrupt with the turn's
        // terminal is exactly what the server does; the frame is served on the NEXT receive, in
        // order, so an action already queued ahead of it still lands first.
        if let terminal = interruptTerminalFrame,
           case let .string(text) = message,
           text.contains("\"type\":\"interrupt\"") {
            scriptLock.lock()
            // Anything ALREADY queued was sent by the server before it saw the interrupt, so it is
            // served first — that is what makes "the interrupted turn's late frame arrives before
            // its terminal" deterministic instead of a race with how far the control got.
            incoming.append(.string(terminal))
            scriptLock.unlock()
            interruptTerminalScheduled = true
            // SPEC fc4d3160 (Option 2): the park sits inside the receive callback, BEFORE the
            // frame is parsed, so a parked predecessor could never read the answer queued above —
            // and the successor waiting on it would time out. Open the parks once the answer is
            // queued, so A reads it and exits as the superseded turn it is.
            StubWebSocketTask.releaseProductionParks()
        }

        if transmitsThenThrows { throw URLError(.networkConnectionLost) }
    }

    /// Holds delivery until `release()`, so a test can keep one turn in flight
    /// while another supersedes it. Without a way to stall a turn, a stub that
    /// answers instantly cannot express "A is still open when B starts".
    /// Deliberate per-send delay, set by a control to prove its ordering holds under load.
    nonisolated(unsafe) static var sendDelayNanoseconds: UInt64?

    private var holdGate: Gate?

    func holdUntilReleased(_ gate: Gate) {
        self.holdGate = gate
    }

    /// Cancellation-insensitive parking (HoldLatch): the receive stays parked until explicit
    /// release — task cancellation cannot wake it. Used to prove prompt production retirement.
    func holdUntilReleased(_ latch: HoldLatch) {
        self.holdLatch = latch
    }
    private var holdLatch: HoldLatch?

    // MARK: - Explicit transport signals (spec dd2071d3)

    /// OBSERVABLE BOUNDARIES, not inferred ones. A control that infers "the predecessor was parked"
    /// from elapsed time or from a latch expiring cannot distinguish a live predecessor from a
    /// finished one — which is exactly how this file's sibling control passed while proving
    /// nothing. These record the transport's own crossings so a case can assert them directly.

    /// The first `receive()` was entered — the receiver is genuinely live and consuming.
    private(set) var receiveEntered = false
    /// The scripted terminal (`done`/`error`) has been WITHHELD: the receive that would serve it is
    /// parked. This is the state a barge-in must be able to interrupt.
    private(set) var terminalWithheld = false
    /// True when an `interrupt` frame left on THIS socket.
    var sentInterrupt: Bool { sentTextFrames.contains { $0.contains("\"interrupt\"") } }
    /// Set when the terminal has been released and served.
    private(set) var terminalReleased = false

    /// Holds ONLY the FIRST receive until explicit release; every later receive proceeds, so the
    /// scripted events (including the terminal `done`) are served once the test lets go.
    ///
    /// Needed because `holdUntilReleased(_ latch:)` parks EVERY receive: fine for "prove retirement
    /// wakes a parked transport", wrong for "keep this turn in flight, then let it settle
    /// normally", where the turn would never reach its terminal and a control about what happens
    /// AFTER the terminal could never run.
    func holdFirstReceiveUntilReleased(_ latch: HoldLatch) {
        self.firstReceiveHold = latch
    }
    private var firstReceiveHold: HoldLatch?
    private var firstReceiveHeld = false

    /// ARMED AT CREATION, not at the claim boundary. An earlier design armed it from the sink's
    /// `effectEntered` hook, but measurement showed the transport has already served its frames
    /// by then (`pendingArmed=false` on every serve), so the park never intercepted a receive and
    /// the "retirement woke the park" assertion could never be true. The path this seam must
    /// cover is declared per store instead: see `armedReceivePark` below.
    var armReceiveHoldOnEntered: HoldLatch?
    private let armedParkGate = Gate()
    private var pendingArmedReceiveHold = false
    private var armedReceiveLatch: HoldLatch?
    func armReceiveHold() {
        guard let latch = armReceiveHoldOnEntered else { return }
        armedReceiveLatch = latch
        armReceiveHoldOnEntered = nil
        pendingArmedReceiveHold = true
    }

    /// A park that WAITS OUT the turn: `receive()` holds here until `release()` or socket
    /// retirement. Installed at task creation (before the first frame), so the parked receive
    /// genuinely exists when cancellation lands — which is the whole point of the control. It
    /// sits AFTER the action frame in the scripted sequence, so the claim and the effect boundary
    /// are reached first.
    var declaredParkAfterFrames: Int?
    var framesServedForPark = 0
    var armedReceivePark: HoldLatch?
    /// True when the declared park actually parked — a skipped park must be a failure, not a
    /// silent no-op (this is the defect the earlier arming design hid).
    var declaredParkDidPark = false

    /// True once `cancel(with:reason:)` has run — the observable retirement of the ORIGINAL
    /// registration at the transport level.
    var isCancelledSocket: Bool {
        lockForSnapshot()
        defer { unlockForSnapshot() }
        return cancelled != nil
    }
    private func lockForSnapshot() { snapshotLock.lock() }
    private func unlockForSnapshot() { snapshotLock.unlock() }
    private let snapshotLock = NSLock()

    /// When set, EVERY receive parks until explicit release — used to prove retirement wakes a
    /// parked transport. (Installed post-`entered`, this let the producer's FIRST receive run
    /// ungated and exit normally on stream end; that retired the transport through the drain
    /// path and made the immediate-retirement mutant look green. Closed by the arm-on-entered
    /// seam below.)
    func holdAllReceivesUntilReleased(_ latch: HoldLatch) {
        self.allReceiveHold = latch
    }
    private var allReceiveHold: HoldLatch?

    func receive() async throws -> URLSessionWebSocketTask.Message {
        receiveEntered = true
        // Parked receives must WAKE on socket cancellation: a retired socket cannot keep the
        // producer busy-waiting or holding a closed connection concept open.
        if pendingArmedReceiveHold {
            pendingArmedReceiveHold = false
            if let latch = armedReceiveLatch {
                armedParkGate.release()
                await latch.wait(untilRetired: { self.isCancelledSocket })
            }
        } else if let park = armedReceivePark, framesServedForPark >= (declaredParkAfterFrames ?? 0) {
            // Fallback park path. Note: this branch is NOT the mechanism the held-work control
            // relies on — measurement showed the producer parks at the frame seam
            // (`CloudRouteClient.onFrameReceived`) rather than by reaching another `receive()`.
            declaredParkDidPark = true
            await park.wait(untilRetired: { self.isCancelledSocket })
        } else if let latch = firstReceiveHold, !firstReceiveHeld {
            firstReceiveHeld = true
            terminalWithheld = true
            await latch.waitUntilReleased()
            terminalReleased = true
        } else if let holdLatch {
            // Cancellation-INSENSITIVE park: only explicit release wakes this receive.
            await holdLatch.waitUntilReleased()
        } else if let holdGate {
            // Wake on socket retirement WITHOUT cancelling the consumer task: this is a test
            // transport, and a thrown error here would end the AsyncStream via the producer and
            // blur "socket retired" with "stream terminated". The waiter resumes when cancel
            // runs; we then serve the remaining scripted events normally.
            _ = try? await holdGate.wait(untilCancelled: { self.isCancelledSocket })
        }
        framesServedForPark += 1
        if let receiveError { throw receiveError }
        // UNDER THE SAME LOCK `send()` TAKES. `receive()` checked `incoming` and then
        // `removeFirst()`d it as two unsynchronised steps while a concurrent `send`-side script
        // mutation could append to the same array, so a control that scripted a frame while the
        // transport was serving could corrupt the buffer or lose a frame. The lock is taken for
        // the empty-check and the pop TOGETHER, so "there was a frame" and "here it is" describe
        // the same state. `NSLock` is not held across an `await` here: both steps are synchronous.
        scriptLock.lock()
        defer { scriptLock.unlock() }
        guard !incoming.isEmpty else {
            // A closed socket: the server ended the stream without a terminal
            // event, which the client must surface rather than treat as success.
            throw URLError(.badServerResponse)
        }
        return incoming.removeFirst()
    }

    /// Cancellation observers with OWNERSHIP. Each entry carries its token so the observer that
    /// registered it can remove its own closure when its wait ends by TIMEOUT rather than by
    /// cancellation — a timed-out observer that stayed registered would retain its gate and fire
    /// on a much later cancel. `cancel(with:)` drains the registry it fires; a surviving
    /// observer registered afterwards is unaffected.
    fileprivate struct CancellationWaiter {
        let token: ObjectIdentifier
        let fire: @Sendable () -> Void
    }
    fileprivate var cancellationWaiters: [CancellationWaiter] = []

    /// Test-side inspection of the ACTUAL registry: how many observers are still registered.
    var cancellationWaiterCountForTesting: Int {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return cancellationWaiters.count
    }

    private func removeCancellationWaiter(token: ObjectIdentifier) {
        snapshotLock.lock()
        cancellationWaiters.removeAll { $0.token == token }
        snapshotLock.unlock()
    }

    /// ORDER SEAM: when set, this socket's retirement is held
    /// until an `interrupt` frame has been DELIVERED to its receive. That fixes the order "B's
    /// interrupt reaches A's OPEN socket, then A closes" by event, so a slow host cannot silently
    /// turn the case into the retired-registration path. Test transport only.
    var holdCloseUntilInterruptDelivered = false
    private var interruptDeliveredToReceive = false
    private let closeOrderLock = NSLock()
    private var closeWaiters: [() -> Void] = []

    private func markInterruptDelivered() {
        closeOrderLock.lock()
        interruptDeliveredToReceive = true
        let waiters = closeWaiters
        closeWaiters = []
        closeOrderLock.unlock()
        for w in waiters { w() }
    }

    /// Blocks the caller (the client's close path) until the interrupt has been delivered.
    private func awaitInterruptDeliveryBeforeClose() {
        guard holdCloseUntilInterruptDelivered else { return }
        let semaphore = DispatchSemaphore(value: 0)
        closeOrderLock.lock()
        if interruptDeliveredToReceive {
            closeOrderLock.unlock()
            return
        }
        closeWaiters.append { semaphore.signal() }
        closeOrderLock.unlock()
        _ = semaphore.wait(timeout: .now() + 10)
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        awaitInterruptDeliveryBeforeClose()
        snapshotLock.lock()
        cancelled = (closeCode, reason)
        let waiters = cancellationWaiters
        cancellationWaiters = []
        snapshotLock.unlock()
        for w in waiters { w.fire() }
        retiredParkNotifier?()
    }

    /// The JSON payloads the client sent, decoded for assertions.
    var sentTextFrames: [String] {
        scriptLock.lock(); let snapshot = sent; scriptLock.unlock()
        return snapshot.compactMap { message in
            if case let .string(text) = message { return text }
            return nil
        }
    }
}

extension StubWebSocketTask {
    /// Turn a legacy `event:`/`data:` fixture into the text frames the socket
    /// now carries, so a migrated case keeps its fixture readable.
    static func frames(fromFixture fixture: String) -> [String] {
        var frames: [String] = []
        var eventName: String?
        for rawLine in fixture.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                eventName = nil
                continue
            }
            if let rest = line.dropPrefix("event: ") ?? line.dropPrefix("event:") {
                eventName = rest.trimmingCharacters(in: .whitespaces)
            } else if let rest = line.dropPrefix("data: ") ?? line.dropPrefix("data:"), let eventName {
                let payload = rest.trimmingCharacters(in: .whitespaces)
                // The socket frames carry the type inside the JSON. `data:` is
                // already the full object except for its `type`, so merge it in
                // rather than rewrite every fixture.
                if payload.hasPrefix("{"), payload.hasSuffix("}") {
                    let body = payload.dropFirst().dropLast()
                    frames.append(#"{"type":"\#(eventName)","# + body + "}")
                } else {
                    frames.append(#"{"type":"\#(eventName)","text":"\#(payload)"}"#)
                }
            }
        }
        return frames
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
