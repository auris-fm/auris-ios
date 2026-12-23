import Foundation

/// The app-facing entry to the session's access token for the routes a held
/// person still needs — accepting the updated terms and deleting the account
/// (accounts.md "Terms acceptance"). While the terms are not current, held
/// requests never reach TokenHelper's refresh path, so nothing else would
/// renew an expired token.
public enum AurisAccountSession {
    /// The session bearer to put on an Auris request, or nil while the terms
    /// are not current (the hold: a held session sends nothing). The one
    /// accessor the app's own request paths read — the cloud credential
    /// provider (assistant, voice sharing, fingerprint fetch) uses it here.
    public static func requestBearer() -> String? {
        TokenHelper.shared.requestBearer()
    }

    /// The stored session bearer, or nil while the terms are not current —
    /// never acquires. For a caller that starts its own background acquire
    /// when the read is empty (the cloud credential provider's token reader).
    public static func storedBearer() -> String? {
        TokenHelper.shared.storedBearer()
    }

    /// The stored access token if it is still valid; otherwise refreshes
    /// through `/api/v1/account/refresh` and commits the new session.
    public static func freshAccessToken() async throws -> String {
        try await TokenHelper.shared.freshAccessToken()
    }

    /// Deletes the signed-in account: refresh an expired access token first
    /// (deletion is exempt from the terms hold, so nothing else refreshes it),
    /// then `DELETE /api/v1/account` with it.
    public static func deleteAccount(using client: AccountApiClient = AccountApiClient(),
                                     freshToken: () async throws -> String = { try await freshAccessToken() }) async throws {
        let token = try await freshToken()
        try await client.deleteAccount(accessToken: token)
    }
}
