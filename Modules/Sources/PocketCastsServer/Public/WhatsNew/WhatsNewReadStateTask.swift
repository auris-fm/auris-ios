import Foundation
import PocketCastsUtils

/// Syncs which What's New messages the user has read with their account, so a message read on one
/// device is read on the rest of them.
///
/// The server keeps a read flag per message and nothing else, and answers about the messages it's
/// asked about rather than about everything it holds: the catalog this build decoded is what the
/// read state is reconciled against, so a message the feed has dropped can't come back through it.
public struct WhatsNewReadStateTask: @unchecked Sendable {
    public enum WhatsNewReadStateError: Error {
        case requestFailed(statusCode: Int)
    }

    private let tokenHelper: TokenHelper
    private let isSignedIn: @Sendable () -> Bool

    public init() {
        self.init(tokenHelper: .shared)
    }

    init(tokenHelper: TokenHelper, isSignedIn: @escaping @Sendable () -> Bool = { SyncManager.isUserLoggedIn() }) {
        self.tokenHelper = tokenHelper
        self.isSignedIn = isSignedIn
    }

    /// Whether there's an account to sync with. Signed out, the read state stays on the device.
    public var canSync: Bool {
        isSignedIn()
    }

    /// What's New read state is device-only in Auris (sync plan): the
    /// `user/whats_new/*` routes have no Auris counterpart. The read state
    /// stays on the device and these are local no-ops.
    public func readMessageIDs(among messageIDs: some Collection<String>) async throws -> Set<String> {
        []
    }

    public func markAsRead(_ messageIDs: some Collection<String>) async throws {}

    public func markAsUnread(_ messageIDs: some Collection<String>) async throws {}

    private func send(_ messageIDs: some Collection<String>, to path: String, method: String) async throws -> Data? {
        let url = try URL(throwing: ServerConstants.Urls.api() + path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30.seconds)
        request.httpMethod = method
        request.setValue("application/octet-stream", forHTTPHeaderField: ServerConstants.HttpHeaders.contentType)
        request.setValue("application/octet-stream", forHTTPHeaderField: ServerConstants.HttpHeaders.accept)
        request.addLocalizationHeaders()

        var body = Api_UuidsRequest()
        body.uuids = Array(messageIDs)
        request.httpBody = try body.serializedData()

        let (response, data) = try await tokenHelper.callSecureUrl(request: request)

        let statusCode = response?.statusCode ?? ServerConstants.HttpConstants.serverError
        guard 200 ..< 300 ~= statusCode else {
            throw WhatsNewReadStateError.requestFailed(statusCode: statusCode)
        }
        return data
    }
}
