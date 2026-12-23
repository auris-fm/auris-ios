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
    func test_termsOutdatedTheHold_doesNotBlockAcceptance() async throws {
        // accounts.md "Terms acceptance": the hold must not lock the two
        // routes the person needs while held — acceptance and deletion — nor
        // refresh. This test pins the exemption: a held session still gets a
        // credential on POST /api/v1/account/terms, DELETE /api/v1/account and
        // POST /api/v1/account/refresh; sync and uploads stay unauthenticated.
        var previous: Any?
        let key = ServerConstants.UserDefaults.accountTermsCurrent
        previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        ServerSettings.accountTermsCurrent = false
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/account/terms"),
                      "acceptance must carry the token while held")
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/account"),
                      "deletion must carry the token while held")
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/account/refresh"),
                      "refresh must carry the token while held")
        XCTAssertFalse(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/sync"),
                       "sync is held")
        XCTAssertFalse(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/voice-sharing/recordings"),
                       "uploads are held")
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: true, forPath: "/api/v1/sync"))
    }

    /// A held session's acceptance really does carry the token on the wire:
    /// the account client builds the request through TokenHelper.
    func test_acceptTerms_whileHeld_sendsTheToken() async throws {
        var previous: Any?
        let key = ServerConstants.UserDefaults.accountTermsCurrent
        previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        ServerSettings.accountTermsCurrent = false
        let connector = TermsStubConnector()
        connector.respond = { _ in (self.body("{}"), self.httpResponse(204)) }
        // The terms client sends its own credential: the person is held
        // precisely while accepting, so the route is exempt from the hold.
        try await client(connector).acceptTerms(accessToken: "held-access-token")
        XCTAssertEqual(connector.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer held-access-token")
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/account/terms"))
    }

    func test_aHeldSession_sendsNoAuthenticatedRequest() async throws {
        // accounts.md "Terms acceptance": until the user agrees, signed-in
        // requests are held on the phone. The hold is the credential gate: a
        // request for an Auris host gets no token (so no sync, no cloud turn,
        // no upload), while the request itself still reaches the caller.
        var previous: Any?
        let key = ServerConstants.UserDefaults.accountTermsCurrent
        previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        XCTAssertFalse(TokenHelper.maySendCredential(termsCurrent: false, forPath: "/api/v1/sync"),
                       "a held session sends no credential")
        XCTAssertTrue(TokenHelper.maySendCredential(termsCurrent: true, forPath: "/api/v1/sync"))
    }

    func test_termsDatedURL_isTheVersionedPage() {
        XCTAssertEqual(TermsOfService.datedURL.absoluteString, "\(ServerConstants.Urls.termsOfUse)/\(TermsOfService.currentVersion)")
        XCTAssertTrue(TermsOfService.datedURL.absoluteString.hasSuffix("/2026-12-21"))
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
