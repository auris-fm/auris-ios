import Foundation
import PocketCastsServer
import PocketCastsUtils

/// Serves the ONE session's access token — the same token sync sends as its
/// Bearer — to the cloud assistant, voice sharing and the fingerprint fetch
/// (accounts.md: the app uses the same session for sync and the assistant).
///
/// The old exchange (CloudAccountSessionCredentialProvider → verifier
/// `/api/v1/auth/token`, then `/api/v1/auth/refresh`) is gone: those routes
/// retire with the accounts cutover, and the session access token is renewed
/// by TokenHelper through `POST /api/v1/account/refresh`.
///
/// Postures kept from the seam: fail closed with no token (callers dial
/// nothing), and `token()` never blocks on network — a missing token starts a
/// background acquire and reports nil for this call.
final class CloudSyncSessionTokenProvider: CloudTokenProviding {
    private let tokenReader: () -> String?
    private let invalidate: (String?) -> Void
    private let acquire: () -> String?

    init(
        tokenReader: (() -> String?)? = nil,
        invalidate: ((String?) -> Void)? = nil,
        acquire: (() -> String?)? = nil
    ) {
        // `storedBearer()` is the hold-aware read of the session bearer: nil
        // while the terms are held, so a held session dials nothing here. It
        // never acquires — this provider runs its own background `acquire`
        // when the read is empty.
        self.tokenReader = tokenReader ?? { AurisAccountSession.storedBearer() }
        self.invalidate = invalidate ?? { ServerSettings.invalidateAccessToken($0) }
        self.acquire = acquire ?? { MainServerHandler.shared.syncSessionAccessToken() }
    }

    func token() async -> String? {
        if let token = tokenReader(), !token.isEmpty { return token }
        // Off the turn path: a background acquire, so the next call carries a
        // token. This call stays nil (fail closed).
        DispatchQueue.global().async { [acquire] in
            _ = acquire()
        }
        return nil
    }

    func prepare() async {
        if tokenReader()?.isEmpty != false {
            _ = await Task.detached(priority: .utility) { [acquire] in
                acquire()
            }.value
        }
    }

    func handleUnauthorized() async {
        await handleUnauthorized(rejectedToken: tokenReader())
    }

    /// Only the *current* session token's rejection clears anything: a stale
    /// token that was already renewed must not drop the fresh one.
    func handleUnauthorized(rejectedToken: String?) async {
        guard let rejectedToken, !rejectedToken.isEmpty, rejectedToken == tokenReader() else { return }
        invalidate(rejectedToken)
        DispatchQueue.global().async { [acquire] in
            _ = acquire()
        }
    }
}
