import Foundation
import XCTest
@testable import PocketCastsServer
import PocketCastsUtils

/// accounts.md "Terms acceptance": while the session has not accepted the
/// current terms a signed-in request is HELD ON THE PHONE — not sent at all,
/// and the caller gets a local, offline-shaped error so no 401/refresh/sign-out
/// path reacts. Acceptance, deletion and refresh are exempt and go out with
/// the session's credential.
final class TermsHoldTests: XCTestCase {
    private var previousTerms: Any?
    private var previousToken: String?
    private let termsKey = ServerConstants.UserDefaults.accountTermsCurrent

    override func setUpWithError() throws {
        try super.setUpWithError()
        try skipWithoutKeychainEntitlement()
        previousTerms = UserDefaults.standard.object(forKey: termsKey)
        previousToken = ServerSettings.syncingV2Token
        ServerSettings.syncingV2Token = "held-access-token"
    }

    override func tearDown() {
        if let previousTerms { UserDefaults.standard.set(previousTerms, forKey: termsKey) }
        else { UserDefaults.standard.removeObject(forKey: termsKey) }
        ServerSettings.syncingV2Token = previousToken
        super.tearDown()
    }

    private final class SendRecorder: @unchecked Sendable {
        private let queue = DispatchQueue(label: "TermsHold SendRecorder")
        private var storage: [String] = []
        func append(_ path: String) { queue.sync { storage.append(path) } }
        var paths: [String] { queue.sync { storage } }
    }

    private func helper(_ record: SendRecorder) -> TokenHelper {
        TokenHelper(
            urlConnection: URLConnection(mockHandler: { request in
                record.append(request.url?.path ?? "")
                return (nil, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil))
            }),
            isLoggedIn: { true })
    }

    private func call(_ helper: TokenHelper, path: String) async -> Error? {
        await withCheckedContinuation { continuation in
            helper.callSecureUrl(request: URLRequest(url: URL(string: "https://api.auris.fm\(path)")!)) { _, _, error in
                continuation.resume(returning: error)
            }
        }
    }

    func test_heldSession_sendsNothing_andAnswersWithAnOfflineShapedError() async throws {
        ServerSettings.accountTermsCurrent = false
        let record = SendRecorder()
        let error = await call(helper(record), path: "/api/v1/sync")

        XCTAssertEqual(record.paths, [], "a held request never leaves the device")
        let nsError = try XCTUnwrap(error as NSError?)
        XCTAssertEqual(nsError.domain, NSURLErrorDomain)
        XCTAssertTrue(nsError.isConnectivityError, "callers treat the hold like being offline, so nothing retries or signs out")
    }

    func test_whileHeld_acceptanceDeletionAndRefresh_goOut_withTheToken() async throws {
        ServerSettings.accountTermsCurrent = false
        let record = SendRecorder()
        let helper = helper(record)
        for path in ["/api/v1/account/terms", "/api/v1/account", "/api/v1/account/refresh"] {
            let error = await call(helper, path: path)
            XCTAssertNil(error, "\(path) is exempt from the hold")
        }
        XCTAssertEqual(record.paths, ["/api/v1/account/terms", "/api/v1/account", "/api/v1/account/refresh"])
    }

    func test_acceptance_liftsTheHold() async throws {
        ServerSettings.accountTermsCurrent = false
        let record = SendRecorder()
        let helper = helper(record)
        _ = await call(helper, path: "/api/v1/sync")
        XCTAssertEqual(record.paths, [])

        ServerSettings.accountTermsCurrent = true
        let error = await call(helper, path: "/api/v1/sync")
        XCTAssertNil(error)
        XCTAssertEqual(record.paths, ["/api/v1/sync"])
    }
}
