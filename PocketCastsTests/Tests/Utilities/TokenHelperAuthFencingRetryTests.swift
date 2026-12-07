import Foundation
import PocketCastsUtils
import XCTest
@testable import PocketCastsServer

/// The upstream `TokenHelperRetryTests` cover the same 401 → re-auth → retry flow, but their
/// login stub returns no refresh token, and auris's fenced `commitAuthentication` refuses to
/// commit a credential pair without one (crash-atomicity: the token and its refresh token are
/// written as a unit). Production logins always carry a refresh token, so the real flow commits
/// and retries — these tests prove it against auris's seams, stubbing a login response that
/// includes one.
final class TokenHelperAuthFencingRetryTests: XCTestCase {
    private static let email = "test@test.com"
    private static let freshToken = "fresh-token"
    private static let refreshToken = "fresh-refresh"

    private var readStateURL: URL { ServerHelper.asUrl(ServerConstants.Urls.api() + "user/whats_new/read_state/list") }
    private var loginURL: URL { ServerHelper.asUrl(ServerConstants.Urls.api() + "user/login") }

    private var tokenHelper: TokenHelper!

    override func setUp() {
        super.setUp()
        ServerSettings.setSyncingEmail(email: Self.email)
        ServerSettings.saveSyncingPassword("1234")
        ServerSettings.syncingV2Token = "expired-token"

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FencedStubURLProtocol.self]
        tokenHelper = TokenHelper(urlConnection: URLConnection(handler: URLSession(configuration: configuration)))
    }

    override func tearDown() {
        ServerSettings.setSyncingEmail(email: nil)
        ServerSettings.syncingV2Token = nil
        ServerSettings.setRefreshToken(nil)
        FencedStubURLProtocol.requestHandler = nil
        super.tearDown()
    }

    /// The expired token gets a 401, the login call issues a new pair, and the retried request completes.
    func testRetryAfter401CompletesWithAFreshToken() throws {
        let loginURL = loginURL
        let readStateURL = readStateURL
        let authorizations = LockedArray<String?>()

        FencedStubURLProtocol.requestHandler = { request in
            switch request.url {
            case loginURL:
                var object = Api_UserLoginResponse()
                object.token = Self.freshToken
                object.refreshToken = Self.refreshToken
                object.uuid = UUID().uuidString
                object.email = Self.email
                return (HTTPURLResponse(url: loginURL, statusCode: 200, httpVersion: nil, headerFields: nil)!, try object.serializedData())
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
        XCTAssertEqual(authorizations.values, ["Bearer expired-token", "Bearer \(Self.freshToken)"])
        XCTAssertEqual(ServerSettings.syncingV2Token, Self.freshToken)
    }

    /// Same path through the async overload, which `WhatsNewReadStateTask` uses.
    func testAsyncRetryAfter401CompletesWithAFreshToken() async throws {
        let loginURL = loginURL
        let readStateURL = readStateURL

        FencedStubURLProtocol.requestHandler = { request in
            switch request.url {
            case loginURL:
                var object = Api_UserLoginResponse()
                object.token = Self.freshToken
                object.refreshToken = Self.refreshToken
                object.uuid = UUID().uuidString
                object.email = Self.email
                return (HTTPURLResponse(url: loginURL, statusCode: 200, httpVersion: nil, headerFields: nil)!, try object.serializedData())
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
