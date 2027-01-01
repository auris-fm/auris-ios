import XCTest
import Combine
import PocketCastsServer
@testable import podcasts

/// The email sign-in flow presents and dismisses UIKit (the sync-progress
/// alert) and then runs its completion — which mutates the sign-in sheet's
/// published state — all from the coordinator's sign-in task. That task must
/// stay on the main actor: a background resumption presenting the alert
/// crashed iOS 17 with `NSInternalInconsistencyException: Call must be made
/// on main thread`.
final class EmailSignInThreadingTests: XCTestCase {
    /// Answers like the server rejecting a bad code (401 + error body), after a
    /// short hop, so the flow exercises the async resumption path without any
    /// real network.
    private struct RejectedCodeConnector: AccountAPIConnecting {
        func send(request: URLRequest) async throws -> (Data?, HTTPURLResponse) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            let body = try JSONSerialization.data(withJSONObject: ["error": "invalid_code"])
            return (body, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
    }

    @MainActor
    func test_signInFlow_runsItsCompletionAndStateMutationsOnTheMainThread() throws {
        let client = AccountApiClient(baseURLProvider: { "https://unit.test/" }, connector: RejectedCodeConnector())
        let coordinator = LoginCoordinator()
        // The flow presents onto this controller; UIKit only completes a
        // present when the presenting hierarchy is in a window, so give it one.
        let window = UIWindow(frame: UIScreen.main.bounds)
        let nav = UINavigationController()
        window.rootViewController = nav
        window.makeKeyAndVisible()
        coordinator.navigationController = nav

        var offMainMutations: [String] = []
        var completionOnMain: Bool = true
        let failed = expectation(description: "sign-in surfaced its error")

        // A background caller of the flow has to be safe too: the flow's own
        // task must hop to main, not inherit the caller's thread. The completion
        // stands in for the sign-in sheet's model, which is @MainActor and
        // writes its @Published state here.
        DispatchQueue.global().async {
            coordinator.signInWithEmail(email: "listener@example.com", code: "000000", client: client) { _ in
                if !Thread.isMainThread { offMainMutations.append("completion") }
                completionOnMain = Thread.isMainThread
                DispatchQueue.main.async { failed.fulfill() }
            }
        }
        wait(for: [failed], timeout: 5)

        XCTAssertEqual(offMainMutations, [], "sign-in ran \(offMainMutations) off the main thread")
        XCTAssertTrue(completionOnMain, "sign-in completion ran off the main thread")
    }
}
