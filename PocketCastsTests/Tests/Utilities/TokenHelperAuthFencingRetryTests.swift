import Foundation
import PocketCastsUtils
import XCTest
@testable import PocketCastsServer

/// The production 401 → re-auth → retry flow. With a refresh token in the keychain, the retry
/// after a 401 renews through the refresh grant (`user/token`), not a password login — and the
/// fenced `commitAuthentication` requires that refreshed credential pair to carry a refresh
/// token (crash-atomic token+refresh write). The upstream `TokenHelperRetryTests` stub a
/// password login with no refresh token, which that fence refuses; these tests stub the refresh
/// grant the way production answers it and prove the retried request completes with 200.
final class TokenHelperAuthFencingRetryTests: XCTestCase {
    private static let email = "test@test.com"
    private static let expiredToken = "expired-token"
    private static let freshToken = "fresh-token"
    private static let refreshToken = "stored-refresh"
    private static let refreshedRefresh = "fresh-refresh"

    private var readStateURL: URL { ServerHelper.asUrl(ServerConstants.Urls.api() + "user/whats_new/read_state/list") }
    private var tokenURL: URL { ServerHelper.asUrl(ServerConstants.Urls.api() + "user/token") }

    private var tokenHelper: TokenHelper!

    override func setUp() {
        super.setUp()
        ServerSettings.setSyncingEmail(email: Self.email)
        ServerSettings.saveSyncingPassword("1234")
        ServerSettings.syncingV2Token = Self.expiredToken
        ServerSettings.setRefreshToken(Self.refreshToken)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FencedStubURLProtocol.self]
        tokenHelper = TokenHelper(urlConnection: URLConnection(handler: URLSession(configuration: configuration)),
                                  isLoggedIn: { true })
    }

    override func tearDown() {
        ServerSettings.setSyncingEmail(email: nil)
        ServerSettings.saveSyncingPassword(nil)
        ServerSettings.syncingV2Token = nil
        ServerSettings.setRefreshToken(nil)
        FencedStubURLProtocol.requestHandler = nil
        super.tearDown()
    }

    /// The expired token gets a 401, the refresh grant issues a fresh pair, and the retried
    /// request completes with 200 carrying the fresh token.
    func testRetryAfter401CompletesWithAFreshToken() throws {
        let tokenURL = tokenURL
        let readStateURL = readStateURL
        let authorizations = LockedArray<String?>()

        FencedStubURLProtocol.requestHandler = { request in
            switch request.url {
            case tokenURL:
                var object = Api_TokenLoginResponse()
                object.accessToken = Self.freshToken
                object.refreshToken = Self.refreshedRefresh
                object.uuid = UUID().uuidString
                object.email = Self.email
                return (HTTPURLResponse(url: tokenURL, statusCode: 200, httpVersion: nil, headerFields: nil)!, try object.serializedData())
            case readStateURL:
                let authorization = request.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)
                authorizations.append(authorization)
                let statusCode = authorization == "Bearer \(Self.freshToken)" ? 200 : 401
                return (HTTPURLResponse(url: readStateURL, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, Data())
            default:
                throw URLError(.unsupportedURL)
            }
        }

        let completed = expectation(description: "The retried request completes")
        tokenHelper.callSecureUrl(request: URLRequest(url: readStateURL)) { response, _, error in
            XCTAssertNil(error)
            XCTAssertEqual(response?.statusCode, 200, "the retry after re-authentication must complete with the fresh token")
            completed.fulfill()
        }

        wait(for: [completed], timeout: 10)
        XCTAssertEqual(authorizations.values, ["Bearer \(Self.expiredToken)", "Bearer \(Self.freshToken)"])
        XCTAssertEqual(ServerSettings.syncingV2Token, Self.freshToken)
    }

    /// The password route the skipped upstream tests are actually about: no stored refresh
    /// token, a 401, password re-login through `user/login_pocket_casts` — whose JSON answer
    /// carries the refresh token the fenced commit requires — and the retried request completing
    /// with 200.
    func testRetryAfter401ReauthenticatesWithThePasswordLoginAndCompletes() throws {
        let tokenURL = ServerHelper.asUrl(ServerConstants.Urls.api() + "user/login_pocket_casts")
        let readStateURL = readStateURL
        let authorizations = LockedArray<String?>()

        FencedStubURLProtocol.requestHandler = { request in
            switch request.url {
            case tokenURL:
                let body: [String: Any] = [
                    "email": Self.email,
                    "uuid": "test-user-uuid",
                    "isNew": false,
                    "accessToken": Self.freshToken,
                    "refreshToken": Self.refreshedRefresh,
                ]
                return (HTTPURLResponse(url: tokenURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        try JSONSerialization.data(withJSONObject: body))
            case readStateURL:
                let authorization = request.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)
                authorizations.append(authorization)
                let statusCode = authorization == "Bearer \(Self.freshToken)" ? 200 : 401
                return (HTTPURLResponse(url: readStateURL, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, Data())
            default:
                throw URLError(.unsupportedURL)
            }
        }

        ServerSettings.setRefreshToken(nil)
        let completed = expectation(description: "The retried request completes")
        tokenHelper.callSecureUrl(request: URLRequest(url: readStateURL)) { response, _, error in
            XCTAssertNil(error)
            XCTAssertEqual(response?.statusCode, 200, "the retry after password re-authentication must complete")
            completed.fulfill()
        }

        wait(for: [completed], timeout: 10)
        XCTAssertEqual(authorizations.values, ["Bearer \(Self.expiredToken)", "Bearer \(Self.freshToken)"])
        XCTAssertEqual(ServerSettings.syncingV2Token, Self.freshToken)
        XCTAssertEqual(try ServerSettings.refreshToken(), Self.refreshedRefresh,
                       "the password login's refresh token must be committed with the token")
    }

    /// Same path through the async overload, which `WhatsNewReadStateTask` uses.
    func testAsyncRetryAfter401CompletesWithAFreshToken() async throws {
        let tokenURL = tokenURL
        let readStateURL = readStateURL

        FencedStubURLProtocol.requestHandler = { request in
            switch request.url {
            case tokenURL:
                var object = Api_TokenLoginResponse()
                object.accessToken = Self.freshToken
                object.refreshToken = Self.refreshedRefresh
                object.uuid = UUID().uuidString
                object.email = Self.email
                return (HTTPURLResponse(url: tokenURL, statusCode: 200, httpVersion: nil, headerFields: nil)!, try object.serializedData())
            case readStateURL:
                let authorization = request.value(forHTTPHeaderField: ServerConstants.HttpHeaders.authorization)
                let statusCode = authorization == "Bearer \(Self.freshToken)" ? 200 : 401
                return (HTTPURLResponse(url: readStateURL, statusCode: statusCode, httpVersion: nil, headerFields: nil)!, Data())
            default:
                throw URLError(.unsupportedURL)
            }
        }

        let tokenHelper: TokenHelper = self.tokenHelper
        let request = URLRequest(url: readStateURL)
        let completed = expectation(description: "The retried request completes")
        let statusCode = LockedArray<Int?>()
        let call = Task {
            let (response, _) = try await tokenHelper.callSecureUrl(request: request)
            statusCode.append(response?.statusCode)
            completed.fulfill()
        }

        await fulfillment(of: [completed], timeout: 10)
        call.cancel()
        XCTAssertEqual(statusCode.values, [200], "the retry after re-authentication must complete with the fresh token")
    }
}

/// Answers every request on the session it's installed on with whatever `requestHandler` returns.
/// Responses still go through the session, so completion handlers run on its serial delegate queue.
private final class FencedStubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let requestHandler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        do {
            let (response, data) = try requestHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = [Element]()

    var values: [Element] {
        lock.withLock { storage }
    }

    func append(_ element: Element) {
        lock.withLock { storage.append(element) }
    }
}
