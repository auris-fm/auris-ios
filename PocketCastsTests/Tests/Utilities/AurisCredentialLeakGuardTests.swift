import Foundation
import PocketCastsUtils
import XCTest
@testable import PocketCastsServer

/// Counsel check: when the user is signed in to Auris, no request to a Pocket
/// Casts host may carry an Auris access token, Auris refresh token, or any
/// other account credential. The Auris sign-in path commits its session with
/// `commitAuthentication`, so from that moment `syncingV2Token` holds an Auris
/// access token and the refresh-token keychain item holds an Auris refresh
/// token — whatever `TokenHelper` and the renewal path then do with them.
class AurisCredentialLeakGuardTests: XCTestCase {
    static let email = "auris-user@example.com"
    static let aurisAccessToken = "auris-access-REDACTED"
    static let aurisRefreshToken = "auris-refresh-REDACTED"
    static let uuid = "11111111-2222-3333-4444-555555555555"

    private var previous: [String: String] = [:]
    private var previousGatewayDirect = false
    private var previousUserId: String?
    /// The session facts a refresh commit writes (the terms fact among them)
    /// live in this suite, never in the test host's defaults.
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var previousGatewayBase: [String: Bool] = [:]
    private let credentialKeys = [ServerConstants.Values.syncingV2TokenKey, ServerConstants.Values.refreshTokenKey,
                                  ServerConstants.Values.syncingEmailKey, ServerConstants.Values.syncingPasswordKey]

    private var tokenHelper: TokenHelper!

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        // Restored in a teardown block registered BEFORE anything is captured or
        // changed: it reads the captured values when it runs, so a test or a setup
        // that throws halfway still puts the host back. The guard's end-of-test
        // leftover check runs in its own teardown block (registered first and
        // therefore last), so it sees the host as this class found it.
        addTeardownBlock { self.restoreHostState() }
        suiteName = "AurisCredentialLeakGuardTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        ServerSettings.invalidateAuthentication {}
        for key in credentialKeys {
            previous[key] = try KeychainHelper.string(for: key)
            XCTAssertTrue(KeychainHelper.removeKey(key))
        }
        previousGatewayDirect = UserDefaults.standard.bool(forKey: GatewayURLProvider.directUpstreamKey)
        UserDefaults.standard.set(true, forKey: GatewayURLProvider.directUpstreamKey)

        // The renewal gate reads the signed-in state from the stored email, and
        // commit pins the session to the account it was captured for.
        previousUserId = ServerSettings.userId
        ServerSettings.setSyncingEmail(email: Self.email)
        ServerSettings.userId = Self.uuid

        // Commit an Auris session exactly as the sign-in path does (a renewal
        // attempt shape, so the helper's renewal gate stays reachable).
        let attempt = try XCTUnwrap(ServerSettings.beginAuthentication(explicit: false))
        XCTAssertTrue(ServerSettings.commitAuthentication(AuthenticationResponse(token: Self.aurisAccessToken,
                                                                                uuid: Self.uuid,
                                                                                email: Self.email,
                                                                                refreshToken: Self.aurisRefreshToken),
                                                          for: attempt))
        XCTAssertEqual(ServerSettings.syncingV2Token, Self.aurisAccessToken)

