import Foundation
import PocketCastsUtils

/// Client for the Auris account routes (accounts.md "Routes"): the single
/// sign-in screen's backend and the session refresh.
///
/// JSON in, JSON out. A session is
/// `{ "access_token", "refresh_token", "expires_in", "account": { "id", "email" } }`;
/// every error is `{ "error": "<code>" }` carrying the HTTP status. The same
/// session serves sync, the cloud assistant and voice sharing.
public struct AccountSession: Equatable, Codable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresInBackground: Int
    public let accountId: String
    public let accountEmail: String?
    /// Whether the account has accepted the CURRENT terms version
    /// (accounts.md "Terms acceptance"). Defaults to true: the server's
    /// session always carries it, but an absent field must not lock the app.
    public let accountTermsCurrent: Bool

    enum RootKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case account
    }
    enum AccountKeys: String, CodingKey {
        case id
        case email
        case termsCurrent = "terms_current"
    }

    public init(accessToken: String, refreshToken: String, expiresInBackground: Int, accountId: String, accountEmail: String?, accountTermsCurrent: Bool = true) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresInBackground = expiresInBackground
        self.accountId = accountId
        self.accountEmail = accountEmail
        self.accountTermsCurrent = accountTermsCurrent
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        guard let access = try? root.decode(String.self, forKey: .accessToken), !access.isEmpty else {
            throw DecodingError.valueNotFound(String.self, .init(codingPath: root.codingPath, debugDescription: "session has no access_token"))
        }
        accessToken = access
        // The refresh token may be absent on a terms-acceptance renewal (the
        // stored one is kept); "" reads as "no new refresh token". The refresh
        // route always carries one, and its commit keeps the stored token on
        // an empty field, so this tolerance cannot drop a real refresh token.
        refreshToken = (try? root.decode(String.self, forKey: .refreshToken)) ?? ""
        expiresInBackground = (try? root.decode(Int.self, forKey: .expiresIn)) ?? 0
        let account = try root.nestedContainer(keyedBy: AccountKeys.self, forKey: .account)
        accountId = try account.decode(String.self, forKey: .id)
        accountEmail = try? account.decode(String.self, forKey: .email)
        // Absent means accepted (a session that never reported the field is
        // not locked out); a malformed value must not read as accepted.
        do {
            accountTermsCurrent = try account.decodeIfPresent(Bool.self, forKey: .termsCurrent) ?? true
        } catch {
            accountTermsCurrent = false
        }
    }

    public func encode(to encoder: Encoder) throws {
        var root = encoder.container(keyedBy: RootKeys.self)
        try root.encode(accessToken, forKey: .accessToken)
        try root.encode(refreshToken, forKey: .refreshToken)
        try root.encode(expiresInBackground, forKey: .expiresIn)
        var account = root.nestedContainer(keyedBy: AccountKeys.self, forKey: .account)
        try account.encode(accountId, forKey: .id)
        try account.encode(accountEmail, forKey: .email)
        try account.encode(accountTermsCurrent, forKey: .termsCurrent)
    }
}

/// Error from an account route. `code` is the API's machine code from the
/// `{ "error": "<code>" }` body (`invalid_code`, …); `invalidSession` marks a
/// response the client cannot interpret as a session.
public enum AccountAPIError: Error, Equatable {
    case api(status: Int, code: String)
    case invalidSession
    case transport(String)
}

public protocol AccountAPIConnecting {
    func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse)
}

public struct URLSessionAccountAPIConnector: AccountAPIConnecting {
    public init() {}
    public func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AccountAPIError.transport("non-HTTP response")
        }
        return (data, http)
    }
}

public struct AccountApiClient {
    /// Paths, per accounts.md "Routes".
    public static let emailCodePath = "api/v1/account/email-code"
    public static let emailPath = "api/v1/account/email"
    public static let googlePath = "api/v1/account/google"
    public static let applePath = "api/v1/account/apple"
    public static let termsPath = "api/v1/account/terms"
    public static let refreshPath = "api/v1/account/refresh"
    public static let deletePath = "api/v1/account"

    private let baseURLProvider: () -> String
    private let connector: AccountAPIConnecting

    public init(baseURLProvider: @escaping () -> String = { ServerConstants.Urls.api() }, connector: AccountAPIConnecting = URLSessionAccountAPIConnector()) {
        self.baseURLProvider = baseURLProvider
        self.connector = connector
    }

    // MARK: - Routes

    /// `POST /api/v1/account/email-code` — always `202` (limits answer the same
    /// way and send nothing, so the response reveals nothing about accounts).
    public func sendEmailCode(email: String) async throws {
        _ = try await post(path: Self.emailCodePath, body: ["email": email], expect: 202)
    }

