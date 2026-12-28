import XCTest
import PocketCastsServer
@testable import podcasts

/// The session-token provider: serves the sync session's access token, fails
/// closed when there is none, and only a CURRENT token's rejection clears it.
final class CloudSyncSessionTokenProviderTests: XCTestCase {
    func test_tokenServesTheStoredSessionToken() async {
        let provider = CloudSyncSessionTokenProvider(tokenReader: { "tok-current" }, acquire: {
            XCTFail("a stored token must not trigger an acquire")
            return nil
        })
        let token = await provider.token()
        XCTAssertEqual(token, "tok-current")
    }

    func test_missingTokenFailsClosedAndAcquiresOffTurn() async throws {
        let state = TokenState()
        let provider = CloudSyncSessionTokenProvider(tokenReader: { nil }, acquire: {
            state.acquires += 1
            return "tok-new"
        })
        let token = await provider.token()
        XCTAssertNil(token, "fail closed: no token this call")
        // The acquire was started off the turn path; wait for it to land.
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertGreaterThan(state.acquires, 0)
    }

    func test_rejectionOfTheCurrentTokenInvalidatesAndReacquires() async throws {
        let state = TokenState()
        state.current = "tok-stale"
        let provider = CloudSyncSessionTokenProvider(
            tokenReader: { state.current },
            invalidate: { state.rejected = $0; state.current = nil },
            acquire: { state.current = "tok-fresh"; return state.current })
        await provider.handleUnauthorized(rejectedToken: "tok-stale")
        XCTAssertEqual(state.rejected, "tok-stale")
        // The reacquire runs off the turn path; poll briefly for it to land.
        for _ in 0..<50 where state.current != "tok-fresh" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(state.current, "tok-fresh", "the rejection triggered a reacquire")
    }

    func test_rejectionOfAStaleTokenDoesNotDropTheFreshOne() async throws {
        let state = TokenState()
        state.current = "tok-fresh"
        let provider = CloudSyncSessionTokenProvider(
            tokenReader: { state.current },
            invalidate: { _ in XCTFail("a stale rejection must not invalidate the current token") },
            acquire: {
                state.acquires += 1
                return nil
            })
        await provider.handleUnauthorized(rejectedToken: "tok-stale")
        XCTAssertEqual(state.current, "tok-fresh")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(state.acquires, 0)
    }

    func test_prepareAcquiresWhenNothingIsStored() async {
        let state = TokenState()
        let provider = CloudSyncSessionTokenProvider(tokenReader: { nil }, acquire: {
            state.acquires += 1
            return "tok"
        })
        await provider.prepare()
        XCTAssertGreaterThan(state.acquires, 0)
    }

    func test_prepareDoesNothingWhenATokenIsStored() {
        let provider = CloudSyncSessionTokenProvider(tokenReader: { "tok" }, acquire: {
            XCTFail("prepare must not acquire when a token is stored")
            return nil
        })
        let expectation = expectation(description: "prepare returns")
        Task {
            await provider.prepare()
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 2)
    }
}

/// Small mutable state shared with the provider closures (all access stays on
/// the test's task; the off-turn acquires only increment a counter the test
/// samples after a sleep).
private final class TokenState: @unchecked Sendable {
    var current: String?
    var rejected: String?
    var acquires = 0
}