        LeakRecordingStubURLProtocol._requests = []
        tokenHelper = TokenHelper(urlConnection: tokenHelperConnection())

    }

    private func restoreHostState() {
        LeakRecordingStubURLProtocol.requestHandler = nil
        UserDefaults.standard.set(previousGatewayDirect, forKey: GatewayURLProvider.directUpstreamKey)
        // The stored account id is part of the session this test committed and
        // must not outlive it: a later suite's refresh then commits a session
        // for the wrong account (TokenHelperAuthFencingRetryTests fails).
        ServerSettings.userId = previousUserId
        defaults?.removePersistentDomain(forName: suiteName)
        for key in credentialKeys {
            if let value = previous[key] {
                XCTAssertTrue(KeychainHelper.save(string: value, key: key, accessibility: kSecAttrAccessibleAfterFirstUnlock))
            } else {
                XCTAssertTrue(KeychainHelper.removeKey(key))
            }
        }
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    /// The direct Pocket Casts refresh (MainServerHandler's secure call) must not
    /// carry the Auris access token in any header to a Pocket Casts host.
    func testSecureCallToThePocketCastsRefreshHostCarriesNoAurisCredential() throws {
        let recorded = expectation(description: "request recorded")
        let mainURL = ServerHelper.asUrl(ServerConstants.Urls.main() + "user/update")
        LeakRecordingStubURLProtocol.requestHandler = { request in
            recorded.fulfill()
            return LeakRecordingStubURLProtocol.makeResponse(request)
        }

        tokenHelper.callSecureUrl(request: URLRequest(url: mainURL)) { _, _, _ in }
        wait(for: [recorded], timeout: 5)

        let sent = try XCTUnwrap(LeakRecordingStubURLProtocol.requests.last)
        XCTAssertEqual(sent.url?.host, mainURL.host, "the call must go to the Pocket Casts refresh host")
        let authorization = sent.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)
        XCTAssertNil(authorization, "an Auris access token must not be sent as a bearer header to a Pocket Casts host")
        XCTAssertFalse(LeakRecordingStubURLProtocol.headerValues(in: sent).contains(Self.aurisAccessToken),
                       "no header may carry the Auris access token to a Pocket Casts host")
    }

    /// Renewal while signed in to Auris goes through the Auris account route
    /// (`/api/v1/account/refresh`). Assert the rotated session comes back
    /// committed and that no request to a Pocket Casts host carried the Auris
    /// refresh token. The triggering call goes to an Auris host: calls to
    /// Pocket Casts hosts are fenced and renew nothing.
    func testTokenRenewalUsesTheAurisAccountRouteAndKeepsTheRefreshTokenOffPocketCastsHosts() async throws {
        XCTAssertTrue(KeychainHelper.removeKey(ServerConstants.Values.syncingV2TokenKey), "force a renewal")

        let connector = RenewalStubConnector()
        let refreshed = expectation(description: "renewal completed")
        let tokenHelper = TokenHelper(urlConnection: tokenHelperConnection(),
                                      accountRefresh: { refreshToken in
            defer { refreshed.fulfill() }
            let client = AccountApiClient(baseURLProvider: { "https://api-staging.auris.fm/" }, connector: connector)
            do {
                let response = AuthenticationResponse(session: try await client.refresh(refreshToken: refreshToken))
                return response
            } catch {
                throw error
            }
        }, defaults: defaults)

        tokenHelper.callSecureUrl(request: URLRequest(url: URL(string: "https://api-staging.auris.fm/user/update")!)) { _, _, _ in }
        await fulfillment(of: [refreshed], timeout: 5)

        XCTAssertEqual(ServerSettings.syncingV2Token, "renewed-access", "the rotated session is committed")

        // The refresh token went to the Auris account route, and nowhere else.
        let sentRefresh = try XCTUnwrap(connector.requests.last)
        XCTAssertEqual(sentRefresh.url?.absoluteString, "https://api-staging.auris.fm/api/v1/account/refresh")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(sentRefresh.httpBody)) as? [String: String])
        XCTAssertEqual(json["refresh_token"], Self.aurisRefreshToken)

        let pocketCastsRequests = LeakRecordingStubURLProtocol.requests.filter { $0.url?.host?.contains("pocketcasts") == true }
        for request in pocketCastsRequests {
            XCTAssertFalse(LeakRecordingStubURLProtocol.bodyText(of: request).contains(Self.aurisRefreshToken),
                           "the Auris refresh token must not be posted to a Pocket Casts host")
            XCTAssertFalse(LeakRecordingStubURLProtocol.headerValues(in: request).contains(Self.aurisRefreshToken))
        }
    }

    /// The fence is an allowlist with teeth both ways: the fixed Auris API host
    /// still receives the signed-in credential, and an unrelated host receives
    /// none.
    func testAllowlistAdmitsTheAurisHostAndNothingElse() throws {
        let recorded = expectation(description: "requests recorded")
        LeakRecordingStubURLProtocol.requestHandler = { request in
            LeakRecordingStubURLProtocol.makeResponse(request)
        }

        let aurisURL = URL(string: "https://api-staging.auris.fm/user/update")!
        let unrelatedURL = URL(string: "https://example.com/user/update")!
        tokenHelper.callSecureUrl(request: URLRequest(url: aurisURL)) { _, _, _ in }
        tokenHelper.callSecureUrl(request: URLRequest(url: unrelatedURL)) { _, _, _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { recorded.fulfill() }
        wait(for: [recorded], timeout: 5)

        let byHost = Dictionary(grouping: LeakRecordingStubURLProtocol.requests) { $0.url?.host ?? "" }
        let aurisAuth = try XCTUnwrap(byHost["api-staging.auris.fm"]?.compactMap { $0.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization) }.first)
        XCTAssertEqual(aurisAuth, "Bearer \(Self.aurisAccessToken)", "the Auris host still receives the credential")

        let unrelatedRequests = try XCTUnwrap(byHost["example.com"], "the unrelated host must actually have been called")
        let unrelatedAuths = unrelatedRequests.compactMap { $0.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization) }
        XCTAssertTrue(unrelatedAuths.isEmpty, "an unrelated host receives no credential")
    }

    /// The fence's contract, pinned: a tokenless request still delivers the
    /// upstream's real answer. A 200 comes back as a 200 with its data.
    func testTokenlessRequestDeliversTheUpstreamResponse() throws {
        let done = expectation(description: "call completed")
        LeakRecordingStubURLProtocol.requestHandler = { request in
            LeakRecordingStubURLProtocol.makeResponse(request, statusCode: 200, data: Data("ok".utf8))
        }

        var result: (HTTPURLResponse?, Data?, Error?)?
        let pcURL = ServerHelper.asUrl(ServerConstants.Urls.main() + "user/update")
        tokenHelper.callSecureUrl(request: URLRequest(url: pcURL)) { response, data, error in
            result = (response, data, error)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let sent = try XCTUnwrap(LeakRecordingStubURLProtocol.requests.last)
        XCTAssertNil(sent.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization), "the Pocket Casts host still receives no credential")
        let response = try XCTUnwrap(result?.0, "the caller receives the response, not nil")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(result?.1, Data("ok".utf8))
        XCTAssertNil(result?.2)
    }

    /// A 401 from a Pocket Casts host reaches the caller as a 401 and must not
    /// invalidate the stored Auris token or trigger a renewal: the credential
    /// that could have been attached belongs to a different service.
    func testA401FromAPocketCastsHostDoesNotInvalidateTheAurisToken() throws {
        LeakRecordingStubURLProtocol.requestHandler = { request in
            LeakRecordingStubURLProtocol.makeResponse(request, statusCode: 401)
        }

        var result: (HTTPURLResponse?, Data?, Error?)?
        let done = expectation(description: "call completed")
        let pcURL = ServerHelper.asUrl(ServerConstants.Urls.main() + "user/update")
        tokenHelper.callSecureUrl(request: URLRequest(url: pcURL)) { response, data, error in
            result = (response, data, error)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let response = try XCTUnwrap(result?.0, "the caller receives the response, not nil")
        XCTAssertEqual(response.statusCode, 401, "the 401 reaches the caller as itself")
        XCTAssertEqual(ServerSettings.syncingV2Token, Self.aurisAccessToken,
                       "a Pocket Casts 401 must not invalidate or renew the Auris token")
    }

    /// A renewal must never be triggered from a Pocket Casts host: with the
    /// access token missing, a call to such a host completes without a token
    /// and the account-refresh route is not contacted at all.
    func testPocketCastsHostDoesNotTriggerARenewalOrCarryAToken() async throws {
        XCTAssertTrue(KeychainHelper.removeKey(ServerConstants.Values.syncingV2TokenKey), "force what would be a renewal")

        var refreshCalls = 0
        let done = expectation(description: "call completed")
        let tokenHelper = TokenHelper(urlConnection: tokenHelperConnection(),
                                      accountRefresh: { _ in
            refreshCalls += 1
            throw RefreshRefusedError()
        })
        LeakRecordingStubURLProtocol.requestHandler = { request in
            LeakRecordingStubURLProtocol.makeResponse(request)
        }

        let pcURL = ServerHelper.asUrl(ServerConstants.Urls.main() + "user/update")
        tokenHelper.callSecureUrl(request: URLRequest(url: pcURL)) { _, _, _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)

        XCTAssertEqual(refreshCalls, 0, "a Pocket Casts host must not trigger an account refresh")
        let sent = try XCTUnwrap(LeakRecordingStubURLProtocol.requests.last)
        XCTAssertNil(sent.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization),
                     "a Pocket Casts host receives no credential, including when the token is missing")
        XCTAssertEqual(sent.url?.host, pcURL.host)
        XCTAssertTrue(LeakRecordingStubURLProtocol.requests.allSatisfy { request in
            request.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization) == nil
        })
    }

    private func tokenHelperConnection() -> URLConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LeakRecordingStubURLProtocol.self]
        return URLConnection(handler: URLSession(configuration: configuration))
    }

}

