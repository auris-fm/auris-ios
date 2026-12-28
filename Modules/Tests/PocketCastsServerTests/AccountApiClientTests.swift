import XCTest
@testable import PocketCastsServer

final class AccountApiClientTests: XCTestCase {
    /// Records the request and answers a canned status/body.
    private final class StubConnector: AccountAPIConnecting {
        var lastRequest: URLRequest?
        var respond: (URLRequest) -> (Data?, HTTPURLResponse) = { _ in
            (nil, HTTPURLResponse(url: URL(string: "https://test")!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }

        func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
            lastRequest = request
            return respond(request)
        }
    }

    private func client(_ connector: StubConnector) -> AccountApiClient {
        AccountApiClient(baseURLProvider: { "https://api-staging.auris.fm/" }, connector: connector)
    }

    private func body(_ json: String) -> Data? { json.data(using: .utf8) }

    private func httpResponse(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api-staging.auris.fm")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private let sessionJSON = """
    {"access_token":"at","refresh_token":"rt","expires_in":900,"account":{"id":"uuid-1","email":"a@b.c"}}
    """

    // MARK: - Requests

    func test_sendEmailCode_postsJSONToEmailCodeRoute_andAccepts202() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (nil, self.httpResponse(202)) }
        try await client(connector).sendEmailCode(email: "a@b.c")
        let request = try XCTUnwrap(connector.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api-staging.auris.fm/api/v1/account/email-code")
        XCTAssertEqual(request.httpMethod, "POST")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(json["email"], "a@b.c")
    }

    func test_signInEmail_decodesSession() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(self.sessionJSON), self.httpResponse(200)) }
        let session = try await client(connector).signIn(email: "a@b.c", code: "123456")
        XCTAssertEqual(session.accessToken, "at")
        XCTAssertEqual(session.refreshToken, "rt")
        XCTAssertEqual(session.expiresInBackground, 900)
        XCTAssertEqual(session.accountId, "uuid-1")
        XCTAssertEqual(session.accountEmail, "a@b.c")
    }

    func test_signInGoogle_postsIdToken() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(self.sessionJSON), self.httpResponse(200)) }
        _ = try await client(connector).signInGoogle(idToken: "gtok")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])
        XCTAssertEqual(json["id_token"], "gtok")
        XCTAssertEqual(connector.lastRequest?.url?.absoluteString, "https://api-staging.auris.fm/api/v1/account/google")
    }

    func test_signInApple_postsBothTokens() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(self.sessionJSON), self.httpResponse(200)) }
        _ = try await client(connector).signInApple(identityToken: "itok", authorizationCode: "acode")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])
        XCTAssertEqual(json["identity_token"], "itok")
        XCTAssertEqual(json["authorization_code"], "acode")
    }

    func test_refresh_postsRefreshToken_andDecodesRotation() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(self.sessionJSON), self.httpResponse(200)) }
        let session = try await client(connector).refresh(refreshToken: "old-rt")
        XCTAssertEqual(try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])["refresh_token"], "old-rt")
        XCTAssertEqual(session.refreshToken, "rt")
    }

    func test_deleteAccount_sendsBearer_andExpects204() async throws {
        let connector = StubConnector()
        connector.respond = { _ in (nil, self.httpResponse(204)) }
        try await client(connector).deleteAccount(accessToken: "at")
        XCTAssertEqual(connector.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(connector.lastRequest?.url?.absoluteString, "https://api-staging.auris.fm/api/v1/account")
        XCTAssertEqual(connector.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer at")
    }

    // MARK: - Errors

    func test_wrongCode_surfacesApiErrorWithCode() async {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(#"{"error":"invalid_code"}"#), self.httpResponse(401)) }
        do {
            _ = try await client(connector).signIn(email: "a@b.c", code: "000000")
            XCTFail("expected throw")
        } catch let error as AccountAPIError {
            XCTAssertEqual(error, .api(status: 401, code: "invalid_code"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func test_malformedSessionBody_isInvalidSession() async {
        let connector = StubConnector()
        connector.respond = { _ in (self.body(#"{"nope":true}"#), self.httpResponse(200)) }
        do {
            _ = try await client(connector).signIn(email: "a@b.c", code: "123456")
            XCTFail("expected throw")
        } catch let error as AccountAPIError {
            XCTAssertEqual(error, .invalidSession)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func test_errorCode_isUnknownWithoutErrorBody() {
        XCTAssertEqual(AccountApiClient.errorCode(from: body(#"{"other":1}"#)), "unknown_error")
        XCTAssertEqual(AccountApiClient.errorCode(from: nil), "unknown_error")
    }

    // MARK: - Session strictness

    func test_sessionWithoutAccountEmail_decodes() throws {
        let json = #"{"access_token":"at","refresh_token":"rt","expires_in":1,"account":{"id":"u1"}}"#
        let session = try JSONDecoder().decode(AccountSession.self, from: XCTUnwrap(json.data(using: .utf8)))
        XCTAssertNil(session.accountEmail)
    }

    func test_sessionWithoutTokens_throws() {
        let json = #"{"account":{"id":"u1"}}"#
        XCTAssertThrowsError(try JSONDecoder().decode(AccountSession.self, from: XCTUnwrap(json.data(using: .utf8))))
    }
}

// MARK: - Terms (accounts.md "Terms acceptance")

final class AccountApiClientTermsTests: XCTestCase {
    private final class TermsStubConnector: AccountAPIConnecting {
        var lastRequest: URLRequest?
        var respond: (URLRequest) -> (Data?, HTTPURLResponse) = { _ in
            (nil, HTTPURLResponse(url: URL(string: "https://test")!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
            lastRequest = request
            return respond(request)
        }
    }

    private func client(_ connector: TermsStubConnector) -> AccountApiClient {
        AccountApiClient(baseURLProvider: { "https://api-staging.auris.fm/" }, connector: connector)
    }

    private func body(_ json: String) -> Data? { json.data(using: .utf8) }

    private func httpResponse(_ status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://api-staging.auris.fm")!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private let sessionWithTermsJSON = """
    {"access_token":"at","refresh_token":"rt","expires_in":900,"account":{"id":"uuid-1","email":"a@b.c","terms_current":false}}
    """

    /// Every sign-in route carries `terms_version`: the dated version the app
    /// showed. A missing or older version answers `409 terms_outdated`.
    func test_signInRoutes_carryTermsVersion() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(self.sessionWithTermsJSON), self.httpResponse(200)) }
        let api = client(connector)

        _ = try await api.signIn(email: "a@b.c", code: "123456")
        let emailJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])
        XCTAssertEqual(emailJSON["terms_version"], TermsOfService.currentVersion)

        _ = try await api.signInGoogle(idToken: "gtok")
        let googleJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])
        XCTAssertEqual(googleJSON["terms_version"], TermsOfService.currentVersion)

        _ = try await api.signInApple(identityToken: "itok", authorizationCode: "acode")
        let appleJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(connector.lastRequest?.httpBody)) as? [String: String])
        XCTAssertEqual(appleJSON["terms_version"], TermsOfService.currentVersion)
    }

    /// The session's `account.terms_current` decodes: false after signing in to
    /// an account that has not accepted the current version.
    func test_session_decodesTermsCurrent() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(self.sessionWithTermsJSON), self.httpResponse(200)) }
        let session = try await client(connector).signIn(email: "a@b.c", code: "123456")
        XCTAssertFalse(session.accountTermsCurrent)
    }

    func test_session_malformedTermsCurrent_doesNotReadAsAccepted() async throws {
        let malformed = """
        {"access_token":"at","refresh_token":"rt","expires_in":900,"account":{"id":"uuid-1","email":"a@b.c","terms_current":"yes"}}
        """
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(malformed), self.httpResponse(200)) }
        let session = try await client(connector).signIn(email: "a@b.c", code: "123456")
        XCTAssertFalse(session.accountTermsCurrent, "a malformed terms_current must not open the upload gate")
    }

    func test_session_defaultsTermsCurrentToTrue_whenAbsent() async throws {
        let plainSessionJSON = """
        {"access_token":"at","refresh_token":"rt","expires_in":900,"account":{"id":"uuid-1","email":"a@b.c"}}
        """
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(plainSessionJSON), self.httpResponse(200)) }
        let session = try await client(connector).signIn(email: "a@b.c", code: "123456")
        XCTAssertTrue(session.accountTermsCurrent)
    }

    /// `POST /api/v1/account/terms` carries the version and expects `204`.
    /// A held session's acceptance really does carry the token on the wire:
    /// the account client builds the request through TokenHelper.
    /// The routes the person needs while held carry their own credential: the
    /// account client sets a bearer on acceptance and deletion directly (it
    /// does not go through TokenHelper, so the hold cannot strip it).
    func test_acceptTerms_and_deleteAccount_carryTheAccessToken() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body("{}"), self.httpResponse(204)) }
        let client = client(connector)
        try await client.acceptTerms(accessToken: "held-access-token")
        XCTAssertEqual(connector.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer held-access-token")
        try await client.deleteAccount(accessToken: "held-access-token")
        XCTAssertEqual(connector.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer held-access-token")
    }

    /// Deletion refreshes an expired access token first (while the terms are
    /// not current the hold means nothing else refreshes it) and carries the
    /// refreshed token on DELETE /api/v1/account.
    func test_deleteAccount_usesTheRefreshedToken() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (nil, self.httpResponse(204)) }
        var asked = 0
        try await AurisAccountSession.deleteAccount(using: client(connector), freshToken: {
            asked += 1
            return "refreshed-token"
        })
        XCTAssertEqual(asked, 1, "deletion asks for a fresh token")
        XCTAssertEqual(connector.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(connector.lastRequest?.url?.path, "/api/v1/account")
        XCTAssertEqual(connector.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer refreshed-token")
    }

    func test_termsDatedURL_isTheVersionedPage() {
        XCTAssertEqual(TermsOfService.datedURL.absoluteString, "\(ServerConstants.Urls.termsOfUse)/\(TermsOfService.currentVersion)")
        XCTAssertTrue(TermsOfService.datedURL.absoluteString.hasSuffix("/2027-01-01"))
    }

    func test_acceptTerms_postsVersion_andExpects204() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (nil, self.httpResponse(204)) }
        try await client(connector).acceptTerms()
        let request = try XCTUnwrap(connector.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api-staging.auris.fm/api/v1/account/terms")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(json["terms_version"], TermsOfService.currentVersion)
    }

    /// The current server answers the acceptance with `200` and a renewed
    /// session: a new access token, `expires_in`, and the account object with
    /// its `terms_current`. The refresh token may be absent — the stored one
    /// is kept — so the decode tolerates that.
    func test_acceptTerms_200Body_returnsTheRenewedSession() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(#"{"access_token":"new-access","expires_in":3600,"account":{"id":"acc-1","email":"a@b.c","terms_current":true}}"#), self.httpResponse(200)) }
        let session = try await client(connector).acceptTerms()
        XCTAssertEqual(session?.accessToken, "new-access")
        XCTAssertEqual(session?.expiresInBackground, 3600)
        XCTAssertEqual(session?.accountTermsCurrent, true)
        XCTAssertEqual(session?.refreshToken, "", "no refresh token in the body: the stored one is kept")
    }

    /// A body that does carry a refresh token decodes with it.
    func test_acceptTerms_200Body_withRefreshToken_decodesIt() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":3600,"account":{"id":"acc-1","terms_current":true}}"#), self.httpResponse(200)) }
        let session = try await client(connector).acceptTerms()
        XCTAssertEqual(session?.refreshToken, "new-refresh")
    }

    /// An older server's `204` still means accepted, with nothing to swap.
    func test_acceptTerms_204_returnsNil() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (nil, self.httpResponse(204)) }
        let session = try await client(connector).acceptTerms()
        XCTAssertNil(session)
    }

    /// A non-accepted body (a `200` without an access token) is refused, not
    /// read as acceptance.
    func test_acceptTerms_200WithoutToken_throws() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(#"{"account":{"terms_current":true}}"#), self.httpResponse(200)) }
        do {
            _ = try await client(connector).acceptTerms()
            XCTFail("expected a decode refusal")
        } catch is DecodingError {
        } catch let AccountAPIError.api(status, _) {
            XCTAssertEqual(status, 200)
        }
    }

    /// The `200` acceptance commits through the one renewal path: an attempt
    /// begun before the request, a commit of the response's session. Access
    /// swapped, the stored refresh token kept when the body has none, expiry
    /// recorded, `terms_current` fed to the hold. Storage is injectable, so
    /// no test touches the keychain.
    func test_termsCommit_200_swapsAccess_keepsRefresh_setsExpiryAndTerms() {
        let defaults = UserDefaults(suiteName: "terms-accept-tests")!
        defaults.removePersistentDomain(forName: "terms-accept-tests")
        let refreshKey = ServerConstants.Values.refreshTokenKey
        let accessKey = ServerConstants.Values.syncingV2TokenKey
        var stored = [refreshKey: "stored-refresh", accessKey: "old-access"]
        let read: (String) throws -> String? = { stored[$0] }
        let write: ((String?, String) -> Bool)? = { value, key in
            if let value { stored[key] = value } else { stored.removeValue(forKey: key) }
            return true
        }
        guard let attempt = ServerSettings.beginAuthentication(explicit: false) else {
            return XCTFail("a fresh non-explicit attempt should always begin")
        }
        let session = AccountSession(accessToken: "new-access", refreshToken: "", expiresInBackground: 3600,
                                     accountId: "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        XCTAssertTrue(ServerSettings.commitAuthentication(AuthenticationResponse(session: session),
                                                          for: attempt, read: read, write: write, defaults: defaults))
        XCTAssertEqual(stored[accessKey], "new-access", "access token swapped")
        XCTAssertEqual(stored[refreshKey], "stored-refresh", "refresh token kept")
        XCTAssertNotNil(defaults.object(forKey: ServerConstants.UserDefaults.accessTokenExpiresAt), "expiry recorded from expires_in")
        XCTAssertTrue(ServerSettings.accountTermsCurrent(defaults: defaults), "terms fact fed to the hold")
    }

    /// A sign-out between request and answer supersedes the attempt: the
    /// commit is refused and the stored session is untouched.
    func test_termsCommit_afterSignOut_isRefusedAndTouchesNothing() {
        let defaults = UserDefaults(suiteName: "terms-accept-tests")!
        defaults.removePersistentDomain(forName: "terms-accept-tests")
        defaults.set(false, forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        let refreshKey = ServerConstants.Values.refreshTokenKey
        let accessKey = ServerConstants.Values.syncingV2TokenKey
        var stored = [refreshKey: "stored-refresh", accessKey: "old-access"]
        let read: (String) throws -> String? = { stored[$0] }
        let write: ((String?, String) -> Bool)? = { value, key in
            if let value { stored[key] = value } else { stored.removeValue(forKey: key) }
            return true
        }
        guard let attempt = ServerSettings.beginAuthentication(explicit: false) else {
            return XCTFail("a fresh non-explicit attempt should always begin")
        }
        // A real sign-out supersedes the attempt.
        ServerSettings.invalidateAuthentication(defaults: defaults) { }
        let session = AccountSession(accessToken: "new-access", refreshToken: "", expiresInBackground: 3600,
                                     accountId: "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        XCTAssertFalse(ServerSettings.commitAuthentication(AuthenticationResponse(session: session),
                                                           for: attempt, read: read, write: write, defaults: defaults))
        XCTAssertEqual(stored[accessKey], "old-access", "the session was not touched")
        XCTAssertEqual(stored[refreshKey], "stored-refresh", "the session was not touched")
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults), "the hold stays")
    }

    /// A sign-in (explicit) between request and answer supersedes the attempt
    /// the same way a sign-out does.
    func test_termsCommit_afterSignIn_isRefusedAndTouchesNothing() {
        let defaults = UserDefaults(suiteName: "terms-accept-tests")!
        defaults.removePersistentDomain(forName: "terms-accept-tests")
        defaults.set(false, forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        let refreshKey = ServerConstants.Values.refreshTokenKey
        let accessKey = ServerConstants.Values.syncingV2TokenKey
        var stored = [refreshKey: "stored-refresh", accessKey: "old-access"]
        let read: (String) throws -> String? = { stored[$0] }
        let write: ((String?, String) -> Bool)? = { value, key in
            if let value { stored[key] = value } else { stored.removeValue(forKey: key) }
            return true
        }
        guard let attempt = ServerSettings.beginAuthentication(explicit: false) else {
            return XCTFail("a fresh non-explicit attempt should always begin")
        }
        // An explicit sign-in bumps the generation, superseding the attempt.
        let signIn = ServerSettings.beginAuthentication(email: "x@y.z")
        ServerSettings.finishAuthentication(signIn!)
        let session = AccountSession(accessToken: "new-access", refreshToken: "", expiresInBackground: 3600,
                                     accountId: "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        XCTAssertFalse(ServerSettings.commitAuthentication(AuthenticationResponse(session: session),
                                                           for: attempt, read: read, write: write, defaults: defaults))
        XCTAssertEqual(stored[accessKey], "old-access", "the session was not touched")
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults), "the hold stays")
    }

    /// A failed write keeps the hold and rolls the stored values back.
    func test_termsCommit_failedWrite_keepsTheHold() {
        let defaults = UserDefaults(suiteName: "terms-accept-tests")!
        defaults.removePersistentDomain(forName: "terms-accept-tests")
        defaults.set(false, forKey: ServerConstants.UserDefaults.accountTermsCurrent)
        let refreshKey = ServerConstants.Values.refreshTokenKey
        let accessKey = ServerConstants.Values.syncingV2TokenKey
        var stored = [refreshKey: "stored-refresh", accessKey: "old-access"]
        let read: (String) throws -> String? = { stored[$0] }
        let write: ((String?, String) -> Bool)? = { _, _ in false }
        guard let attempt = ServerSettings.beginAuthentication(explicit: false) else {
            return XCTFail("a fresh non-explicit attempt should always begin")
        }
        let session = AccountSession(accessToken: "new-access", refreshToken: "", expiresInBackground: 3600,
                                     accountId: "acc-1", accountEmail: "a@b.c", accountTermsCurrent: true)
        XCTAssertFalse(ServerSettings.commitAuthentication(AuthenticationResponse(session: session),
                                                           for: attempt, read: read, write: write, defaults: defaults))
        XCTAssertEqual(stored[accessKey], "old-access", "the failed write rolled back")
        XCTAssertFalse(ServerSettings.accountTermsCurrent(defaults: defaults), "the hold stays")
    }

    /// A 409 from the acceptance route surfaces with the server's code.
    func test_acceptTerms_olderVersion_throwsTermsOutdated() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(#"{"error":"terms_outdated"}"#), self.httpResponse(409)) }
        do {
            try await client(connector).acceptTerms()
            XCTFail("expected terms_outdated")
        } catch let AccountAPIError.api(status, code) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "terms_outdated")
        }
    }

    /// A sign-in refused for outdated terms throws the typed error too.
    func test_signIn_termsOutdated_throwsTypedError() async throws {
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body(#"{"error":"terms_outdated"}"#), self.httpResponse(409)) }
        do {
            _ = try await client(connector).signIn(email: "a@b.c", code: "123456")
            XCTFail("expected terms_outdated")
        } catch let AccountAPIError.api(status, code) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "terms_outdated")
        }
    }
}
