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
