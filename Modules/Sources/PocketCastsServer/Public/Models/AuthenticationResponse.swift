import Foundation

public struct AuthenticationResponse: Codable {
    public var localAttempt: AuthenticationAttempt? = nil
    /// The Auris session's `terms_current` fact, carried from sign-in and
    /// refresh into the commit so `ServerSettings.accountTermsCurrent` always
    /// describes the session in hand. Nil from legacy responses.
    public var accountTermsCurrent: Bool? = nil
    /// The session's `expires_in` in seconds (Auris sessions only): the
    /// commit stores an absolute expiry from it so a held session can tell a
    /// live access token from an expired one (`TokenHelper.freshAccessToken`).
    public var expiresIn: Int? = nil
    private enum CodingKeys: String, CodingKey { case token, uuid, email, refreshToken, isNewAccount, accountTermsCurrent, expiresIn }
    public let token: String?
    public let uuid: String?
    public let email: String?
    public let refreshToken: String?
    public let isNewAccount: Bool?

    internal init(token: String?, uuid: String?, email: String?, refreshToken: String?, isNewAccount: Bool? = nil) {
        self.token = token
        self.uuid = uuid
        self.email = email
        self.refreshToken = refreshToken
        self.isNewAccount = isNewAccount
    }

    /// From the JSON `login_pocket_casts` endpoint.
    ///
    /// Unlike `Api_UserLoginResponse`, this response carries a refresh token, so a password sign-in
    /// can leave the app holding a credential it can actually renew. An empty value is treated as
    /// absent rather than stored as a blank credential.
    internal init(from apiResponse: PocketCastsLoginResponse) {
        token = apiResponse.accessToken.flatMap { $0.isEmpty ? nil : $0 }
        uuid = apiResponse.uuid.flatMap { $0.isEmpty ? nil : $0 }
        email = apiResponse.email.flatMap { $0.isEmpty ? nil : $0 }
        refreshToken = apiResponse.refreshToken.flatMap { $0.isEmpty ? nil : $0 }
        isNewAccount = apiResponse.isNew ?? false
    }

    internal init(from apiResponse: Api_UserLoginResponse) {
        token = apiResponse.token.isEmpty ? nil : apiResponse.token
        uuid = apiResponse.uuid.isEmpty ? nil : apiResponse.uuid
        email = apiResponse.email.isEmpty ? nil : apiResponse.email
        refreshToken = nil
        isNewAccount = false
    }

    internal init(from apiResponse: Api_TokenLoginResponse) {
        token = apiResponse.accessToken.isEmpty ? nil : apiResponse.accessToken
        uuid = apiResponse.uuid.isEmpty ? nil : apiResponse.uuid
        email = apiResponse.email.isEmpty ? nil : apiResponse.email
        refreshToken = apiResponse.refreshToken
        isNewAccount = apiResponse.isNew
    }

    /// From an Auris account session (`/api/v1/account/*`, accounts.md).
    /// The Auris routes never create an account as a side effect of sign-in
    /// except through first-use; `isNewAccount` is true only on the very first
    /// sign-in of an identity, which the session alone cannot tell us, so it is
    /// false and the account-created flow is driven elsewhere.
    public init(session: AccountSession) {
        token = session.accessToken
        uuid = session.accountId
        email = session.accountEmail
        refreshToken = session.refreshToken
        isNewAccount = false
        accountTermsCurrent = session.accountTermsCurrent
        expiresIn = session.expiresInBackground
    }
}
