import Foundation


/// Sends the app's own log lines to the staging Worker, which writes them to Workers Logs, so an
/// agent can diagnose a test device without attaching it to a computer (debug-log-upload.md).
///
/// Compiled only under `STAGING`, which only the `Debug` configuration sets, so a store build has
/// no uploader in it at all. The route exists only on the staging deployment.
///
/// The line's own thread never blocks: appending to the queue is a constant-time operation behind
/// a lock, and redaction, cutting and serialising happen on the sender's queue.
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

    private let queueLock = NSLock()
    private var queue: [Line] = []
    private var droppedSinceLastBatch = 0

    private let senderQueue = DispatchQueue(label: "fm.auris.debug-log-send", qos: .utility)
    private let fields: () -> BatchFields
    private let token: () async -> String?
    private let session: URLSession
    private let endpoint: URL
    private let now: () -> Date
    /// Applied to each line's message on the sender's queue, never on the logging thread.
    private let transform: (String) -> String

    private var timer: DispatchSourceTimer?
    private var lastSendAt: Date?

    /// The voice turn whose `request_id` new lines carry. Set by the voice pipeline for the length
    /// of a turn, so lines logged during it can be found together with the turn's own lines.
    private let requestIdLock = NSLock()
    private var currentRequestId: String?

    init(
        endpoint: URL,
        fields: @escaping () -> BatchFields,
        token: @escaping () async -> String?,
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
        queue.append(line)
        if queue.count > Self.maxQueueLines {
            let overflow = queue.count - Self.maxQueueLines
            queue.removeFirst(overflow)
            droppedSinceLastBatch += overflow
        }
        queueLock.unlock()
    }

    // MARK: - Sending

    /// Starts the timer that sends while lines are queued. Called once, at launch.
    func start() {
        senderQueue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.senderQueue)
            timer.schedule(deadline: .now() + Self.sendInterval, repeating: Self.sendInterval)
            timer.setEventHandler { [weak self] in self?.flush() }
            timer.resume()
            self.timer = timer
        }
    }

    /// The app is leaving the foreground, so send what is queued now rather than waiting for the
    /// timer, which may not get another tick.
    func flushForBackground() {
        senderQueue.async { [weak self] in self?.flush() }
    }

    /// Synchronous variant for tests and for the last chance before suspension. Returns the
    /// request it sent, if it sent one, so a test can await the outcome.
    @discardableResult
    func flush() -> Task<Void, Never>? {
        guard let batch = takeBatch() else { return nil }
        // Two sends are always at least a second apart, so the timer and a background send never
        // collide on the server's view of the rate.
        if let lastSendAt, now().timeIntervalSince(lastSendAt) < Self.minimumSendSpacing {
            putBack(batch.lines, dropped: batch.dropped)
            return nil
        }
        lastSendAt = now()
        return Task { [weak self] in
            guard let self else { return }
            await self.send(batch)
        }
    }

    struct Batch {
        let lines: [Line]
        let dropped: Int
    }

    private func takeBatch() -> Batch? {
        queueLock.lock()
        defer { queueLock.unlock() }
        guard !queue.isEmpty else { return nil }
        let lines = Array(queue.prefix(Self.maxBatchLines))
        queue.removeFirst(lines.count)
        let dropped = droppedSinceLastBatch
        droppedSinceLastBatch = 0
        return Batch(lines: lines, dropped: dropped)
    }

    private func putBack(_ lines: [Line], dropped: Int) {
        queueLock.lock()
        queue.insert(contentsOf: lines, at: 0)
        droppedSinceLastBatch += dropped
        if queue.count > Self.maxQueueLines {
            queue.removeFirst(queue.count - Self.maxQueueLines)
        }
        queueLock.unlock()
    }

    private func send(_ batch: Batch) async {
        guard let accessToken = await token(), !accessToken.isEmpty else {
            // Signed out: nothing is sent, and the queue keeps only its newest lines.
            let kept = Array(batch.lines.suffix(Self.maxQueueLines))
            queueLock.lock()
            queue = kept + queue
            if queue.count > Self.maxQueueLines {
                queue.removeFirst(queue.count - Self.maxQueueLines)
            }
            queueLock.unlock()
            return
        }
        let redacted = Batch(
            lines: batch.lines.map {
                Line(timestamp: $0.timestamp, level: $0.level, tag: $0.tag, message: transform($0.message), requestId: $0.requestId)
            },
            dropped: batch.dropped
        )
        guard let body = Self.body(redacted, fields: fields()) else { return }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer " + accessToken, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }
            if http.statusCode == 401 {
                // A 401 refreshes the token and re-sends the batch once; that re-send is its one retry.
                if let refreshed = await token(), !refreshed.isEmpty, refreshed != accessToken {
                    request.setValue("Bearer " + refreshed, forHTTPHeaderField: "Authorization")
                    _ = try? await session.data(for: request)
                }
                return
            }
            if (500..<600).contains(http.statusCode) {
                retryOnce(batch, request)
            }
            // Any other 4xx is dropped without a retry.
        } catch {
            // A transient failure (no connection, timeout) is retried once, on its own.
            if let urlError = error as? URLError,
               [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotConnectToHost].contains(urlError.code) {
                retryOnce(batch, request)
            }
        }
    }

    private func retryOnce(_ batch: Batch, _ request: URLRequest) {
        Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: UInt64(Self.minimumSendSpacing * 1_000_000_000))
            _ = try? await self.session.data(for: request)
        }
    }

    // MARK: - Body

    static func body(_ batch: Batch, fields: BatchFields) -> Data? {
        let encoder = JSONEncoder()
        // camelCase would rename `request_id` on the way out; the coding keys are the route's.
        encoder.keyEncodingStrategy = .useDefaultKeys
        let payload = Payload(
            fields: fields,
            dropped: batch.dropped,
            lines: batch.lines.map { line in
                let (text, cut) = cutToLimit(line.message)
                return Payload.Line(
                    ts: iso8601(line.timestamp),
                    level: line.level,
                    tag: line.tag,
                    message: text,
                    requestId: line.requestId,
                    cut: cut ? true : nil
                )
            }
        )
        // Timestamps are written by the encoder's custom strategy on the lines; the outer object
        // keeps the fields flat, as the route reads them.
        return try? encoder.encode(payload)
    }

    private static func cutToLimit(_ message: String) -> (String, Bool) {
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
