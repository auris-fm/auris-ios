import Foundation
import PocketCastsUtils

/// The request-id convention (cloud-api.md): every Auris request carries an
/// `X-Request-Id`, and the client logs it so an app log line matches the
/// server's. One UUID per request.
public enum AurisRequestID {
    public static let headerName = "X-Request-Id"

    /// Generates a fresh request id and logs it with `label`, so a log line
    /// and the request it belongs to share the same id.
    public static func makeAndLog(label: String) -> String {
        let id = UUID().uuidString
        FileLog.shared.addMessage("[\(label)] X-Request-Id \(id)")
        return id
    }

    /// Sets a fresh, logged request id on the request. Returns the id so the
    /// caller can correlate later log lines with it.
    @discardableResult
    public static func apply(to request: inout URLRequest, label: String) -> String {
        let id = makeAndLog(label: label)
        request.setValue(id, forHTTPHeaderField: headerName)
        return id
    }
}