    /// `POST /api/v1/account/email` — sign in with `email` and `code`.
    public func signIn(email: String, code: String) async throws -> AccountSession {
        try await session(for: post(path: Self.emailPath, body: ["email": email, "code": code, "terms_version": TermsOfService.currentVersion], expect: 200))
    }

    /// `POST /api/v1/account/google` — sign in with a Google `id_token`.
    public func signInGoogle(idToken: String) async throws -> AccountSession {
        try await session(for: post(path: Self.googlePath, body: ["id_token": idToken, "terms_version": TermsOfService.currentVersion], expect: 200))
    }

    /// `POST /api/v1/account/apple` — sign in with the Apple identity token and
    /// authorization code (iOS sends both; the server exchanges the code and
    /// later revokes the stored refresh token on deletion).
    public func signInApple(identityToken: String, authorizationCode: String) async throws -> AccountSession {
        try await session(for: post(path: Self.applePath, body: ["identity_token": identityToken, "authorization_code": authorizationCode, "terms_version": TermsOfService.currentVersion], expect: 200))
    }

    /// `POST /api/v1/account/terms` — accept the current terms. An older
    /// server answers `204`; the current one answers `200` with a renewed
    /// session (`access_token`, `expires_in`, `account` with its
    /// `terms_current` — the refresh token may be absent, in which case the
    /// stored one is kept, so the decoded session's `refreshToken` reads `""`).
    /// Returns the renewed session, or nil on a `204`. An older version still
    /// answers `409 terms_outdated`. Carries the session's access token: the
    /// person is held precisely while accepting, so the route is exempt from
    /// the credential hold and must present its own.
    public func acceptTerms(accessToken: String? = nil) async throws -> AccountSession? {
        var request = try request(method: "POST", path: Self.termsPath, body: ["terms_version": TermsOfService.currentVersion])
        if let accessToken, !accessToken.isEmpty {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, http) = try await connector.send(request: request)
        switch http.statusCode {
        case 204:
            return nil
        case 200:
            guard let data, let session = try? JSONDecoder().decode(AccountSession.self, from: data) else {
                throw AccountAPIError.api(status: 200, code: Self.errorCode(from: data))
            }
            return session
        default:
            throw AccountAPIError.api(status: http.statusCode, code: Self.errorCode(from: data))
        }
    }

    /// `POST /api/v1/account/refresh` — rotate the session.
    public func refresh(refreshToken: String) async throws -> AccountSession {
        try await session(for: post(path: Self.refreshPath, body: ["refresh_token": refreshToken], expect: 200))
    }

    /// `DELETE /api/v1/account` — delete the signed-in account, `204`.
    public func deleteAccount(accessToken: String) async throws {
        var request = try request(method: "DELETE", path: Self.deletePath, body: nil as [String: String]?)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (_, http) = try await connector.send(request: request)
        guard http.statusCode == 204 else {
            throw AccountAPIError.api(status: http.statusCode, code: Self.errorCode(from: nil))
        }
    }

    // MARK: - Plumbing

    private func request(method: String, path: String, body: [String: String]?) throws -> URLRequest {
        var components = URLComponents(string: baseURLProvider())!
        components.path = "/" + path
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        AurisRequestID.apply(to: &request, label: "AccountAPI")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    @discardableResult
    private func post(path: String, body: [String: String], expect status: Int) async throws -> (Data?, HTTPURLResponse) {
        let request = try request(method: "POST", path: path, body: body)
        let (data, http) = try await connector.send(request: request)
        guard http.statusCode == status else {
            throw AccountAPIError.api(status: http.statusCode, code: Self.errorCode(from: data))
        }
        return (data, http)
    }

    private func session(for response: (Data?, HTTPURLResponse)) throws -> AccountSession {
        guard let data = response.0 else { throw AccountAPIError.invalidSession }
        do {
            return try JSONDecoder().decode(AccountSession.self, from: data)
        } catch {
            FileLog.shared.addMessage("AccountAPI: session decode failed — \(error)")
            throw AccountAPIError.invalidSession
        }
    }

    static func errorCode(from data: Data?) -> String {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = object["error"] as? String, !code.isEmpty
        else { return "unknown_error" }
        return code
    }
}

public extension APIError {
    /// Maps an account-route error onto the APIError surface the app already
    /// renders. Rejections (400/401) are local faults — retry pointless; 503 is
    /// retryable; transport failures are connectivity.
    init(accountError: AccountAPIError) {
        switch accountError {
        case .api(let status, _) where status == 400 || status == 401:
            self = .TOKEN_DEAUTH
        case .api(503, _):
            self = .NO_CONNECTION
        case .transport:
            self = .NO_CONNECTION
        default:
            self = .UNKNOWN
        }
    }
}
