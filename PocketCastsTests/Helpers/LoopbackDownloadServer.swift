import Foundation
import Network

/// A tiny loopback HTTP server that answers every GET with the same fixed bytes.
/// It exists so download fixtures can point episode URLs at `http://127.0.0.1:<port>/…`
/// instead of a real host: the tests prove their bookkeeping against a download that
/// actually runs, without leaving the machine. The network guard exempts loopback.
enum LoopbackDownloadServerError: Error {
    /// The listener failed to bind or start.
    case serverFailed(Error)
    /// The listener did not report a bound port within the bounded wait.
    case notReady
}

final class LoopbackDownloadServer {
    static let shared = LoopbackDownloadServer()

    /// Non-empty placeholder bytes; sizes here are irrelevant to the download bookkeeping.
    static let body = Data(repeating: 0x41, count: 2048)

    /// Gate for IN-FLIGHT downloads: while a gate is armed, every request is answered
    /// only when the gate releases (or at teardown), so a test can assert cancellation
    /// and retry bookkeeping against a download that has NOT completed underneath it.
    /// One gate at a time; `armGate()` before the download starts, `releaseGate()` when
    /// the assertions need the bytes to flow.
    private let gateLock = NSLock()
    private var gateIsArmed = false
    private var pendingConnections: [NWConnection] = []

    /// Withhold the 200 until `releaseGate()`. Teardown-safe: `releaseGate()` also
    /// answers anything still held when the test ends without releasing.
    func armGate() {
        gateLock.lock()
        gateIsArmed = true
        pendingConnections = []
        gateLock.unlock()
    }

    func releaseGate() {
        gateLock.lock()
        gateIsArmed = false
        let pending = pendingConnections
        pendingConnections = []
        gateLock.unlock()
        for connection in pending {
            sendBody(on: connection)
        }
    }

    /// Releases anything still held (call from test teardown so a leaked gate cannot
    /// hang a later suite's downloads).
    func teardown() {
        releaseGate()
    }

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "loopback-download-server")
    private let stateLock = NSLock()
    /// Serializes the ONE-TIME listener creation: two tests racing `baseURL()` must not
    /// both observe `listener == nil` and start two listeners.
    private let creationLock = NSLock()
    private var portValue: UInt16 = 0
    private var startError: Error?

    /// Binds the listener ONCE, waits for it to become ready (or fail), and returns the
    /// base URL for fixtures. The listener binds 127.0.0.1 ONLY — the fixture must not be
    /// reachable from another machine. Bind failure and readiness timeout are THROWN, so
    /// the calling test fails alone; a crash here would take the whole test process down.
    func baseURL() throws -> URL {
        creationLock.lock()
        if listener == nil { start() }
        creationLock.unlock()
        // Readiness is delivered on the listener queue and stored under the lock; the
        // bounded wait below cannot read a torn port or miss a failure.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            stateLock.lock()
            let ready = portValue != 0
            let error = startError
            stateLock.unlock()
            if ready {
                stateLock.lock()
                let p = portValue
                stateLock.unlock()
                return URL(string: "http://127.0.0.1:\(p)/")!
            }
            if let error {
                throw LoopbackDownloadServerError.serverFailed(error)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw LoopbackDownloadServerError.notReady
    }

    func url(path: String) throws -> URL {
        try baseURL().appendingPathComponent(path)
    }

    private func start() {
        do {
            let params = NWParameters.tcp
            // Loopback ONLY: a fixture server must not listen on every interface.
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.stateLock.lock()
                    self.portValue = listener.port?.rawValue ?? 0
                    self.stateLock.unlock()
                case .failed(let error):
                    self.stateLock.lock()
                    self.startError = error
                    self.stateLock.unlock()
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            stateLock.lock()
            startError = error
            stateLock.unlock()
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffered: Data())
    }

    /// Reads until the request's header terminator has arrived. A single TCP receive
    /// may deliver only a fragment of the request head, so fragments accumulate until
    /// the `\r\n\r\n` terminator is seen before anything is answered.
    private func receiveRequest(on connection: NWConnection, buffered: Data) {
        let terminator = Data("\r\n\r\n".data(using: .utf8)!)
        guard buffered.range(of: terminator) == nil else {
            respond(on: connection, path: Self.requestPath(buffered))
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, error == nil, !isComplete else {
                connection.cancel()
                return
            }
            var accumulated = buffered
            if let data { accumulated.append(data) }
            if accumulated.range(of: terminator) != nil {
                self.respond(on: connection, path: Self.requestPath(accumulated))
            } else {
                self.receiveRequest(on: connection, buffered: accumulated)
            }
        }
    }

    /// The request target from the head's first line ("GET /x HTTP/1.1").
    private static func requestPath(_ head: Data) -> String? {
        guard let text = String(data: head.prefix(8 * 1024), encoding: .utf8),
              let firstLine = text.split(separator: "\r\n").first
        else { return nil }
        let parts = firstLine.split(separator: " ")
        return parts.count >= 2 ? String(parts[1]) : nil
    }

    /// Per-path response bytes. When a served request's path matches a key here
    /// (leading "/" included), the answer carries those bytes instead of `body` —
    /// fixtures that need distinct content per URL (e.g. TTS model manifests
    /// whose SHA-256 pins are checked) set entries before downloading.
    private static let pathLock = NSLock()
    private static var pathBodies: [String: Data] = [:]
    static func setPathBody(path: String, data: Data?) {
        pathLock.lock()
        pathBodies[path] = data
        pathLock.unlock()
    }
    static func clearPathBodies() {
        pathLock.lock()
        pathBodies.removeAll()
        delayLock.lock()
        pathDelays.removeAll()
        delayLock.unlock()
        pathLock.unlock()
    }

    /// Per-path response delay in seconds. Used to hold an in-flight download
    /// deterministically while another operation (delete) runs.
    private static let delayLock = NSLock()
    private static var pathDelays: [String: Double] = [:]
    static func setPathDelay(path: String, seconds: Double) {
        delayLock.lock()
        pathDelays[path] = seconds
        delayLock.unlock()
    }

    /// Request counter per path, for asserting how many times a URL was
    /// actually fetched (single-flight and resume evidence).
    private static let countLock = NSLock()
    private static var pathCounts: [String: Int] = [:]
    static func requestCount(path: String) -> Int {
        countLock.lock(); defer { countLock.unlock() }
        return pathCounts[path] ?? 0
    }
    static func resetRequestCounts() {
        countLock.lock(); pathCounts.removeAll(); countLock.unlock()
    }

    private func respond(on connection: NWConnection, path: String?) {
        gateLock.lock()
        let gateArmed = gateIsArmed
        if gateArmed {
            pendingConnections.append(connection)
            gateLock.unlock()
            return
        }
        gateLock.unlock()
        sendBody(on: connection, path: path)
    }

    private func sendBody(on connection: NWConnection, path: String? = nil) {
        if let path {
            Self.countLock.lock()
            Self.pathCounts[path, default: 0] += 1
            Self.countLock.unlock()
        }
        Self.pathLock.lock()
        let payloadBody = (path.flatMap { Self.pathBodies[$0] }) ?? Self.body
        Self.delayLock.lock()
        let delay = path.flatMap { Self.pathDelays[$0] } ?? 0
        Self.delayLock.unlock()
        Self.pathLock.unlock()
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(payloadBody.count)\r\nConnection: close\r\n\r\n"
        let payload = head.data(using: .utf8)! + payloadBody
        let send = {
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: send)
        } else {
            send()
        }
    }
}
