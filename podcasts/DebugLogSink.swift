#if STAGING
import Foundation


/// Sends the app's own log lines to the staging Worker, which writes them to Workers Logs, so an
/// agent can diagnose a test device without attaching it to a computer (debug-log-upload.md).
///
/// Compiled only under `STAGING`, which only the `Debug` configuration sets, so a store build has
/// no uploader in it at all. The route exists only on the staging deployment.
///
/// The line's own thread never blocks: appending to the queue is a constant-time ring-buffer
/// operation behind a lock, and redaction, cutting and serialising happen off it.
final class DebugLogSink: @unchecked Sendable {

    // MARK: - Limits (spec: the Worker refuses anything past these, so the client never sends it)

    static let maxQueueLines = 2_000
    static let maxBatchLines = 200
    static let maxBatchBytes = 128 * 1024
    static let maxLineBytes = 2 * 1024
    static let maxBatchFieldBytes = 64
    static let sendInterval: TimeInterval = 5
    static let minimumSendSpacing: TimeInterval = 1

    /// One queued line. `request_id` is captured when the line is logged, because the turn that
    /// caused it may have ended by the time the batch is sent.
    struct Line {
        let timestamp: Date
        let level: String
        let tag: String
        let message: String
        let requestId: String?
    }

    /// What the batch says about the build and the device. Every field is at most 64 bytes, since
    /// the Worker repeats it on each event.
    struct BatchFields: Equatable {
        let installId: String
        let platform: String
        let appVersion: String
        let build: String
        let commit: String
    }

    struct Batch {
        let lines: [Line]
        let dropped: Int
    }

    /// A fixed-capacity ring: appending is O(1) even when full, and the evicted (oldest) line
    /// comes back so its count can be reported with the next batch.
    private struct Ring<Element> {
        private var storage: [Element?]
        private var head = 0
        private(set) var count = 0
        let capacity: Int

        init(capacity: Int) {
            self.capacity = capacity
            storage = Array(repeating: nil, count: capacity)
        }

        var isEmpty: Bool { count == 0 } // swiftlint:disable:this empty_count

        /// Appends and returns the oldest line if the ring was full. Slots beyond `count`
        /// hold stale values from a drain, so only a full ring has a real line to evict.
        mutating func append(_ value: Element) -> Element? {
            let evicted = count == capacity ? storage[head] : nil
            storage[head] = value
            head = (head + 1) % capacity
            if count != capacity { count += 1 }
            return evicted
        }

        var first: Element? {
            guard count > 0 else { return nil } // swiftlint:disable:this empty_count
            return storage[(head - count + capacity) % capacity] ?? nil
        }

        /// Removes and returns the oldest element.
        mutating func popFirst() -> Element? {
            guard count > 0 else { return nil } // swiftlint:disable:this empty_count
            let index = (head - count + capacity) % capacity
            defer { count -= 1 }
            return storage[index]
        }

        /// Puts older lines back in front of everything queued. The caller must have left room;
        /// these are the oldest lines in play, so if the queue filled meanwhile, the tail's
        /// oldest give way first (never the newer lines recorded during the send).
        mutating func prepend(_ values: [Element]) {
            var position = (head - count + capacity + capacity - 1) % capacity
            for value in values.reversed() {
                storage[position] = value
                position = (position + capacity - 1) % capacity
                count += 1
            }
        }
    }

    private let queueLock = NSLock()
    private var queue = Ring<Line>(capacity: maxQueueLines)
    private var droppedSinceLastBatch = 0
    /// A flush that is still sending: later flushes skip their tick rather than drain mid-send.
    private var sending = false
    private var lastSendAt: Date?

    private let fields: () -> BatchFields
    /// The bearer credential. `true` means the previous token was refused (401): the provider
    /// must not hand the same cached value back.
    private let token: (_ forceRefresh: Bool) async -> String?
    private let session: URLSession
    private let endpoint: URL
    private let now: () -> Date
    /// Applied to each line's message off the logging thread, before anything leaves the device.
    private let transform: (String) -> String

