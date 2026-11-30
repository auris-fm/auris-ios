import Foundation
import Network

/// A tiny loopback HTTP server that answers every GET with the same fixed bytes.
/// It exists so download fixtures can point episode URLs at `http://127.0.0.1:<port>/…`
/// instead of a real host: the tests prove their bookkeeping against a download that
/// actually runs, without leaving the machine. The network guard exempts loopback.
final class LoopbackDownloadServer {
    static let shared = LoopbackDownloadServer()

    /// Non-empty placeholder bytes; sizes here are irrelevant to the download bookkeeping.
    static let body = Data(repeating: 0x41, count: 2048)

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "loopback-download-server")
    private(set) var port: UInt16 = 0

    /// Starts the listener once and returns the base URL for fixtures.
    func baseURL() -> URL {
        if listener == nil { start() }
        // The listener binds an ephemeral port; wait until it reports one.
        let deadline = Date().addingTimeInterval(5)
        while port == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        precondition(port != 0, "loopback download server failed to start")
        return URL(string: "http://127.0.0.1:\(port)/")!
    }

    func url(path: String) -> URL {
        baseURL().appendingPathComponent(path)
    }

    private func start() {
        do {
            let params = NWParameters.tcp
            let listener = try NWListener(using: params, on: .any)
            listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state { self?.port = listener.port?.rawValue ?? 0 }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            preconditionFailure("loopback download server could not listen: \(error)")
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection)
    }

    private func receiveRequest(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, data.contains("\r\n\r\n".data(using: .utf8)!) else {
                connection.cancel()
                return
            }
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(Self.body.count)\r\nConnection: close\r\n\r\n"
            let payload = head.data(using: .utf8)! + Self.body
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