/// Any throw marks a renewal attempt; the test asserts there is none.
private struct RefreshRefusedError: Error {}

/// Records the requests the account client sends.
final class RenewalStubConnector: AccountAPIConnecting {
    var requests: [URLRequest] = []
    func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
        requests.append(request)
        let session = """
        {"access_token":"renewed-access","refresh_token":"rotated-refresh","expires_in":900,"account":{"id":"\(AurisCredentialLeakGuardTests.uuid)","email":"\(AurisCredentialLeakGuardTests.email)"}}
        """
        return (session.data(using: .utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Records every request it sees, header and body snapshot only.
final class LeakRecordingStubURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var _requests: [URLRequest] = []
    static var requests: [URLRequest] {
        lock.lock(); defer { lock.unlock() }
        return _requests
    }
    static var requestHandler: ((URLRequest) -> (HTTPURLResponse, Data))?
    static func makeResponse(_ request: URLRequest, statusCode: Int = 200, data: Data = Data()) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, data)
    }

    static func record(_ request: URLRequest) {
        lock.lock(); defer { lock.unlock() }
        _requests.append(request)
    }

    static func headerValues(in request: URLRequest) -> [String] {
        request.allHTTPHeaderFields?.values.map { String($0) } ?? []
    }

    static func bodyText(of request: URLRequest) -> String {
        guard let stream = request.httpBodyStream else {
            return String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 16 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.record(request)
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