    private var timer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "fm.auris.debug-log-send", qos: .utility)

    /// The voice turn whose `request_id` new lines carry. Set by the voice pipeline for the length
    /// of a turn, so lines logged during it can be found together with the turn's own lines.
    private let requestIdLock = NSLock()
    private var currentRequestId: String?

    init(
        endpoint: URL,
        fields: @escaping () -> BatchFields,
        token: @escaping (_ forceRefresh: Bool) async -> String?,
        session: URLSession = .shared,
        now: @escaping () -> Date = Date.init,
        transform: @escaping (String) -> String = { $0 }
    ) {
        self.endpoint = endpoint
        self.fields = fields
        self.token = token
        self.session = session
        self.now = now
        self.transform = transform
    }

    // MARK: - Recording

    func setCurrentRequestId(_ requestId: String?) {
        requestIdLock.lock()
        currentRequestId = requestId
        requestIdLock.unlock()
    }

    /// Clears the request id only if it is still this turn's. A turn settling must not
    /// wipe a newer turn's id: with barge-in, turn B is admitted while turn A is still
    /// settling, so an unconditional clear erases B's attribution.
    func clearCurrentRequestId(if requestId: String) {
        requestIdLock.lock()
        if currentRequestId == requestId { currentRequestId = nil }
        requestIdLock.unlock()
    }

    private var activeRequestId: String? {
        requestIdLock.lock()
        defer { requestIdLock.unlock() }
        return currentRequestId
    }

    /// The only work done on the logging thread: build the line and append it. Oldest lines go
    /// first when the queue is full, and the count travels with the next batch so the gap is
    /// visible rather than silent.
    func record(level: String, tag: String, message: String) {
        let line = Line(timestamp: now(), level: level, tag: tag, message: message, requestId: activeRequestId)
        queueLock.lock()
        if let evicted = queue.append(line) {
            _ = evicted
            droppedSinceLastBatch += 1
        }
        queueLock.unlock()
    }

    // MARK: - Sending

    /// Starts the timer that sends while lines are queued. Called once, at launch.
    func start() {
        timerQueue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
            timer.schedule(deadline: .now() + Self.sendInterval, repeating: Self.sendInterval)
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
            self.timer = timer
        }
    }

    /// The app is leaving the foreground, so send what is queued now rather than waiting for the
    /// timer, which may not get another tick.
    func flushForBackground(completion: (() -> Void)? = nil) {
        timerQueue.async { [weak self] in
            guard let self else {
                Task { @MainActor in completion?() }
                return
            }
            let task = self.flush()
            Task { [task] in
                _ = await task?.value
                await MainActor.run { completion?() }
            }
        }
    }

    /// Sends what is queued, if anything and if allowed to. Everything — the spacing check, the
    /// sign-in check, the drain, the send and its one retry — happens in order here, so a retry
    /// is never overtaken by a newer batch.
    @discardableResult
    func flush() -> Task<Void, Never>? {
        Task { [weak self] in await self?.sendQueued() }
    }

    private func sendQueued() async {
        queueLock.lock()
        if sending {
            queueLock.unlock()
            return
        }
        sending = true
        queueLock.unlock()
        defer {
            queueLock.lock()
            sending = false
            queueLock.unlock()
        }

        // Two sends are always at least a second apart, so the timer and a background send never
        // collide on the server's view of the rate.
        queueLock.lock()
        let last = lastSendAt
        queueLock.unlock()
        if let last, now().timeIntervalSince(last) < Self.minimumSendSpacing { return }

        // Sign-in is checked BEFORE draining, so a signed-out tick never touches the queue: it
        // keeps its newest lines under the queue's own drop-oldest rule, and no drop count is lost.
        guard let accessToken = await token(false), !accessToken.isEmpty else { return }

        // One batch per tick, within both limits: the rest of the queue waits for the next tick.
        // Spacing then holds by construction — every tick sends at most one request — and the
        // drop count (which belongs to the first batch of a full queue) is exact.
        let fields = fields()
        let batch = takeBatch(fields: fields)
        guard !batch.payloadLines.isEmpty else { return }
        markSent()
        guard let body = Self.body(batch, fields: fields) else { return }
        await post(body, token: accessToken)
    }

    /// A batch ready for the wire: the already-redacted, already-cut lines plus the drop count
    /// that accumulated before it.
    struct OutgoingBatch {
        let payloadLines: [Payload.Line]
        let dropped: Int
    }

    /// Takes at most one batch — `maxBatchLines` lines within `maxBatchBytes` of encoded body —
    /// from the queue. The queue is touched under one lock (a bounded drain plus the drop
    /// count); redaction and sizing happen outside it, because the logging thread must never
    /// wait behind them. Whatever does not fit goes back in front of everything queued,
    /// keep-newest: if the queue filled while the batch was being built, the tail's oldest
    /// lines give way and are counted, never the newer ones recorded during the send. The size
    /// is a running total of the fixed body plus each encoded line and its joining comma, so
    /// it is exact without re-encoding the whole candidate for every line.
    private func takeBatch(fields: BatchFields) -> OutgoingBatch {
        let (drained, dropped) = drainUpTo(Self.maxBatchLines)
        guard let empty = Self.body(OutgoingBatch(payloadLines: [], dropped: dropped), fields: fields) else {
            // Nothing goes out: hand the whole tick's state back to the queue untouched.
            putBack(drained, droppedExtra: dropped)
            return OutgoingBatch(payloadLines: [], dropped: dropped)
        }
        guard !drained.isEmpty else {
            // No lines to send; the drop count stays queued for the next tick.
            queueLock.lock()
            droppedSinceLastBatch += dropped
            queueLock.unlock()
            return OutgoingBatch(payloadLines: [], dropped: dropped)
        }
        // The framing (everything but the line array's contents) is the empty body itself:
        // its `[]` is exactly the brackets the real body keeps, so the running total starts
        // at the empty body and adds each line plus its joining comma.
        var total = empty.count
        var payloadLines: [Payload.Line] = []
        for line in drained {
            let (text, cut) = Self.cutToLimit(transform(line.message))
            let payloadLine = Payload.Line(
                ts: Self.iso8601(line.timestamp),
                level: line.level,
                tag: line.tag,
                message: text,
                requestId: line.requestId,
                cut: cut ? true : nil
            )
            let lineBytes = Self.lineSize(payloadLine) + (payloadLines.isEmpty ? 0 : 1)
            if !payloadLines.isEmpty, total + lineBytes > Self.maxBatchBytes {
                putBack(Array(drained[payloadLines.count...]), droppedExtra: 0)
                break
            }
            payloadLines.append(payloadLine)
            total += lineBytes
        }
        return OutgoingBatch(payloadLines: payloadLines, dropped: dropped)
    }

    /// One locked drain of at most `maxLines` raw lines, taking the accumulated drop count
    /// with it.
    private func drainUpTo(_ maxLines: Int) -> ([Line], Int) {
        queueLock.lock()
        defer { queueLock.unlock() }
        var lines: [Line] = []
        lines.reserveCapacity(min(maxLines, queue.count))
        while lines.count < maxLines, let line = queue.popFirst() {
            lines.append(line)
        }
        let dropped = droppedSinceLastBatch
        droppedSinceLastBatch = 0
        return (lines, dropped)
    }

    /// Puts undrained lines back at the front, keep-newest, counting whatever had to give way.
    private func putBack(_ lines: [Line], droppedExtra: Int) {
        guard !lines.isEmpty else { return }
        queueLock.lock()
        defer { queueLock.unlock() }
        let room = queue.capacity - queue.count
        if lines.count > room {
            droppedSinceLastBatch += lines.count - room
        }
        queue.prepend(Array(lines.suffix(room)))
    }

    private func markSent() {
        queueLock.lock()
        lastSendAt = now()
        queueLock.unlock()
    }

    private func post(_ body: Data, token accessToken: String) async {
        let request = Self.request(url: endpoint, body: body, token: accessToken)
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 401 {
                // The provider must mint a fresh token — the same cached value was just refused —
                // and the batch is re-sent once. That re-send is its one retry.
                guard let refreshed = await token(true), !refreshed.isEmpty else { return }
                let retry = Self.request(url: endpoint, body: body, token: refreshed)
                markSent()
                _ = try? await session.data(for: retry)
                return
            }
            if (500..<600).contains(http.statusCode) {
                await retryOnce(request)
            }
            // Any other 4xx is dropped without a retry.
        } catch {
            // A transient failure (no connection, timeout) is retried once.
            if let urlError = error as? URLError,
               [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost].contains(urlError.code) {
                await retryOnce(request)
            }
        }
    }

    /// Inline on the same ordered flow as the first send, after the same spacing, and the retry
    /// counts as a send for the spacing that follows it.
    private func retryOnce(_ request: URLRequest) async {
        try? await Task.sleep(nanoseconds: UInt64(Self.minimumSendSpacing * 1_000_000_000))
        markSent()
        _ = try? await session.data(for: request)
    }

    private static func request(url: URL, body: Data, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    // MARK: - Batching and body

    static func body(_ batch: OutgoingBatch, fields: BatchFields) -> Data? {
        let encoder = JSONEncoder()
        // camelCase would rename `request_id` on the way out; the coding keys are the route's.
        encoder.keyEncodingStrategy = .useDefaultKeys
        let payload = Payload(
            fields: fields,
            dropped: batch.dropped,
            lines: batch.payloadLines
        )
        return try? encoder.encode(payload)
    }

    /// The encoded size of one line inside the body, for the running batch total.
    static func lineSize(_ line: Payload.Line) -> Int {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .useDefaultKeys
        return (try? encoder.encode(line))?.count ?? 0
    }

    /// The cut is in UTF-8 bytes, on a character boundary, so a multibyte message never ends
    /// mid-character.
    static func cutToLimit(_ message: String) -> (String, Bool) {
        guard message.utf8.count > maxLineBytes else { return (message, false) }
        var cut = ""
        var bytes = 0
        for character in message {
            let width = String(character).utf8.count
            if bytes + width > maxLineBytes { break }
            cut.append(character)
            bytes += width
        }
        return (cut, true)
    }

    private static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    struct Payload: Encodable {
        struct Line: Encodable {
            var ts: String
            let level: String
            let tag: String
            let message: String
            let requestId: String?
            let cut: Bool?

            enum CodingKeys: String, CodingKey {
                case ts
                case level
                case tag
                case message
                case requestId = "request_id"
                case cut
            }
        }

        let installId: String
        let platform: String
        let appVersion: String
        let build: String
        let commit: String
        let dropped: Int
        let lines: [Line]

        init(fields: BatchFields, dropped: Int, lines: [Line]) {
            installId = fields.installId
            platform = fields.platform
            appVersion = fields.appVersion
            build = fields.build
            commit = fields.commit
            self.dropped = dropped
            self.lines = lines
        }

        enum CodingKeys: String, CodingKey {
            case installId = "install_id"
            case platform
            case appVersion = "app_version"
            case build
            case commit
            case dropped
            case lines
        }
    }
}
#endif
